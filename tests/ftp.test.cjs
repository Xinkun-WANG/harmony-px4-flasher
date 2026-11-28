const assert = require('node:assert/strict');
const { test } = require('node:test');
const path = require('node:path');

const build = process.env.PX4_TEST_BUILD;
if (!build) {
  throw new Error('Set PX4_TEST_BUILD to the compiled protocol module directory.');
}
const { MavlinkFtpClient, MavlinkStreamParser, encodeMavlink2, logStartTime } = require(path.join(build, 'MavlinkFtp.js'));
const { MavlinkParameterClient } = require(path.join(build, 'MavlinkParameters.js'));
const { flashCrc } = require(path.join(build, 'Protocol.js'));

const RESET = 2;
const LIST = 3;
const OPEN = 4;
const READ = 5;
const TERMINATE = 1;
const BURST = 15;
const ACK = 128;
const NAK = 129;
const CHUNK = 239;
const LOG_DATA_BYTES = 90;
const LOG_INDEX = '/fs/microsd/logdata.txt';
const PARAMETER_METADATA = '/etc/extras/parameters.json.xz';
const LOG_ERASE = 121;

function heartbeat(armed = false) {
  const payload = new Uint8Array(9);
  payload[5] = 12;
  payload[6] = armed ? 0x80 : 0;
  return encodeMavlink2(0, payload, 0, 7, 1);
}

function decodeRequest(frame) {
  const payload = new Uint8Array(254);
  payload.set(frame.payload);
  const view = new DataView(payload.buffer);
  const size = payload[7];
  return {
    sequence: view.getUint16(3, true),
    session: payload[5],
    opcode: payload[6],
    size,
    offset: view.getUint32(11, true),
    data: payload.slice(15, 15 + size),
  };
}

class MockFtpServer {
  constructor(image, options = {}) {
    this.image = image;
    this.options = options;
    this.path = '/fs/microsd/log/2026-11-27/flight.ulg';
    this.directories = new Map([
      ['/fs/microsd/log', ['D2026-11-27']],
      ['/fs/microsd/log/2026-11-27', [`Fflight.ulg\t${image.length}`]],
    ]);
    this.parser = new MavlinkStreamParser();
    this.outgoing = [];
    this.sequence = 0;
    this.opened = undefined;
    this.openAttempts = 0;
    this.resetCount = 0;
    this.eraseCount = 0;
    this.burstAttempts = 0;
    this.burstRequests = [];
    this.terminateCount = 0;
    this.readOffsets = [];
    this.droppedBurstChunk = false;
    this.queue(heartbeat());
  }

  queue(frame) {
    this.outgoing.push(...frame);
  }

  response(request, opcode, data = new Uint8Array(0), options = {}) {
    const payload = new Uint8Array(254);
    payload[1] = 255;
    payload[2] = 190;
    const view = new DataView(payload.buffer);
    view.setUint16(3, options.sequence ?? ((request.sequence + 1) & 0xffff), true);
    payload[5] = 0;
    payload[6] = opcode;
    payload[7] = data.length;
    payload[8] = request.opcode;
    payload[9] = options.burstComplete ? 1 : 0;
    view.setUint32(11, options.offset ?? request.offset, true);
    payload.set(data, 15);
    this.queue(encodeMavlink2(110, payload, this.sequence++, 7, 1));
    this.sequence &= 0xff;
  }

  nak(request, code, options = {}) {
    this.response(request, NAK, Uint8Array.of(code), options);
  }

  ftpFile(path) {
    if (path === this.options.metadata?.generalPath) {
      return this.options.metadata.general;
    }
    return path === this.path ? this.image : undefined;
  }

