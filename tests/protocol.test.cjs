const assert = require('node:assert/strict');
const { readFileSync, existsSync } = require('node:fs');
const { test } = require('node:test');
const { crc32, inflateSync } = require('node:zlib');
const path = require('node:path');

const build = process.env.PX4_TEST_BUILD;
if (!build) {
  throw new Error('Set PX4_TEST_BUILD to the directory containing compiled protocol modules.');
}
const { Px4Bootloader, flashCrc, makeFirmware, parsePackage } = require(path.join(build, 'Protocol.js'));
const { Px4HeartbeatParser, rebootCommand, requestBootloader, requestFirmwareReboot } =
  require(path.join(build, 'Mavlink.js'));
const { encodeMavlink1, encodeMavlink2, MavlinkStreamParser, synchronizePx4Time } =
  require(path.join(build, 'MavlinkFtp.js'));
const { formatVehicleClock, monitorPx4Vehicle } = require(path.join(build, 'MavlinkVehicle.js'));
const { setUiLanguage, translateFor, UiLanguage } = require(path.join(build, 'I18n.js'));
const { FLASH_CONNECT_RETRY_MS, FIRMWARE_TARGETS, isSupportedPx4Usb, isSupportedPx4UsbId,
  projectFirmwareCandidates, retryFor } = require(path.join(build, 'Workflow.js'));

function referenceCrc(image, size) {
  const flash = Buffer.alloc(size, 0xff);
  flash.set(image);
  return ~crc32(flash, 0xffffffff) >>> 0;
}

test('uses the selected UI language for formatted status text and protocol errors', t => {
  t.after(() => setUiLanguage(UiLanguage.Chinese));
  const template = '板号 {0} · {1} 字节 · {2}';
  assert.equal(translateFor(UiLanguage.English, template, 53, 1024, '{0}'),
    'Board ID 53 · 1024 bytes · {0}');
  assert.equal(translateFor(UiLanguage.Chinese, template, 53, 1024, 'test'), '板号 53 · 1024 字节 · test');
  setUiLanguage(UiLanguage.English);
  assert.throws(() => parsePackage('{}'), /Invalid firmware package/);
  setUiLanguage(UiLanguage.Chinese);
  assert.throws(() => parsePackage('{}'), /固件包格式无效/);
});

class MockBootloader {
  constructor(boardId = 53, corruptCrc = false) {
    this.boardId = boardId;
    this.corruptCrc = corruptCrc;
    this.flashSize = 1024;
    this.commands = [];
    this.incoming = [];
    this.outgoing = [];
    this.image = [];
  }

  async write(buffer) {
    // Simulate a native API that writes only part of each buffer.
    const count = Math.min(17, buffer.length);
    this.incoming.push(...buffer.subarray(0, count));
    const [command, arg] = this.incoming;
    const length = command === 0x27 ? arg + 3 : (command === 0x22 ? 3 : 2);
    if (this.incoming.length !== length) {
      return count;
    }
    assert.equal(this.incoming.at(-1), 0x20);
    this.commands.push(command);
    if (command === 0x22 || command === 0x29) {
      const value = command === 0x22 ?
        [0, 5, this.boardId, 0, this.flashSize][arg] :
        (referenceCrc(this.image, this.flashSize) ^ Number(this.corruptCrc)) >>> 0;
      const data = Buffer.alloc(4);
      data.writeUInt32LE(value);
      this.outgoing.push(...data);
    }
    if (command === 0x27) {
      assert.equal(arg % 4, 0);
      assert.ok(arg <= 252);
      this.image.push(...this.incoming.slice(2, -1));
    }
    this.outgoing.push(0x12, 0x10);
    this.incoming.length = 0;
    return count;
  }

  async read(buffer) {
    const fragment = this.outgoing.splice(0, Math.min(1, buffer.length));
    buffer.set(fragment);
    return fragment.length;
  }
}

function testFirmware(overrides = {}) {
  const packet = {
    magic: 'PX4FWv1',
    board_id: 53,
    board_revision: 0,
    image_size: 511,
    image_maxsize: 1024,
    image: 'encoded-test-image',
    ...overrides,
  };
  const metadata = parsePackage(JSON.stringify(packet));
  const image = Uint8Array.from({ length: packet.image_size }, (_, index) => index % 256);
  return makeFirmware(metadata, image);
}

