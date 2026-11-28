const assert = require('node:assert/strict');
const fs = require('node:fs');
const { test } = require('node:test');
const path = require('node:path');

const build = process.env.PX4_TEST_BUILD;
if (!build) {
  throw new Error('Set PX4_TEST_BUILD to the compiled protocol module directory.');
}
const { encodeMavlink2, MavlinkStreamParser } = require(path.join(build, 'MavlinkFtp.js'));
const { MavlinkParameterClient, parseParameterInput, formatParameterValue, Px4ParameterType } =
  require(path.join(build, 'MavlinkParameters.js'));
const { parameterGroup, parseParameterMetadata } = require(path.join(build, 'ParameterMetadata.js'));

test('uses the PX4 firmware group and descriptions for known parameters', () => {
  const metadata = parseParameterMetadata(JSON.stringify({
    parameters: [
      { name: 'MPC_XY_VEL_MAX', group: 'Multicopter Position Control', category: 'Standard',
        shortDesc: 'Maximum horizontal velocity', longDesc: 'Applies in position control.', units: 'm/s' },
      { name: 'SENS_EN_TEST', group: 'Sensors', category: 'Advanced', rebootRequired: true },
      null,
    ],
  }));
  assert.deepEqual(metadata.get('MPC_XY_VEL_MAX'), {
    group: 'Multicopter Position Control',
    shortDescription: 'Maximum horizontal velocity',
    longDescription: 'Applies in position control.',
    units: 'm/s',
    rebootRequired: false,
  });
  assert.equal(parameterGroup(metadata.get('SENS_EN_TEST')), 'Sensors');
  assert.equal(metadata.get('SENS_EN_TEST').rebootRequired, true);
  assert.equal(parameterGroup(), '未分类');
  assert.throws(() => parseParameterMetadata('{}'), /参数说明格式无效/);
});

test('the packaged PX4 catalog provides reference groups and descriptions offline', () => {
  const catalog = fs.readFileSync(path.join(__dirname,
    '../entry/src/main/resources/rawfile/px4-parameters.json'), 'utf8');
  const metadata = parseParameterMetadata(catalog);
  assert.equal(metadata.get('SYS_AUTOSTART').group, 'System');
  assert.equal(metadata.get('MC_ROLL_P').group, 'Multicopter Attitude Control');
  assert.equal(metadata.get('MPC_XY_VEL_MAX').units, 'm/s');
  assert.ok(metadata.get('SENS_BOARD_ROT').longDescription.length > 0);
});

const { Int32, Float32 } = Px4ParameterType;
const SYSTEM = 7;
const COMPONENT = 1;

function payloadOf(frame, length) {
  const payload = new Uint8Array(length);
  payload.set(frame.payload);
  return payload;
}

function nameFrom(payload, offset) {
  return Buffer.from(payload.subarray(offset, offset + 16)).toString('ascii').split('\0')[0];
}

class MockParameters {
  constructor(parameters, options = {}) {
    this.parameters = parameters.map(parameter => ({ ...parameter }));
    this.options = options;
    this.queue = [];
    this.parser = new MavlinkStreamParser();
    this.sequence = 0;
    this.lists = 0;
    this.reads = [];
    this.writes = [];
    this.heartbeat(options.armed);
  }

  send(messageId, payload, system = SYSTEM) {
    this.queue.push(...encodeMavlink2(messageId, payload, this.sequence++, system, COMPONENT));
  }

  heartbeat(armed = false) {
    const payload = new Uint8Array(9);
    payload[5] = 12;
    payload[6] = armed ? 0x80 : 0;
    this.send(0, payload);
  }

  reply(parameter, index, system = SYSTEM) {
    const payload = new Uint8Array(25);
    const view = new DataView(payload.buffer);
    if (parameter.type === Float32) {
      view.setFloat32(0, parameter.value, true);
    } else {
      view.setInt32(0, parameter.value, true);
    }
    view.setUint16(4, this.parameters.length, true);
    view.setUint16(6, index, true);
    payload.set(Buffer.from(parameter.name), 8);
    payload[24] = parameter.type;
    this.send(22, payload, system);
  }

  async read(buffer, timeout) {
    const count = Math.min(17, buffer.length, this.queue.length);
    if (count === 0) {
      this.options.onIdle?.(timeout);
    }
    buffer.set(this.queue.splice(0, count));
    return count;
  }