  handle(request) {
    if (request.opcode === RESET) {
      this.resetCount++;
      this.opened = undefined;
      this.response(request, ACK);
      return;
    }
    if (request.opcode === LIST) {
      const directory = Buffer.from(request.data).toString('utf8');
      const entries = this.directories.get(directory);
      if (!entries) {
        this.nak(request, 10);
        return;
      }
      if (request.offset >= entries.length) {
        this.nak(request, 6);
        return;
      }
      const selected = entries.slice(request.offset, request.offset + 1);
      const text = `${selected.join('\0')}\0`;
      this.response(request, ACK, Uint8Array.from(Buffer.from(text)));
      return;
    }
    if (request.opcode === OPEN) {
      this.openAttempts++;
      if (this.options.occupied && this.resetCount === 0) {
        this.nak(request, 5);
        return;
      }
      if (this.options.dropFirstOpen && this.openAttempts === 1) {
        return;
      }
      const filename = Buffer.from(request.data).toString('utf8');
      const file = this.ftpFile(filename);
      if (!file) {
        this.nak(request, 10);
        return;
      }
      this.opened = file;
      const size = new Uint8Array(4);
      new DataView(size.buffer).setUint32(0, file.length, true);
      this.response(request, ACK, size);
      return;
    }
    if (request.opcode === READ) {
      this.readOffsets.push(request.offset);
      if (this.options.dropFirstReadAt === request.offset && !this.droppedRead) {
        this.droppedRead = true;
        return;
      }
      if (this.options.expireReadAt === request.offset && this.openAttempts === 1) {
        this.opened = undefined;
      }
      if (!this.opened || request.offset >= this.opened.length) {
        this.nak(request, this.opened ? 6 : 4);
        return;
      }
      const data = this.opened.slice(request.offset, request.offset + request.size);
      this.response(request, ACK, data);
      return;
    }
    if (request.opcode === BURST) {
      this.burstAttempts++;
      this.burstRequests.push({ sequence: request.sequence, offset: request.offset });
      if (this.options.expireBurst?.(this.burstAttempts)) {
        this.opened = undefined;
      }
      if (this.options.unsupportedBurst) {
        this.nak(request, 7);
        return;
      }
      if (!this.opened || request.offset >= this.image.length) {
        this.nak(request, this.opened ? 6 : 4, { burstComplete: true });
        return;
      }
      if (this.options.staleBurstComplete && this.burstAttempts >= 2) {
        this.response(request, ACK, this.image.slice(0, CHUNK), {
          sequence: request.sequence,
          offset: 0,
          burstComplete: true,
        });
      }
      const chunks = [];
      for (let index = 0; index < 4; index++) {
        const offset = request.offset + index * CHUNK;
        if (offset >= this.image.length) {
          break;
        }
        chunks.push({
          offset,
          sequence: (request.sequence + 1 + index) & 0xffff,
          data: this.image.slice(offset, Math.min(offset + CHUNK, this.image.length)),
        });
      }
      let sent = chunks;
      if (this.options.dropBurstChunk && request.offset === 0 && !this.droppedBurstChunk && chunks.length >= 4) {
        this.droppedBurstChunk = true;
        sent = [chunks[0], chunks[3], chunks[2]];
      }
      const reachesEnd = chunks.length > 0 &&
        chunks[chunks.length - 1].offset + chunks[chunks.length - 1].data.length === this.image.length;
      sent.forEach((chunk, index) => {
        if (this.options.dropBurstEnd && this.burstAttempts === 1 && index === sent.length - 1) {
          return;
        }
        this.response(request, ACK, chunk.data, {
          sequence: (request.sequence + 1 + index + (this.options.sequenceJump && index === 1 ? 5 : 0)) & 0xffff,
          offset: chunk.offset,
          burstComplete: this.options.terminalEof && reachesEnd ? false : index === sent.length - 1,
        });
      });
      if (this.options.terminalEof && reachesEnd) {
        this.nak(request, 6, {
          sequence: (request.sequence + sent.length + 1) & 0xffff,
          offset: this.image.length,
          burstComplete: true,
        });
      }
      return;
    }
    if (request.opcode === TERMINATE) {
      this.terminateCount++;
      this.opened = undefined;
      this.response(request, ACK);
      return;
    }
    this.nak(request, 7);
  }

  handleFrame(frame) {
    if (frame.messageId === 110) {
      this.handle(decodeRequest(frame));
    } else if (frame.messageId === 76 && this.options.metadata) {
      const view = new DataView(frame.payload.buffer, frame.payload.byteOffset, frame.payload.byteLength);
      assert.equal(view.getUint16(28, true), 512);
      assert.deepEqual(Array.from(frame.payload.subarray(30, 32)), [7, 1]);
      const messageId = view.getFloat32(0, true);
      const metadata = this.options.metadata;
      if (messageId === metadata.messageId) {
        const payload = new Uint8Array(messageId === 397 ? 108 : 212);
        payload.set(Buffer.from(`mftp://${metadata.generalPath}`), messageId === 397 ? 8 : 12);
        this.queue(encodeMavlink2(messageId, payload, this.sequence++, 7, 1));
      }
    } else if (frame.messageId === LOG_ERASE) {
      assert.deepEqual(Array.from(frame.payload), [7, 1]);
      this.eraseCount++;
      if (!this.options.ignoreLogErase) {
        this.directories.set('/fs/microsd/log', []);
      }
    }
  }

  async write(buffer) {
    for (const frame of this.parser.push(buffer)) {
      this.handleFrame(frame);
    }
    return buffer.length;
  }

  async read(buffer, timeoutMs) {
    const count = Math.min(this.options.readSize ?? 11, buffer.length, this.outgoing.length);
    if (count === 0) {
      this.options.onIdle?.(timeoutMs);
    }
    buffer.set(this.outgoing.splice(0, count));
    return count;
  }
}