test('writes aligned blocks and waits for CRC before rebooting', async () => {
  const io = new MockBootloader();
  const firmware = testFirmware();
  const bootloader = new Px4Bootloader(io);
  const progress = [];
  assert.equal((await bootloader.identify()).id, 53);
  assert.equal(io.commands.includes(0x23), false);
  await bootloader.flash(firmware, (phase, percent) => progress.push([phase, percent]));
  assert.deepEqual(io.commands.slice(-6), [0x23, 0x27, 0x27, 0x27, 0x29, 0x30]);
  assert.deepEqual(Uint8Array.from(io.image), firmware.image);
  assert.equal(io.image.at(-1), 0xff);
  assert.deepEqual(progress.at(-1), [3, 100]);
});

test('rejects the wrong board, revision and flash size before erase', async () => {
  const cases = [
    [new MockBootloader(52), testFirmware(), /板号/],
    [new MockBootloader(), testFirmware({ board_revision: 1 }), /修订号/],
    [new MockBootloader(), testFirmware({ image_maxsize: 512 }), /Flash/],
  ];
  for (const [io, firmware, message] of cases) {
    await assert.rejects(new Px4Bootloader(io).flash(firmware, () => {}), message);
    assert.equal(io.commands.includes(0x23), false);
  }
});

test('does not reboot when flash CRC differs', async () => {
  const io = new MockBootloader(53, true);
  await assert.rejects(new Px4Bootloader(io).flash(testFirmware(), () => {}), /CRC/);
  assert.equal(io.commands.includes(0x30), false);
});

test('rejects unsupported packages and payloads', () => {
  assert.throws(() => testFirmware({ board_id: 0 }), /板号/);
  assert.throws(() => testFirmware({ image_signed: true }), /未签名/);
  assert.throws(() => testFirmware({ extf_image: 'external' }), /单镜像/);
  assert.throws(() => makeFirmware(testFirmware().metadata, new Uint8Array(16)), /尺寸/);
});

test('accepts all configured targets and rejects a package for another target', () => {
  assert.deepEqual(FIRMWARE_TARGETS.map(target => target.boardId), [53, 56, 52, 51, 50, 13, 11, 9, 9]);
  for (const target of FIRMWARE_TARGETS) {
    const firmware = testFirmware({ board_id: target.boardId });
    assert.equal(firmware.metadata.board_id, target.boardId);
    const name = `${target.buildName}.px4`;
    assert.deepEqual(projectFirmwareCandidates('file:///project/', target), [
      `file:///project/build/${target.buildName}/${name}`,
      `file:///project/${name}`,
    ]);
  }
  const otherTarget = testFirmware({ board_id: 52 }).metadata;
  assert.throws(() => parsePackage(JSON.stringify(otherTarget), 53), /所选目标板号 53/);
});

test('writes and verifies a matching non-v6x board', async () => {
  const io = new MockBootloader(56);
  const firmware = testFirmware({ board_id: 56 });
  await new Px4Bootloader(io).flash(firmware, () => {});
  assert.equal(io.commands.includes(0x23), true);
  assert.equal(io.commands.at(-1), 0x30);
  assert.deepEqual(Uint8Array.from(io.image), firmware.image);
});

test('recognizes supported PX4 USB identities without accepting unknown devices', () => {
  const knownIds = [
    [0x26AC, 0x0010],
    [0x26AC, 0x0011],
    [0x26AC, 0x0032],
    [0x3185, 0x0035],
    [0x3162, 0x004B],
  ];
  for (const [vendorId, productId] of knownIds) {
    assert.equal(isSupportedPx4UsbId(vendorId, productId), true);
  }
  assert.equal(isSupportedPx4UsbId(0x1234, 0x5678), false);
  const named = {
    busNum: 1,
    devAddress: 2,
    serial: 'test',
    productName: 'PX4 BL FMU v6C.x',
    vendorId: 0x3185,
    productId: 0x9999,
  };
  assert.equal(isSupportedPx4Usb(named), true);
  assert.equal(isSupportedPx4Usb({ ...named, vendorId: 0x1234 }), false);
  assert.equal(isSupportedPx4Usb({ ...named, productName: 'Unrelated serial adapter' }), false);
});

