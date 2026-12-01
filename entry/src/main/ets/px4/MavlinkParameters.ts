import { translate } from './I18n';
import { encodeMavlink2, isPx4Heartbeat, MavlinkFrameReader, MavlinkFtpClient, offerPx4SystemTime,
  SYSTEM_TIME_ID } from './MavlinkFtp';
import { writeAll } from './Protocol';
import type { SerialTransport } from './Protocol';

const PARAM_REQUEST_READ = 20;
const PARAM_REQUEST_LIST = 21;
const PARAM_VALUE = 22;
const PARAM_SET = 23;
const PARAM_ID_LENGTH = 16;
const REQUEST_TIMEOUT_MS = 1500;
const LIST_TIMEOUT_MS = 60000;

export enum Px4ParameterType {
  Int32 = 6,
  Float32 = 9,
}

export interface Px4Parameter {
  name: string;
  type: Px4ParameterType;
  value: number;
}

interface ParameterReply {
  parameter: Px4Parameter;
  index: number;
  count: number;
}

export function parseParameterInput(text: string, type: Px4ParameterType): number {
  const input = text.trim();
  if (!/^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/.test(input)) {
    throw new Error(translate('请输入有效的数值。'));
  }
  const value = Number(input);
  if (type === Px4ParameterType.Int32) {
    if (!/^[+-]?\d+$/.test(input) || !Number.isInteger(value) || value < -2147483648 || value > 2147483647) {
      throw new Error(translate('请输入 int32 范围内的整数。'));
    }
    return value;
  }
  const rounded = Math.fround(value);
  if (type !== Px4ParameterType.Float32 || !Number.isFinite(rounded)) {
    throw new Error(translate('请输入 float32 范围内的有限数值。'));
  }
  return rounded;
}

export function formatParameterValue(value: number, type: Px4ParameterType): string {
  if (type === Px4ParameterType.Float32 && Number.isFinite(value)) {
    for (let digits = 1; digits <= 9; digits++) {
      const candidate = Number(value.toPrecision(digits));
      if (Math.fround(candidate) === value) {
        return Object.is(value, -0) ? '-0' : candidate.toString();
      }
    }
  }
  return value.toString();
}

function copyParamName(name: string, payload: Uint8Array, offset: number): void {
  for (let index = 0; index < name.length; index++) {
    payload[offset + index] = name.charCodeAt(index);
  }
}

function parseReply(payload: Uint8Array): ParameterReply | undefined {
  if (payload.length < 25) {
    return undefined;
  }
  const type = payload[24];
  if (type !== Px4ParameterType.Int32 && type !== Px4ParameterType.Float32) {
    return undefined;
  }
  let name = '';
  for (let index = 8; index < 8 + PARAM_ID_LENGTH && payload[index] !== 0; index++) {
    name += String.fromCharCode(payload[index]);
  }
  if (!/^[A-Za-z0-9_]{1,16}$/.test(name) || name === '_HASH_CHECK') {
    return undefined;
  }
  const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
  return {
    parameter: {
      name, type, value: type === Px4ParameterType.Int32 ? view.getInt32(0, true) : view.getFloat32(0, true),
    },
    count: view.getUint16(4, true),
    index: view.getUint16(6, true),
  };
}

export class MavlinkParameterClient {
  private transport: SerialTransport;
  private reader: MavlinkFrameReader;
  private checkCancelled?: () => void;
  private diagnostic?: (message: string) => void;
  private sequence: number = 0;
  private target: number = 0;
  private armed: boolean = false;

  constructor(transport: SerialTransport, readBytes: number = 1024, checkCancelled?: () => void,
    diagnostic?: (message: string) => void) {
    this.transport = transport;
    this.reader = new MavlinkFrameReader(transport, readBytes);
    this.checkCancelled = checkCancelled;
    this.diagnostic = diagnostic;
  }

  async connect(expectedSystemId?: number): Promise<number> {
    const deadline = Date.now() + 6000;
    for (let frame = await this.reader.nextFrame(deadline, this.checkCancelled); frame;
      frame = await this.reader.nextFrame(deadline, this.checkCancelled)) {
      if (isPx4Heartbeat(frame)) {
        if (frame.signed) {
          throw new Error(translate('暂不支持带 MAVLink 签名的参数操作。'));
        }
        if (expectedSystemId !== undefined && frame.systemId !== expectedSystemId) {
          throw new Error(translate('飞控系统 ID 已变化。'));
        }
        this.target = frame.systemId;
        this.armed = ((frame.payload[6] ?? 0) & 0x80) !== 0;
        const result = await offerPx4SystemTime(frame, payload => this.send(SYSTEM_TIME_ID, payload));
        this.diagnostic?.(result);
        return this.target;
      }
    }
    throw new Error(translate('未收到 PX4 MAVLink 心跳。请确认飞控处于 PX4 运行态。'));
  }