test('reads the standard PX4 metadata file on a device without component metadata discovery', async t => {
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const bytes = new Uint8Array(CHUNK * 2 + 15).map((_, index) => index % 251);
  const server = new MockFtpServer(bytes, { onIdle: timeout => { now += timeout; } });
  server.path = PARAMETER_METADATA;
  const client = new MavlinkFtpClient(server);
  assert.deepEqual(await client.readParameterMetadata(7, data => Buffer.from(data).toString('utf8')), bytes);
  assert.deepEqual(server.readOffsets, [0, CHUNK, CHUNK * 2]);
  assert.equal(server.terminateCount, 1);
  assert.equal(server.resetCount, 0);
});

test('a missing PX4 parameter metadata file does not close another FTP session', async t => {
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const server = new MockFtpServer(new Uint8Array(10), { onIdle: timeout => { now += timeout; } });
  const client = new MavlinkFtpClient(server);
  await assert.rejects(client.readParameterMetadata(7, data => Buffer.from(data).toString('utf8')), /FTP 命令 4 失败/);
  assert.equal(server.terminateCount, 0);
  assert.equal(server.resetCount, 0);
});

for (const messageId of [397, 395]) {
  test(`follows parameter metadata advertised by MAVLink message ${messageId} and checks its CRC`, async t => {
    let now = 0;
    t.mock.method(Date, 'now', () => now);
    const content = Buffer.from('{"parameters":[{"name":"SYS_AUTOSTART","group":"System"}]}');
    const metadata = { messageId, generalPath: '/custom/general.json', general: undefined };
    const server = new MockFtpServer(content, { metadata, onIdle: timeout => { now += timeout; } });
    server.path = '/custom/params.json';
    const encodedGeneral = fileCrc => Buffer.from(JSON.stringify({ metadataTypes: [
      { type: 4, uri: 'mftp://etc/extras/events.json.xz' },
      { type: 1, uri: 'mftp://custom/params.json', fileCrc },
    ] }));
    metadata.general = encodedGeneral(flashCrc(content, content.length));
    const decode = data => Buffer.from(data).toString('utf8');
    assert.deepEqual(await new MavlinkFtpClient(server).readParameterMetadata(7, decode), new Uint8Array(content));
    assert.equal(server.terminateCount, 2);
    metadata.general = encodedGeneral(0);
    server.queue(heartbeat());
    await assert.rejects(new MavlinkFtpClient(server).readParameterMetadata(7, decode), /CRC 校验失败/);
  });
}

test('reuses the parameter connection and recovers a busy metadata session and one lost read', async t => {
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const bytes = new Uint8Array(CHUNK + 1).fill(42);
  const server = new MockFtpServer(bytes, {
    occupied: true, dropFirstReadAt: CHUNK, onIdle: timeout => { now += timeout; },
  });
  server.path = PARAMETER_METADATA;
  const client = new MavlinkParameterClient(server);
  await client.connect();
  const diagnostics = [];
  const result = await client.readMetadata(data => Buffer.from(data).toString('utf8'),
    line => diagnostics.push(line));
  assert.deepEqual(result, bytes);
  assert.equal(server.resetCount, 1);
  assert.deepEqual(server.readOffsets, [0, CHUNK, CHUNK]);
  assert.ok(diagnostics.some(line => line.includes('无可用会话')));
});

test('checks the standard board path when the advertised component index cannot be opened', async t => {
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const bytes = Uint8Array.of(12, 34);
  const server = new MockFtpServer(bytes, {
    metadata: { messageId: 397, generalPath: '/missing/general.json' },
    onIdle: timeout => { now += timeout; },
  });
  server.path = PARAMETER_METADATA;
  const diagnostics = [];
  const client = new MavlinkFtpClient(server, line => diagnostics.push(line));
  assert.deepEqual(await client.readParameterMetadata(7, data => Buffer.from(data).toString('utf8')), bytes);
  assert.ok(diagnostics.some(line => line.includes('组件索引读取或解析失败')));
  assert.equal(server.terminateCount, 1);
});

class MockLogDataServer extends MockFtpServer {
  constructor(image, options = {}) {
    super(image, { readSize: 1024, ...options });
    this.logDataImage = options.logDataImage ?? image;
    this.index = Buffer.from(`1720000000 ${image.length} ${this.path}\n`);
    this.dataRequests = [];
    this.endRequests = 0;
    this.logListed = false;
  }

  ftpFile(path) {
    return path === LOG_INDEX && this.logListed ? this.index : super.ftpFile(path);
  }