const firmwarePath = process.env.PX4_FIRMWARE;
test('reads the local FMUv6X package and matches the independent CRC', {
  skip: !firmwarePath || !existsSync(firmwarePath),
}, () => {
  const metadata = parsePackage(readFileSync(firmwarePath, 'utf8'), 53);
  const image = inflateSync(Buffer.from(metadata.image, 'base64'), { maxOutputLength: metadata.image_size });
  const firmware = makeFirmware(metadata, image);
  const expected = referenceCrc(firmware.image, metadata.image_maxsize);
  assert.equal(flashCrc(firmware.image, metadata.image_maxsize), expected);
  console.log(`FMUv6X image: ${metadata.image_size} bytes, CRC: 0x${expected.toString(16)}`);
});

function heartbeat(armed) {
  // MAVLink 1 heartbeat from system 7, component 1, with autopilot = PX4.
  return Buffer.from(armed ?
    'fe090007010000000000020c800403ac4e' :
    'fe090007010000000000020c000403c263', 'hex');
}

test('checks PX4 heartbeat CRC across reads and refuses to reboot an armed vehicle', async () => {
  const parser = new Px4HeartbeatParser();
  const disarmed = heartbeat(false);
  assert.equal(parser.push(disarmed.subarray(0, 4)), undefined);
  assert.deepEqual(parser.push(disarmed.subarray(4)), { systemId: 7, armed: false });

  const io = {
    read: async buffer => {
      const data = heartbeat(true);
      buffer.set(data);
      return data.length;
    },
    write: async () => assert.fail('armed vehicle must not receive a reboot command'),
  };
  await assert.rejects(requestBootloader(io), /已解锁/);
  const command = rebootCommand(7);
  assert.equal(Buffer.from(command).toString('hex'),
    'fe2100ffbe4c00004040000000000000000000000000000000000000000000000000f600070100b74e');
});

test('sends SYSTEM_TIME with Unix microseconds and the MAVLink checksum after a PX4 heartbeat', async t => {
  t.mock.method(Date, 'now', () => 1796099696789);
  const frame = heartbeat(false);
  const incoming = [frame.subarray(0, 4), frame.subarray(4)];
  const written = [];
  const io = {
    read: async buffer => {
      assert.deepEqual(written, []);
      const fragment = incoming.shift();
      buffer.set(fragment);
      return fragment.length;
    },
    write: async buffer => {
      const count = Math.min(5, buffer.length);
      written.push(...buffer.subarray(0, count));
      return count;
    },
  };

  assert.match(await synchronizePx4Time(io), /已通过 MAVLink 发送/);
  assert.equal(Buffer.from(written).toString('hex'), 'fd07000000ffbe0200000886680c8b61068bd3');
});

test('skips SYSTEM_TIME when the PX4 heartbeat is armed or the host time is invalid', async t => {
  let now = 1796099696789;
  t.mock.method(Date, 'now', () => now);
  for (const armed of [true, false]) {
    const frame = heartbeat(armed);
    const io = {
      read: async buffer => {
        buffer.set(frame);
        return frame.length;
      },
      write: async () => assert.fail('SYSTEM_TIME must not be sent'),
    };
    assert.match(await synchronizePx4Time(io), armed ? /已解锁/ : /系统时间无效/);
    now = 0;
  }
});

test('requests a normal reboot for the expected disarmed PX4 and reports a rejected command', async t => {
  let now = 1796099696789;
  t.mock.method(Date, 'now', () => now);
  for (const [systemId, armed] of [[7, false], [9, false], [7, true]]) {
    const queue = [...heartbeat(armed)];
    const writes = [];
    const io = {
      read: async (buffer, timeout) => {
        const bytes = queue.splice(0, buffer.length);
        buffer.set(bytes);
        now += bytes.length === 0 ? timeout : 0;
        return bytes.length;
      },
      write: async buffer => {
        writes.push(Buffer.from(buffer));
        queue.push(...encodeMavlink2(77, Uint8Array.of(246, 0, 2), 0, 7, 1));
        return buffer.length;
      },
    };
    await assert.rejects(requestFirmwareReboot(io, systemId, false),
      systemId !== 7 ? /参数来源飞控/ : armed ? /已解锁/ : /MAV_RESULT 2/);
    assert.equal(writes.length, systemId === 7 && !armed ? 1 : 0);
    if (writes.length > 0) {
      assert.equal(writes[0].readFloatLE(6), 1);
      assert.equal(writes[0][36], 7);
      assert.equal(new MavlinkStreamParser().push(writes[0])[0].messageId, 76);
    }
  }
});

