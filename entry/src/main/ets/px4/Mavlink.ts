import { writeAll } from './Protocol';
import type { SerialTransport } from './Protocol';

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
          throw new Error('检测到签名 MAVLink。请通过飞控控制台进入引导程序。');
        }
        return { systemId, armed: (frame[headerLength + 6] & 0x80) !== 0 };
      }
    }
    this.pending = stream.slice(start);
    return undefined;
  }
}

export function rebootCommand(systemId: number): Uint8Array {
  // MAVLink 1 COMMAND_LONG, MAV_CMD_PREFLIGHT_REBOOT_SHUTDOWN,
  // param1 = 3 requests a reboot that stays in the bootloader.
  const packet = new Uint8Array(41);
  packet.set([0xfe, 33, 0, 255, 190, 76]);
  const view = new DataView(packet.buffer);
  view.setFloat32(6, 3, true);
  view.setUint16(34, 246, true);
  packet[36] = systemId;
  packet[37] = 1;
  view.setUint16(39, frameCrc(packet, 39, 152), true);
  return packet;
}

export async function requestBootloader(transport: SerialTransport): Promise<void> {
  const parser = new Px4HeartbeatParser();
  const deadline = Date.now() + 6000;
  while (Date.now() < deadline) {
    const chunk = new Uint8Array(512);
    const count = await transport.read(chunk, 500);
    if (count < 0 || count > chunk.length) {
      throw new Error(`串口返回无效的读取长度 ${count}。`);
    }
    const heartbeat = parser.push(chunk.subarray(0, count));
    if (heartbeat) {
      if (heartbeat.armed) {
        throw new Error('飞控已解锁，无法请求重启。请先解除武装。');
      }
      await writeAll(transport, rebootCommand(heartbeat.systemId));
      return;
    }
  }
  throw new Error('没有收到 PX4 MAVLink 心跳。请核对所选端口，或从飞控控制台执行 reboot -b。');
}