  replyLogFrame(messageId, payload) {
    this.queue(encodeMavlink2(messageId, payload, this.sequence++ & 0xff, 7, 1));
  }

  handleFrame(frame) {
    if (frame.messageId === 117) {
      assert.deepEqual(Array.from(frame.payload), [0, 0, 255, 255, 7, 1]);
      this.logListed = true;
      const data = new Uint8Array(14);
      const view = new DataView(data.buffer);
      view.setUint32(0, 1720000000, true);
      view.setUint32(4, this.image.length, true);
      view.setUint16(10, 1, true);
      view.setUint16(12, 1, true);
      this.replyLogFrame(118, data);
    } else if (frame.messageId === 119) {
      assert.ok(this.logListed);
      assert.deepEqual(Array.from(frame.payload.subarray(10)), [7, 1]);
      const view = new DataView(frame.payload.buffer, frame.payload.byteOffset, frame.payload.byteLength);
      const offset = view.getUint32(0, true);
      const length = view.getUint32(4, true);
      assert.equal(view.getUint16(8, true), 0);
      assert.equal(offset % LOG_DATA_BYTES, 0);
      this.dataRequests.push({ offset, length });
      if (this.options.armOnLogData) {
        this.queue(heartbeat(true));
        return;
      }
      const end = Math.min(offset + length, this.options.logDataLimit ?? this.logDataImage.length);
      for (let start = offset; start < end; start += LOG_DATA_BYTES) {
        if (this.options.dropLogDataChunk && this.dataRequests.length === 1 && start === LOG_DATA_BYTES) {
          continue;
        }
        if (this.options.dropLogDataAt?.(start, this.dataRequests.length)) {
          continue;
        }
        const contents = this.logDataImage.subarray(start, Math.min(start + LOG_DATA_BYTES, end));
        const payload = new Uint8Array(97);
        new DataView(payload.buffer).setUint32(0, start, true);
        payload[6] = contents.length;
        payload.set(contents, 7);
        this.replyLogFrame(120, payload);
      }
      this.options.onLogDataRequest?.(this.dataRequests.length);
    } else if (frame.messageId === 122) {
      assert.deepEqual(Array.from(frame.payload), [7, 1]);
      this.endRequests++;
    } else {
      super.handleFrame(frame);
    }
  }
}

function makeLog(size) {
  const image = Uint8Array.from({ length: size }, (_, index) => (index * 31 + 7) & 0xff);
  image.set([0x55, 0x4c, 0x6f, 0x67, 0x01, 0x12, 0x35]);
  return image;
}

function descriptor(image) {
  return {
    path: '/fs/microsd/log/2026-11-27/flight.ulg',
    name: 'flight.ulg',
    relativePath: '2026-11-27/flight.ulg',
    size: image.length,
  };
}

class MemorySink {
  constructor(size) {
    this.data = new Uint8Array(size);
  }

  async write(offset, data) {
    this.data.set(data, offset);
  }
}

test('uses LOG_DATA on a matched USB log and requests only the missing range', async () => {
  const image = makeLog(256 * 1024 + 137);
  image.fill(0, image.length - 30);
  const file = descriptor(image);
  const server = new MockLogDataServer(image, { dropLogDataChunk: true });
  const diagnostics = [];
  const client = new MavlinkFtpClient(server, message => diagnostics.push(message));
  const sink = new MemorySink(image.length);
  await client.prepareLogData([file]);
  await client.download(file, sink, () => {});
  assert.deepEqual(sink.data, image);
  assert.deepEqual(server.dataRequests[1], { offset: LOG_DATA_BYTES, length: LOG_DATA_BYTES });
  assert.equal(server.burstAttempts, 0);
  assert.equal(server.endRequests, 2);
  assert.match(diagnostics.at(-1), /LOG_DATA.*次区间请求/);
  assert.match(diagnostics.at(-2), new RegExp(`首轮 3 次 / ${image.length - LOG_DATA_BYTES} 新字节`));
  assert.match(diagnostics.at(-2), /补读 1 次 \/ 90 新字节/);
});