  async list(report?: (received: number, total: number) => void): Promise<Px4Parameter[]> {
    const parameters = new Map<number, Px4Parameter>();
    let count = 0;
    const deadline = Date.now() + LIST_TIMEOUT_MS;
    const accept = (reply: ParameterReply): boolean => {
      if (reply.index >= reply.count) {
        return false;
      }
      if (count !== 0 && reply.count !== count) {
        throw new Error(translate('飞控参数列表已变化，请重新读取。'));
      }
      count = reply.count;
      const added = !parameters.has(reply.index);
      parameters.set(reply.index, reply.parameter);
      if (added) {
        report?.(parameters.size, count);
      }
      return added;
    };

    for (let attempt = 0; attempt < 2 && count === 0; attempt++) {
      await this.send(PARAM_REQUEST_LIST, Uint8Array.of(this.target, 1));
      let idle = Math.min(deadline, Date.now() + 2 * REQUEST_TIMEOUT_MS);
      while (count === 0 || parameters.size < count) {
        const reply = await this.nextValue(idle);
        if (!reply) {
          break;
        }
        if (accept(reply)) {
          idle = Math.min(deadline, Date.now() + REQUEST_TIMEOUT_MS);
        }
      }
    }
    if (count === 0) {
      throw new Error(translate('飞控未返回参数列表。'));
    }

    for (let index = 0; index < count && parameters.size < count && Date.now() < deadline; index++) {
      for (let attempt = 0; attempt < 2 && !parameters.has(index) && Date.now() < deadline; attempt++) {
        await this.sendRead(index, '');
        const until = Math.min(deadline, Date.now() + REQUEST_TIMEOUT_MS);
        while (!parameters.has(index)) {
          const reply = await this.nextValue(until);
          if (!reply) {
            break;
          }
          accept(reply);
        }
      }
    }
    if (parameters.size !== count) {
      throw new Error(translate('参数读取不完整，收到 {0} / {1} 项。请重新读取。', parameters.size, count));
    }
    const result = Array.from(parameters.values()).sort((left, right) => left.name.localeCompare(right.name));
    if (new Set(result.map(parameter => parameter.name)).size !== count) {
      throw new Error(translate('参数索引和名称不一致，请重新读取。'));
    }
    return result;
  }

  async readMetadata(decode: (data: Uint8Array) => string,
    diagnostic: (message: string) => void): Promise<Uint8Array> {
    this.checkCancelled?.();
    if (this.target === 0 || this.armed) {
      throw new Error(translate('请连接已解除武装的 PX4 飞控后读取板载说明。'));
    }
    const ftp = MavlinkFtpClient.onParameterLink(this.transport, this.reader, this.target, diagnostic);
    return ftp.readParameterMetadata(this.target, decode);
  }

  async write(expected: Px4Parameter, value: number): Promise<Px4Parameter> {
    this.requireDisarmed();
    if (!/^[A-Za-z0-9_]{1,16}$/.test(expected.name) || expected.name === '_HASH_CHECK') {
      throw new Error(translate('参数名称无效。'));
    }
    const requested = parseParameterInput(Object.is(value, -0) ? '-0' : value.toString(), expected.type);
    const current = await this.readByName(expected.name);
    if (current.type !== expected.type || !Object.is(current.value, expected.value)) {
      throw new Error(translate('{0} 的类型或当前值已变化，请重新读取参数。', expected.name));
    }
    this.requireDisarmed();
    const payload = new Uint8Array(23);
    const view = new DataView(payload.buffer);
    if (current.type === Px4ParameterType.Int32) {
      view.setInt32(0, requested, true);
    } else {
      view.setFloat32(0, requested, true);
    }
    payload[4] = this.target;
    payload[5] = 1;
    copyParamName(current.name, payload, 6);
    payload[22] = current.type;
    await this.send(PARAM_SET, payload);
    await this.waitByName(current.name, Date.now() + REQUEST_TIMEOUT_MS);
    const saved = await this.readByName(current.name);
    if (saved.type !== current.type || saved.value !== requested) {
      throw new Error(translate('{0} 回读值为 {1}，与请求值不一致。', current.name, formatParameterValue(saved.value, saved.type)));
    }
    return saved;
  }

  private async sendRead(index: number, name: string): Promise<void> {
    const payload = new Uint8Array(20);
    new DataView(payload.buffer).setInt16(0, index, true);
    payload[2] = this.target;
    payload[3] = 1;
    copyParamName(name, payload, 4);
    await this.send(PARAM_REQUEST_READ, payload);
  }

  private async readByName(name: string): Promise<Px4Parameter> {
    for (let attempt = 0; attempt < 2; attempt++) {
      await this.sendRead(-1, name);
      const result = await this.waitByName(name, Date.now() + REQUEST_TIMEOUT_MS);
      if (result) {
        return result;
      }
    }
    throw new Error(translate('读取 {0} 超时。', name));
  }

  private async waitByName(name: string, deadline: number): Promise<Px4Parameter | undefined> {
    for (let reply = await this.nextValue(deadline); reply; reply = await this.nextValue(deadline)) {
      if (reply.parameter.name === name) {
        return reply.parameter;
      }
    }
    return undefined;
  }

  private async nextValue(deadline: number): Promise<ParameterReply | undefined> {
    for (let frame = await this.reader.nextFrame(deadline, this.checkCancelled); frame;
      frame = await this.reader.nextFrame(deadline, this.checkCancelled)) {
      if (frame.systemId !== this.target || frame.componentId !== 1) {
        continue;
      }
      if (isPx4Heartbeat(frame)) {
        this.armed = ((frame.payload[6] ?? 0) & 0x80) !== 0;
      }
      if (frame.messageId === PARAM_VALUE) {
        if (frame.signed) {
          throw new Error(translate('暂不支持带 MAVLink 签名的参数操作。'));
        }
        const value = parseReply(frame.payload);
        if (value) {
          return value;
        }
      }
    }
    return undefined;
  }

  private send(messageId: number, payload: Uint8Array): Promise<void> {
    this.checkCancelled?.();
    if (this.target === 0) {
      throw new Error(translate('请先连接 PX4 飞控。'));
    }
    const frame = encodeMavlink2(messageId, payload, this.sequence, 255, 190);
    this.sequence = (this.sequence + 1) & 0xff;
    return writeAll(this.transport, frame);
  }

  private requireDisarmed(): void {
    if (this.armed) {
      throw new Error(translate('飞控已解锁，停止写入参数。'));
    }
  }
}
