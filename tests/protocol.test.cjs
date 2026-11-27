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
const { Px4HeartbeatParser, rebootCommand, requestBootloader } = require(path.join(build, 'Mavlink.js'));
const { FLASH_CONNECT_RETRY_MS, FIRMWARE_TARGETS, isSupportedPx4Usb, isSupportedPx4UsbId,
  projectFirmwareCandidates, retryFor } = require(path.join(build, 'Workflow.js'));

function referenceCrc(image, size) {
  const flash = Buffer.alloc(size, 0xff);
  flash.set(image);
  return ~crc32(flash, 0xffffffff) >>> 0;
}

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