test('continues over FTP at the verified offset if LOG_DATA stalls', async t => {
  const image = makeLog(256 * 1024);
  const file = descriptor(image);
  const prefix = 4 * LOG_DATA_BYTES;
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const server = new MockLogDataServer(image, {
    logDataLimit: prefix,
    onIdle: timeout => { now += timeout; },
  });
  const diagnostics = [];
  const client = new MavlinkFtpClient(server, message => diagnostics.push(message));
  const sink = new MemorySink(image.length);
  const write = sink.write.bind(sink);
  sink.write = async (offset, data) => {
    await write(offset, data);
    if (offset === 0) {
      now += 17;
    }
  };
  const progress = [];
  await client.prepareLogData([file]);
  await client.download(file, sink, bytes => progress.push(bytes));
  assert.equal(now, 4017);
  assert.equal(server.burstRequests[0].offset, prefix);
  assert.ok(progress.every((bytes, index) => index === 0 || bytes >= progress[index - 1]));
  assert.deepEqual(sink.data, image);
  assert.match(diagnostics.at(-1), /起始偏移 360/);
  const timing = diagnostics.find(message => message.startsWith('LOG_DATA 诊断'));
  assert.match(timing, /首轮 1 次 \/ 360 新字节 \/ 3000 ms（等首个新包 0 ms）/);
  assert.match(timing, /补读 1 次 \/ 0 新字节 \/ 1000 ms（等首个新包 1000 ms）/);
  assert.match(timing, /等包到期 2 次.*本地写入 17 ms/);
});

test('stops a USB test at the retained LOG_DATA bytes when the transfer stalls', async t => {
  const image = makeLog(256 * 1024);
  const file = descriptor(image);
  const prefix = 4 * LOG_DATA_BYTES;
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const server = new MockLogDataServer(image, {
    logDataLimit: prefix,
    onIdle: timeout => { now += timeout; },
  });
  const client = new MavlinkFtpClient(server, undefined, 1024, false);
  const sink = new MemorySink(image.length);
  await client.prepareLogData([file]);
  await assert.rejects(client.download(file, sink, () => {}), /LOG_DATA.*区间未补齐.*360/);
  assert.deepEqual(sink.data.subarray(0, prefix), image.subarray(0, prefix));
  assert.equal(server.burstAttempts, 0);
  assert.equal(server.endRequests, 2);
});

test('allows a nearly complete LOG_DATA probe to repair gaps after the first-pass deadline', async t => {
  const image = makeLog(256 * 1024);
  const file = descriptor(image);
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const server = new MockLogDataServer(image, {
    dropLogDataChunk: true,
    onLogDataRequest: count => { now += count === 1 ? 3913 : 100; },
    onIdle: timeout => { now += timeout; },
  });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.prepareLogData([file]);
  await client.download(file, sink, () => {});
  assert.deepEqual(server.dataRequests[1], { offset: LOG_DATA_BYTES, length: LOG_DATA_BYTES });
  assert.equal(server.burstAttempts, 0);
  assert.deepEqual(sink.data, image);
});

test('continues with LOG_DATA when a later window needs more time to fill gaps', async t => {
  const image = makeLog(256 * 1024);
  const file = descriptor(image);
  const hole = 90 * (728 + 10);
  const missing = 90 * 220;
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const server = new MockLogDataServer(image, {
    dropLogDataAt: (offset, request) => request === 2 && offset >= hole && offset < hole + missing,
    onLogDataRequest: count => { now += count === 2 ? 11200 : 100; },
    onIdle: timeout => { now += timeout; },
  });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.prepareLogData([file]);
  await client.download(file, sink, () => {});
  assert.deepEqual(server.dataRequests[2], { offset: hole, length: missing });
  assert.equal(server.burstAttempts, 0);
  assert.deepEqual(sink.data, image);
});

test('preserves verified LOG_DATA ranges after a hole when FTP takes over', async t => {
  const image = makeLog(256 * 1024);
  const file = descriptor(image);
  const hole = LOG_DATA_BYTES * 4;
  const frontier = LOG_DATA_BYTES * 10;
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const server = new MockLogDataServer(image, {
    logDataLimit: frontier,
    dropLogDataAt: offset => offset === hole,
    onIdle: timeout => { now += timeout; },
  });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  const progress = [];
  await client.prepareLogData([file]);
  await client.download(file, sink, bytes => progress.push(bytes));
  assert.equal(now, 4000);
  assert.equal(server.burstRequests[0].offset, frontier);
  assert.deepEqual(server.readOffsets, [0, 0, hole]);
  assert.deepEqual(progress.slice(0, 3), [0, frontier - LOG_DATA_BYTES, frontier - LOG_DATA_BYTES]);
  assert.ok(progress.every((bytes, index) => index === 0 || bytes >= progress[index - 1]));
  assert.deepEqual(sink.data, image);
});

test('uses FTP from byte zero when the LOG_DATA sample belongs to a different log', async () => {
  const image = makeLog(256 * 1024);
  const other = image.slice();
  other[50] ^= 0xff;
  const file = descriptor(image);
  const server = new MockLogDataServer(image, { logDataImage: other });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.prepareLogData([file]);
  await client.download(file, sink, () => {});
  assert.equal(server.dataRequests.length, 1);
  assert.equal(server.burstRequests[0].offset, 0);
  assert.deepEqual(sink.data, image);
});