  async write(buffer) {
    for (const frame of this.parser.push(buffer)) {
      if (frame.messageId === 21) {
        assert.deepEqual(Array.from(frame.payload), [SYSTEM, COMPONENT]);
        this.lists++;
        this.reply({ name: '_HASH_CHECK', type: 5, value: 50000 }, 0xffff);
        for (let index = this.parameters.length - 1; index >= 0; index--) {
          if (index !== this.options.skipIndex) {
            this.reply(this.parameters[index], index);
          }
        }
        this.reply(this.parameters[0], 0);
        this.reply({ ...this.parameters[0], value: 999 }, 0, SYSTEM + 1);
      } else if (frame.messageId === 20) {
        const payload = payloadOf(frame, 20);
        assert.deepEqual(Array.from(payload.subarray(2, 4)), [SYSTEM, COMPONENT]);
        const index = new DataView(payload.buffer).getInt16(0, true);
        const requested = index < 0 ? nameFrom(payload, 4) : index;
        this.reads.push(requested);
        const current = index < 0 ? this.parameters.findIndex(item => item.name === requested) : index;
        if (this.options.armOnRead) {
          this.heartbeat(true);
        }
        if (current >= 0) {
          this.reply(this.parameters[current], current);
        }
      } else if (frame.messageId === 23) {
        const payload = payloadOf(frame, 23);
        assert.deepEqual(Array.from(payload.subarray(4, 6)), [SYSTEM, COMPONENT]);
        const index = this.parameters.findIndex(item => item.name === nameFrom(payload, 6));
        const current = this.parameters[index];
        const view = new DataView(payload.buffer);
        assert.equal(payload[22], current.type);
        const value = current.type === Int32 ? view.getInt32(0, true) : view.getFloat32(0, true);
        this.writes.push(value);
        if (!this.options.ignoreWrite) {
          current.value = value;
        }
        this.reply({ ...current, value }, index);
      }
    }
    return buffer.length;
  }
}

test('reads the PX4 parameter table and repairs a missing index', async t => {
  let now = 0;
  t.mock.method(Date, 'now', () => now);
  const parameters = [
    { name: 'ZZ_FLOAT', type: Float32, value: Math.fround(0.1) },
    { name: 'ABCD1234EFGH5678', type: Int32, value: -2147483648 },
    { name: 'COUNT', type: Int32, value: 20 },
  ];
  const server = new MockParameters(parameters, { skipIndex: 1, onIdle: timeout => { now += timeout; } });
  const client = new MavlinkParameterClient(server);
  assert.equal(await client.connect(), SYSTEM);
  const progress = [];
  const list = await client.list((received, total) => progress.push([received, total]));
  assert.deepEqual(list, [parameters[1], parameters[2], parameters[0]]);
  assert.deepEqual(server.reads, [1]);
  assert.equal(server.lists, 1);
  assert.deepEqual(progress, [[1, 3], [2, 3], [3, 3]]);
});

test('writes the raw int32 bits once and checks the value with a separate read', async () => {
  const old = { name: 'COUNT', type: Int32, value: 7 };
  const server = new MockParameters([old]);
  const client = new MavlinkParameterClient(server);
  await client.connect();
  const value = 0x7fc00001;
  assert.deepEqual(await client.write(old, value), { ...old, value });
  assert.deepEqual(server.writes, [value]);
  assert.deepEqual(server.reads, ['COUNT', 'COUNT']);
});

test('rejects a successful-looking write echo when the readback has not changed', async () => {
  const old = { name: 'FILTER', type: Float32, value: 1 };
  const server = new MockParameters([old], { ignoreWrite: true });
  const client = new MavlinkParameterClient(server);
  await client.connect();
  await assert.rejects(client.write(old, 0.1), /回读值为 1/);
  assert.deepEqual(server.writes, [Math.fround(0.1)]);
});

test('stops writes if PX4 arms during the preflight read or if the old value changed', async () => {
  const parameter = { name: 'COUNT', type: Int32, value: 3 };
  const armed = new MockParameters([parameter], { armOnRead: true });
  const stale = new MockParameters([{ ...parameter, value: 8 }]);
  const armedClient = new MavlinkParameterClient(armed);
  const staleClient = new MavlinkParameterClient(stale);
  await armedClient.connect();
  await staleClient.connect();
  await assert.rejects(armedClient.write(parameter, 4), /已解锁/);
  await assert.rejects(staleClient.write(parameter, 4), /当前值已变化/);
  assert.deepEqual(armed.writes, []);
  assert.deepEqual(stale.writes, []);
});

test('validates numbers and displays round-trip float32 values concisely', () => {
  assert.throws(() => parseParameterInput('2147483648', Int32), /int32/);
  assert.throws(() => parseParameterInput('1.5', Int32), /int32/);
  assert.throws(() => parseParameterInput('1e40', Float32), /float32/);
  assert.equal(parseParameterInput('-2147483648', Int32), -2147483648);
  assert.equal(formatParameterValue(parseParameterInput('0.1', Float32), Float32), '0.1');
});