test('reports PX4 firmware, status, and reassembled status text from the connected system', async t => {
  let now = 1796099696789;
  t.mock.method(Date, 'now', () => now);
  const connected = Uint8Array.of(0, 0, 4, 10, 2, 12, 1, 4, 3);
  const battery = Buffer.alloc(31);
  battery.writeUInt16LE(16250, 14);
  battery[30] = 78;
  const gps = Buffer.alloc(30);
  gps[28] = 6;
  gps[29] = 17;
  const version = Buffer.alloc(60);
  version.fill(0xaa, 8, 16);
  version.writeUInt32LE(0x011006ff, 16);
  const line = `${'X'.repeat(49)}电池正常`;
  const text = Buffer.from(line);
  const first = Buffer.alloc(54);
  first[0] = 4;
  text.copy(first, 1, 0, 50);
  first[51] = 19;
  const last = Buffer.alloc(54);
  last[0] = 4;
  text.copy(last, 1, 50);
  last[51] = 19;
  last[53] = 1;
  const incoming = [
    encodeMavlink2(0, connected, 0, 7, 1),
    encodeMavlink2(1, battery, 1, 7, 1),
    encodeMavlink2(24, gps, 2, 7, 1),
    encodeMavlink2(148, version, 3, 7, 1),
    encodeMavlink2(253, Uint8Array.of(4, 66), 4, 8, 1),
    encodeMavlink2(253, first, 5, 7, 1),
    encodeMavlink2(253, last, 6, 7, 1),
  ];
  const queue = incoming.flatMap(frame => Array.from(frame));
  const parser = new MavlinkStreamParser();
  const outgoing = [];
  const cancellation = { cancelled: false };
  const snapshots = [];
  await monitorPx4Vehicle({
    read: async (buffer, timeout) => {
      const bytes = queue.splice(0, Math.min(19, buffer.length));
      buffer.set(bytes);
      now += bytes.length === 0 ? timeout : 0;
      return bytes.length;
    },
    write: async buffer => {
      outgoing.push(...parser.push(buffer));
      return buffer.length;
    },
  }, cancellation, status => {
    snapshots.push(status);
    cancellation.cancelled = snapshots.length === 2;
  });
  const status = snapshots.at(-1);
  assert.equal(status.systemId, 7);
  assert.equal(status.armed, false);
  assert.equal(status.mode, 'VTOL 起飞');
  assert.equal(status.battery, '16.25 V · 78%');
  assert.equal(status.gps, 'RTK 固定 · 17 颗');
  assert.equal(status.firmware, 'PX4 1.16.6');
  assert.deepEqual(status.messages.map(message => [message.severity, message.text]), [[4, line]]);
  assert.deepEqual(outgoing.map(frame => frame.messageId), [0, 76, 2]);
  assert.equal(outgoing[0].payload[4], 6);
  assert.equal(Buffer.from(outgoing[1].payload).readFloatLE(0), 148);
  assert.deepEqual([...outgoing[1].payload.slice(30, 32)], [7, 1]);
});