test('ends LOG_DATA without falling back to FTP if the vehicle arms', async () => {
  const image = makeLog(256 * 1024);
  const file = descriptor(image);
  const server = new MockLogDataServer(image, { armOnLogData: true });
  const client = new MavlinkFtpClient(server);
  await client.prepareLogData([file]);
  await assert.rejects(client.download(file, new MemorySink(image.length), () => {}), /已停止传输/);
  assert.equal(server.burstAttempts, 0);
  assert.equal(server.endRequests, 2);
});

test('lists ULog files and repairs dropped and reordered chunks with following bursts', async () => {
  const image = makeLog(CHUNK * 6 + 73);
  const server = new MockFtpServer(image, {
    dropBurstChunk: true,
    onIdle: () => assert.fail('current burst completion should be accepted even if its data arrived late'),
  });
  const client = new MavlinkFtpClient(server);
  await client.initialize();
  const logs = await client.listLogFiles();
  assert.deepEqual(logs, [descriptor(image)]);
  const sink = new MemorySink(image.length);
  const progress = [];
  await client.download(logs[0], sink, (completed, total) => progress.push([completed, total]));
  assert.deepEqual(sink.data, image);
  assert.deepEqual(server.readOffsets, [CHUNK]);
  assert.deepEqual(progress.at(-1), [image.length, image.length]);
  assert.equal(server.terminateCount, 1);
});

test('lists dated logs oldest first and sorts session logs numerically in the card order', async () => {
  const root = '/fs/microsd/log';
  const server = new MockFtpServer(makeLog(1200));
  server.directories = new Map([
    [root, ['Dsess1000', 'D2026-11-28', 'Dsess999', 'D2026-09-21']],
    [`${root}/sess1000`, ['Flog1000.ulg\t1200', 'Flog999.ulg\t1200']],
    [`${root}/2026-11-28`, ['F08_00_00.ulg\t1200', 'F07_00_00.ulg\t1200']],
    [`${root}/sess999`, ['Flog101.ulg\t1200']],
    [`${root}/2026-09-21`, ['F07_34_37.ulg\t1200']],
  ]);
  const logs = await new MavlinkFtpClient(server).listLogFiles();
  assert.deepEqual(logs.map(file => file.relativePath), [
    'sess999/log101.ulg',
    'sess1000/log999.ulg',
    '2026-09-21/07_34_37.ulg',
    '2026-11-28/07_00_00.ulg',
    'sess1000/log1000.ulg',
    '2026-11-28/08_00_00.ulg',
  ]);
});

test('shows the recorded start time only when the log path contains a valid date and time', () => {
  assert.equal(logStartTime('2026-09-21/07_34_37.ulg'), '2026-09-21 07:34:37');
  assert.equal(logStartTime('2024-02-29/07_34_37_replayed.ulg'), '2024-02-29 07:34:37');
  assert.equal(logStartTime('2026-02-29/07_34_37.ulg'), undefined);
  assert.equal(logStartTime('sess101/log102.ulg'), undefined);
});

test('sends one LOG_ERASE to the PX4 autopilot and verifies the directory is empty', async () => {
  const image = makeLog(1200);
  const server = new MockFtpServer(image);
  const client = new MavlinkFtpClient(server);
  assert.deepEqual(await client.listLogFiles(), [descriptor(image)]);
  server.queue(heartbeat());
  assert.deepEqual(await client.eraseAllLogs(), { remainingFiles: 0, logs: [] });
  assert.equal(server.eraseCount, 1);
});

test('reports files remaining after an unacknowledged erase, including files hidden from downloads', async () => {
  const image = makeLog(1200);
  const server = new MockFtpServer(image, { ignoreLogErase: true });
  server.directories.get('/fs/microsd/log/2026-11-27').push('Fempty.ulg\t0', 'Fencrypted.ulge\t1200');
  const result = await new MavlinkFtpClient(server).eraseAllLogs();
  assert.deepEqual(result, { remainingFiles: 3, logs: [descriptor(image)] });
  assert.equal(server.eraseCount, 1);
});

test('does not send a log erase while PX4 is armed', async () => {
  const server = new MockFtpServer(makeLog(1200));
  const client = new MavlinkFtpClient(server);
  await client.listLogFiles();
  server.queue(heartbeat(true));
  await assert.rejects(client.eraseAllLogs(), /已解锁/);
  assert.equal(server.eraseCount, 0);
});

