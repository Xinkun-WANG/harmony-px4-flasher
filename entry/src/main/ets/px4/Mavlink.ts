import { translate } from './I18n';
import { writeAll } from './Protocol';
import type { SerialTransport } from './Protocol';
import { MavlinkFrameReader, SYSTEM_TIME_ID, waitForPx4Heartbeat } from './MavlinkFtp';

const REBOOT_COMMAND = 246;

function accumulate(value: number, crc: number): number {
  let mix = (value ^ crc) & 0xff;
  mix = (mix ^ (mix << 4)) & 0xff;
  return ((crc >>> 8) ^ (mix << 8) ^ (mix << 3) ^ (mix >>> 4)) & 0xffff;
}

function frameCrc(frame: Uint8Array, until: number, extra: number): number {
  let crc = 0xffff;
  for (let index = 1; index < until; index++) {
    crc = accumulate(frame[index], crc);
  }
  return accumulate(extra, crc);
}

export interface Heartbeat {
  systemId: number;
  armed: boolean;
}

export class Px4HeartbeatParser {
  private pending: Uint8Array = new Uint8Array(0);

  push(chunk: Uint8Array): Heartbeat | undefined {
    const stream = new Uint8Array(this.pending.length + chunk.length);
    stream.set(this.pending);
    stream.set(chunk, this.pending.length);
    let start = 0;
    while (start < stream.length) {
      const magic = stream[start];
      if (magic !== 0xfe && magic !== 0xfd) {
        start++;
        continue;
      }
      const v2 = magic === 0xfd;
      const headerLength = v2 ? 10 : 6;
      if (stream.length - start < headerLength) {
        break;
      }
      const payloadLength = stream[start + 1];
      const signed = v2 && (stream[start + 2] & 1) !== 0;
      const checksumOffset = headerLength + payloadLength;
      const frameLength = checksumOffset + 2 + (signed ? 13 : 0);
      if (stream.length - start < frameLength) {
        break;
      }

      const frame = stream.subarray(start, start + frameLength);
      start += frameLength;
      const id = v2 ? frame[7] | (frame[8] << 8) | (frame[9] << 16) : frame[5];
      const systemId = frame[v2 ? 5 : 3];
      const componentId = frame[v2 ? 6 : 4];
      const checksum = frame[checksumOffset] | (frame[checksumOffset + 1] << 8);
      if (id === 0 && payloadLength === 9 && systemId > 0 && componentId === 1 &&
          frame[headerLength + 5] === 12 && frameCrc(frame, checksumOffset, 50) === checksum) {
        this.pending = stream.slice(start);
        if (signed) {
          throw new Error(translate('检测到签名 MAVLink。请通过飞控控制台进入引导程序。'));
        }
        return { systemId, armed: (frame[headerLength + 6] & 0x80) !== 0 };
      }
    }
    this.pending = stream.slice(start);
    return undefined;
  }
}

export function rebootCommand(systemId: number, bootloader: boolean = true): Uint8Array {
  // MAVLink 1 COMMAND_LONG. Parameter 1 selects normal or bootloader reboot.
  const packet = new Uint8Array(41);
  packet.set([0xfe, 33, 0, 255, 190, 76]);
  const view = new DataView(packet.buffer);
  view.setFloat32(6, bootloader ? 3 : 1, true);
  view.setUint16(34, REBOOT_COMMAND, true);
  packet[36] = systemId;
  packet[37] = 1;
  view.setUint16(39, frameCrc(packet, 39, 152), true);
  return packet;
}

async function readFlightUptime(reader: MavlinkFrameReader, systemId: number): Promise<number | undefined> {
  const deadline = Date.now() + 1200;
  for (let frame = await reader.nextFrame(deadline); frame; frame = await reader.nextFrame(deadline)) {
    if (frame.systemId !== systemId || frame.componentId !== 1) {
      continue;
    }
    const offset = frame.messageId === 30 ? 0 : frame.messageId === SYSTEM_TIME_ID ? 8 : -1;
    if (offset >= 0) {
      const bytes = frame.payload;
      const uptime = ((bytes[offset] ?? 0) | ((bytes[offset + 1] ?? 0) << 8) |
        ((bytes[offset + 2] ?? 0) << 16) | ((bytes[offset + 3] ?? 0) << 24)) >>> 0;
      if (uptime > 0) {
        return uptime;
      }
    }
  }
  return undefined;
}

export async function requestFirmwareReboot(transport: SerialTransport, systemId: number,
  checkBootTime: boolean): Promise<number | undefined> {
  const reader = new MavlinkFrameReader(transport);
  const uptime = checkBootTime ? await readFlightUptime(reader, systemId) : undefined;
  const heartbeat = await waitForPx4Heartbeat(reader, Date.now() + 6000);
  if (!heartbeat || heartbeat.systemId !== systemId) {
    throw new Error(translate('未收到参数来源飞控的 MAVLink 心跳。'));
  }
  if (heartbeat.signed || ((heartbeat.payload[6] ?? 0) & 0x80) !== 0) {
    throw new Error(heartbeat.signed ? translate('暂不支持通过签名 MAVLink 连接重启飞控。') : translate('飞控已解锁，请解除武装后重试。'));
  }
  await writeAll(transport, rebootCommand(systemId, false));
  // USB can disconnect before the ACK arrives. The caller verifies the restart.
  const deadline = Date.now() + 1000;
  while (Date.now() < deadline) {
    const reply = await reader.nextFrame(deadline).catch(() => undefined);
    if (!reply) {
      break;
    }
    if (reply.systemId === systemId && reply.componentId === 1 && reply.messageId === 77 &&
        reply.payload[0] === (REBOOT_COMMAND & 0xff) && (reply.payload[1] ?? 0) === (REBOOT_COMMAND >>> 8)) {
      const result = reply.payload[2] ?? 0;
      if (result !== 0 && result !== 5) {
        throw new Error(translate('飞控拒绝重启请求（MAV_RESULT {0}）。', result));
      }
      break;
    }
  }
  return uptime;
}

export async function confirmFirmwareHeartbeat(transport: SerialTransport, systemId: number,
  checkBootTime: boolean, timeout: number = 6000): Promise<number | undefined> {
  const reader = new MavlinkFrameReader(transport);
  const heartbeat = await waitForPx4Heartbeat(reader, Date.now() + timeout);
  if (!heartbeat || heartbeat.systemId !== systemId) {
    throw new Error(translate('未收到原飞控的 PX4 心跳。'));
  }
  return checkBootTime ? readFlightUptime(reader, systemId) : undefined;
}

export async function requestBootloader(transport: SerialTransport): Promise<void> {
  const parser = new Px4HeartbeatParser();
  const deadline = Date.now() + 6000;
  while (Date.now() < deadline) {
    const chunk = new Uint8Array(512);
    const count = await transport.read(chunk, 500);
    if (count < 0 || count > chunk.length) {
      throw new Error(translate('串口返回无效的读取长度 {0}。', count));
    }
    const heartbeat = parser.push(chunk.subarray(0, count));
    if (heartbeat) {
      if (heartbeat.armed) {
        throw new Error(translate('飞控已解锁，无法请求重启。请先解除武装。'));
      }
      await writeAll(transport, rebootCommand(heartbeat.systemId));
      return;
    }
  }
  throw new Error(translate('没有收到 PX4 MAVLink 心跳。请核对所选端口，或从飞控控制台执行 reboot -b。'));
}