test('wakes a quiet MAVLink 1 link and reads telemetry, clock and legacy firmware version', async t => {
  const start = 1796099696789;
  let now = start;
  t.mock.method(Date, 'now', () => now);
  const parser = new MavlinkStreamParser();
  const incoming = [];
  const cancellation = { cancelled: false };
  const clock = Buffer.alloc(12);
  clock.writeBigUInt64LE(BigInt(start) * 1000n);
  const firmware = Buffer.alloc(60);
  firmware.set(Buffer.from('aabbccdd78563412', 'hex'), 36);
  const battery = Buffer.alloc(36);
  battery.fill(0xff, 10, 30);
  battery.writeUInt16LE(4200, 10);
  battery.writeUInt16LE(4100, 12);
  battery[35] = 90;
  const gps = Buffer.alloc(30);
  gps[28] = 3;
  gps[29] = 11;
  let status;
  let sequence = 0;
  const respond = (id, data) => incoming.push(...encodeMavlink1(id, data, sequence++, 7, 1));
  await monitorPx4Vehicle({
    read: async (buffer, timeout) => {
      const bytes = incoming.splice(0, buffer.length);
      buffer.set(bytes);
      now += bytes.length === 0 ? timeout : 0;
      assert.ok(now - start < 6000, 'telemetry did not arrive after probing');
      return bytes.length;
    },
    write: async frameBytes => {
      const [frame] = parser.push(frameBytes);
      assert.equal(frame.version, 1);
      if (frame.messageId === 0) {
        incoming.push(...heartbeat(false));
      } else if (frame.messageId === 76) {
        const payload = Buffer.from(frame.payload);
        const command = payload.readUInt16LE(28);
        const targetMessage = payload.readFloatLE(0);
        if (command === 520) {
          respond(148, firmware);
        } else if (targetMessage === 2) {
          respond(2, clock);
        } else if (targetMessage === 24) {
          respond(24, gps);
        } else if (targetMessage === 147) {
          respond(147, battery);
        }
      }
      return frameBytes.length;
    },
  }, cancellation, snapshot => {
    status = snapshot;
    cancellation.cancelled = Boolean(status.firmware && status.clock && status.gps && status.battery);
  });
  assert.equal(status.firmware, 'PX4 Git 12345678');
  assert.equal(status.firmwareReported, true);
  assert.equal(status.clock.unixMillis, start);
  assert.ok(status.clock.receivedAt >= start);
  assert.equal(status.battery, '8.30 V · 90%');
  assert.equal(status.gps, '3D 定位 · 11 颗');
});

test('shows a reported UTC clock in the device timezone and compares absolute time at receipt', t => {
  const timezone = process.env.TZ;
  process.env.TZ = 'Asia/Shanghai';
  t.after(() => {
    if (timezone === undefined) {
      delete process.env.TZ;
    } else {
      process.env.TZ = timezone;
    }
  });
  const unixMillis = Date.UTC(2026, 11, 1, 9, 37, 1);
  assert.equal(formatVehicleClock({ unixMillis, receivedAt: unixMillis + 200 }),
    '2026-12-01 17:37:01 UTC+08:00 · 与本机相差不到 1 秒');
  assert.equal(formatVehicleClock({ unixMillis, receivedAt: unixMillis + 8000 }),
    '2026-12-01 17:37:01 UTC+08:00 · 比本机慢 8 秒');
});

test('retries connection attempts throughout the five-second window', async () => {
  assert.equal(FLASH_CONNECT_RETRY_MS, 5000);
  let now = 0;
  let attempts = 0;
  const retries = [];
  const waits = [];
  const result = await retryFor(FLASH_CONNECT_RETRY_MS, 250, async () => {
    attempts++;
    now += 1000;
    if (attempts < 4) {
      throw new Error(`attempt ${attempts}`);
    }
    return 'connected';
  }, error => retries.push(error.message), () => now, async milliseconds => {
    waits.push(milliseconds);
    now += milliseconds;
  });
  assert.equal(result, 'connected');
  assert.equal(attempts, 4);
  assert.deepEqual(retries, ['attempt 1', 'attempt 2', 'attempt 3']);
  assert.deepEqual(waits, [250, 250, 250]);
});

test('returns the last connection error after the retry window', async () => {
  let now = 0;
  let attempts = 0;
  let retries = 0;
  await assert.rejects(retryFor(FLASH_CONNECT_RETRY_MS, 250, async () => {
    attempts++;
    now += 2000;
    throw new Error(`attempt ${attempts}`);
  }, () => {
    retries++;
  }, () => now, async milliseconds => {
    now += milliseconds;
  }), /attempt 3/);
  assert.equal(attempts, 3);
  assert.equal(retries, 2);
});