test('treats terminal burst EOF as completion and fills remaining holes', async () => {
  const image = makeLog(CHUNK * 6 + 73);
  const server = new MockFtpServer(image, { dropBurstChunk: true, terminalEof: true });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  const progress = [];
  await client.download(descriptor(image), sink, (completed, total) => progress.push([completed, total]));
  assert.deepEqual(sink.data, image);
  assert.deepEqual(server.readOffsets, [CHUNK]);
  assert.ok(progress.slice(0, -1).some(([completed]) => completed === CHUNK * 3));
  for (let index = 1; index < progress.length; index++) {
    assert.ok(progress[index][0] >= progress[index - 1][0]);
  }
  assert.deepEqual(progress.at(-1), [image.length, image.length]);
  assert.equal(server.terminateCount, 1);
});

test('ignores stale burst completion packets instead of stalling', async () => {
  const image = makeLog(CHUNK * 6 + 73);
  const server = new MockFtpServer(image, { staleBurstComplete: true });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.download(descriptor(image), sink, () => {});
  assert.deepEqual(sink.data, image);
  assert.ok(server.burstAttempts >= 2);
  assert.equal(server.terminateCount, 1);
});

test('accepts sequence jumps and still waits for terminal EOF', async () => {
  const image = makeLog(CHUNK * 2);
  const server = new MockFtpServer(image, { sequenceJump: true });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.download(descriptor(image), sink, () => {});
  assert.deepEqual(sink.data, image);
  assert.equal(server.burstAttempts, 2);
});

test('anchors the next burst request to the last incoming sequence', async () => {
  const image = makeLog(CHUNK * 6 + 73);
  const server = new MockFtpServer(image);
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.download(descriptor(image), sink, () => {});
  const requests = server.burstRequests.filter(request => request.offset < image.length);
  assert.equal(requests.length, 2);
  assert.deepEqual(requests.map(request => request.offset), [0, CHUNK * 4]);
  assert.equal(requests[1].sequence, (requests[0].sequence + 5) & 0xffff);
});

test('reopens an expired FTP burst session at the current offset and keeps earlier holes', async () => {
  const image = makeLog(CHUNK * 9 + 15);
  const server = new MockFtpServer(image, { dropBurstChunk: true, expireBurst: attempt => attempt === 2 });
  const diagnostics = [];
  const client = new MavlinkFtpClient(server, message => diagnostics.push(message));
  const sink = new MemorySink(image.length);
  const progress = [];
  await client.download(descriptor(image), sink, count => progress.push(count));
  assert.equal(server.openAttempts, 2);
  assert.equal(server.resetCount, 2);
  assert.deepEqual(server.burstRequests.slice(0, 3).map(request => request.offset), [0, CHUNK * 4, CHUNK * 4]);
  assert.deepEqual(server.readOffsets, [CHUNK]);
  assert.ok(progress.every((bytes, index) => index === 0 || bytes >= progress[index - 1]));
  assert.deepEqual(sink.data, image);
  assert.match(diagnostics.at(-1), /重开会话 1 次/);
});

test('reopens an expired FTP session while backfilling a hole after burst EOF', async () => {
  const image = makeLog(CHUNK * 6 + 13);
  const server = new MockFtpServer(image, { dropBurstChunk: true, expireReadAt: CHUNK });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.download(descriptor(image), sink, () => {});
  assert.equal(server.openAttempts, 2);
  assert.deepEqual(server.readOffsets, [CHUNK, CHUNK]);
  assert.deepEqual(sink.data, image);
});

test('checks the file size again on reopening and limits repeated session recovery', async () => {
  const image = makeLog(CHUNK * 6);
  const stalled = new MockFtpServer(image, { expireBurst: attempt => attempt >= 2 });
  const stalledClient = new MavlinkFtpClient(stalled);
  await assert.rejects(stalledClient.download(descriptor(image), new MemorySink(image.length), () => {}), /会话无效/);
  assert.equal(stalled.openAttempts, 4);
  assert.equal(stalled.terminateCount, 1);

  const changed = new MockFtpServer(image, { expireBurst: attempt => attempt === 2 });
  const ftpFile = changed.ftpFile.bind(changed);
  changed.ftpFile = path => changed.openAttempts === 2 ? image.subarray(0, image.length - 1) : ftpFile(path);
  const changedClient = new MavlinkFtpClient(changed);
  await assert.rejects(changedClient.download(descriptor(image), new MemorySink(image.length), () => {}), /日志尺寸已变化/);
  assert.equal(changed.burstAttempts, 2);
  assert.equal(changed.terminateCount, 1);
});

test('resumes from the received offset after a dropped burst-ending packet', async t => {
  const image = makeLog(CHUNK * 7);
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const server = new MockFtpServer(image, {
    dropBurstEnd: true,
    onIdle: timeoutMs => { now += timeoutMs; },
  });
  const diagnostics = [];
  const client = new MavlinkFtpClient(server, message => diagnostics.push(message));
  const sink = new MemorySink(image.length);
  await client.download(descriptor(image), sink, () => {});
  assert.deepEqual(sink.data, image);
  assert.deepEqual(server.burstRequests.slice(0, 2).map(request => request.offset), [0, CHUNK * 3]);
  assert.deepEqual(server.readOffsets, []);
  assert.equal(now, 3000);
  assert.match(diagnostics.at(-1), /超时 1 次（3000 ms）/);
});

test('waits for the current burst during a 1.25-second gap in replies', async t => {
  const image = makeLog(CHUNK * 7);
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const server = new MockFtpServer(image, {
    dropBurstEnd: true,
    onIdle: timeoutMs => {
      now += timeoutMs;
      if (now === 1250) {
        const first = server.burstRequests[0];
        server.response({ ...first, opcode: BURST }, ACK, image.slice(CHUNK * 3, CHUNK * 4), {
          sequence: (first.sequence + 4) & 0xffff,
          offset: CHUNK * 3,
          burstComplete: true,
        });
      }
    },
  });
  const diagnostics = [];
  const client = new MavlinkFtpClient(server, message => diagnostics.push(message));
  const sink = new MemorySink(image.length);
  await client.download(descriptor(image), sink, () => {});
  assert.equal(now, 1250);
  assert.deepEqual(sink.data, image);
  assert.deepEqual(server.burstRequests.map(request => request.offset), [0, CHUNK * 4, image.length]);
  assert.match(diagnostics.at(-1), /超时 0 次（0 ms）/);
});

test('resynchronizes at valid MAVLink frames after bytes are lost inside an FTP frame', () => {
  const payload = new Uint8Array(254).fill(0x5e);
  const damaged = encodeMavlink2(110, payload, 1).subarray(0, 80);
  const valid = encodeMavlink2(110, payload, 2);
  const stream = Buffer.concat([damaged, heartbeat(), valid]);
  const parser = new MavlinkStreamParser();
  assert.deepEqual(parser.push(stream.subarray(0, 240)), []);
  const frames = parser.push(stream.subarray(240));
  assert.deepEqual(frames.map(frame => frame.messageId), [0, 110]);
  assert.deepEqual(Buffer.from(frames[1].payload), Buffer.from(payload));
  assert.equal(parser.checksumErrors, 1);
});

test('falls back to ordered reads when burst download is unsupported', async () => {
  const image = makeLog(CHUNK * 2 + 40);
  const server = new MockFtpServer(image, { unsupportedBurst: true });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.download(descriptor(image), sink, () => {});
  assert.deepEqual(sink.data, image);
  assert.equal(server.burstAttempts, 1);
  assert.equal(server.readOffsets.length, 3);
});

test('stops a USB test when the firmware rejects BurstReadFile', async () => {
  const image = makeLog(CHUNK * 2 + 40);
  const server = new MockFtpServer(image, { unsupportedBurst: true });
  const client = new MavlinkFtpClient(server, undefined, 1024, false);
  await assert.rejects(client.download(descriptor(image), new MemorySink(image.length), () => {}), /命令 15.*未知命令/);
  assert.equal(server.burstAttempts, 1);
  assert.deepEqual(server.readOffsets, []);
  assert.equal(server.terminateCount, 1);
});

test('checks that the transport can send a command after receiving a heartbeat', async () => {
  const server = new MockFtpServer(makeLog(CHUNK));
  const client = new MavlinkFtpClient(server);
  await client.initialize();
  assert.equal(server.resetCount, 0);
  server.write = async () => { throw new Error('USB Bulk OUT (errno=13)'); };
  await assert.rejects(client.prepareDownload(), /USB Bulk OUT \(errno=13\)/);
  assert.equal(server.resetCount, 0);
});

test('retransmits an FTP command when its response is lost', async () => {
  const image = makeLog(CHUNK + 20);
  const server = new MockFtpServer(image, { dropFirstOpen: true, unsupportedBurst: true });
  const client = new MavlinkFtpClient(server);
  const sink = new MemorySink(image.length);
  await client.download(descriptor(image), sink, () => {});
  assert.equal(server.openAttempts, 2);
  assert.deepEqual(sink.data, image);
});

test('cancels a log download and closes the FTP session', async () => {
  const image = makeLog(CHUNK * 5);
  const server = new MockFtpServer(image);
  const client = new MavlinkFtpClient(server);
  const cancellation = { cancelled: false };
  const sink = new MemorySink(image.length);
  const originalWrite = sink.write.bind(sink);
  sink.write = async (offset, data) => {
    await originalWrite(offset, data);
    cancellation.cancelled = true;
  };
  await assert.rejects(client.download(descriptor(image), sink, () => {}, cancellation), /已取消/);
  assert.equal(server.terminateCount, 1);
});
