import { getUiLanguage, translate, translateFor, UiLanguage } from './I18n';
import { commandPayload, COMMAND_LONG, decodeText, encodeMavlink1, encodeMavlink2, isPx4Heartbeat, MavlinkFrameReader,
  offerPx4SystemTime, requestMessagePayload, SYSTEM_TIME_ID, waitForPx4Heartbeat } from './MavlinkFtp';
import type { Cancellation, MavlinkFrame } from './MavlinkFtp';
import { writeAll } from './Protocol';
import type { SerialTransport } from './Protocol';

const AUTOPILOT_VERSION = 148;
const REQUEST_AUTOPILOT_CAPABILITIES = 520;
const SYS_STATUS = 1;
const GPS_RAW_INT = 24;
const BATTERY_STATUS = 147;
const GCS_HEARTBEAT = Uint8Array.of(0, 0, 0, 0, 6, 8, 0, 4, 3);
const HEARTBEAT_TIMEOUT = 5000;
const DISPLAY_INTERVAL = 250;
const MAX_MESSAGES = 80;

export interface Px4StatusMessage {
  id: number;
  time: number;
  severity: number;
  text: string;
}

export interface Px4VehicleStatus {
  systemId: number;
  armed: boolean;
  mode: string;
  battery: string;
  gps: string;
  firmware: string;
  firmwareReported: boolean;
  clock?: Px4ClockSample;
  messages: Px4StatusMessage[];
}

export interface Px4ClockSample {
  unixMillis: number;
  receivedAt: number;
}

interface StatusTextChunks {
  bytes: Uint8Array;
  nextSequence: number;
  deadline: number;
}

export function statusMessageLevel(severity: number, language: UiLanguage = getUiLanguage()): string {
  const levels = ['紧急', '警报', '严重', '错误', '警告', '通知', '信息', '调试'];
  return translateFor(language, levels[severity] ?? '级别 {0}', severity);
}

export function formatVehicleClock(sample: Px4ClockSample, language: UiLanguage = getUiLanguage()): string {
  const minutes = -new Date(sample.unixMillis).getTimezoneOffset();
  const hours = Math.floor(Math.abs(minutes) / 60).toString().padStart(2, '0');
  const remainder = (Math.abs(minutes) % 60).toString().padStart(2, '0');
  const timezone = `UTC${minutes < 0 ? '-' : '+'}${hours}:${remainder}`;
  const local = new Date(sample.unixMillis + minutes * 60000).toISOString().slice(0, 19).replace('T', ' ');
  const offset = sample.unixMillis - sample.receivedAt;
  const comparison = Math.abs(offset) < 1000 ? translateFor(language, '与本机相差不到 1 秒') :
    translateFor(language, '比本机{0} {1} 秒', translateFor(language, offset > 0 ? '快' : '慢'),
      Math.round(Math.abs(offset) / 1000));
  return `${local} ${timezone} · ${comparison}`;
}

function flightMode(payload: Uint8Array): string {
  if (((payload[6] ?? 0) & 1) === 0) {
    return translate('未报告');
  }
  const main = payload[2] ?? 0;
  const sub = payload[3] ?? 0;
  const mainModes = ['', '手动', '定高', '定位', '自动', '特技', 'Offboard', '自稳', 'Rattitude', '',
    '终止', '定高巡航', '手动停驻'];
  const autoModes = ['', '就绪', '起飞', '悬停', '任务', '返航', '降落', '', '跟随', '精准降落',
    'VTOL 起飞', '外部模式 1', '外部模式 2', '外部模式 3', '外部模式 4', '外部模式 5',
    '外部模式 6', '外部模式 7', '外部模式 8', '航向引导', '下降'];
  if (main === 4) {
    return translate(autoModes[sub] || '自动 ({0})', sub);
  }
  if (main === 3 && sub > 0) {
    const positionModes = ['', '环绕', '低速定位'];
    return translate(positionModes[sub] || '定位 ({0})', sub);
  }
  return translate(mainModes[main] || '模式 {0}/{1}', main, sub);
}

function batteryStatus(payload: Uint8Array, cells: boolean): string {
  const data = new Uint8Array(cells ? 36 : 31);
  data.set(payload.subarray(0, data.length));
  const view = new DataView(data.buffer);
  let voltage = 0;
  if (cells) {
    for (let offset = 10; offset < 30; offset += 2) {
      const cell = view.getUint16(offset, true);
      if (cell !== 0xffff) {
        voltage += cell;
      }
    }
  } else {
    const millivolts = view.getUint16(14, true);
    voltage = millivolts === 0xffff ? 0 : millivolts;
  }
  const remaining = view.getInt8(cells ? 35 : 30);
  const values: string[] = [];
  if (voltage > 0) {
    values.push(`${(voltage / 1000).toFixed(2)} V`);
  }
  if (remaining >= 0 && remaining <= 100 && (values.length > 0 || payload.length >= data.length)) {
    values.push(`${remaining}%`);
  }
  return values.join(' · ');
}

function gpsStatus(payload: Uint8Array): string {
  const fix = payload[28] ?? 0;
  const satellites = payload[29] ?? 0;
  const fixes = [translate('无 GPS'), translate('未定位'), translate('2D 定位'), translate('3D 定位'), 'DGPS', translate('RTK 浮点'), translate('RTK 固定'), translate('静态'), 'PPP'];
  const status = fixes[fix] ?? translate('定位类型 {0}', fix);
  return satellites === 255 || fix === 0 ? status : translate('{0} · {1} 颗', status, satellites);
}

function firmwareVersion(payload: Uint8Array): string {
  const major = payload[19] ?? 0;
  const minor = payload[18] ?? 0;
  const patch = payload[17] ?? 0;
  const stage = payload[16] ?? 0;
  if (major === 0 && minor === 0 && patch === 0) {
    const commit = Array.from(payload.subarray(36, 44)).reverse();
    return commit.some(byte => byte !== 0) ?
      `PX4 Git ${commit.map(byte => byte.toString(16).padStart(2, '0')).join('').slice(0, 8)}` : '';
  }
  const qualifiers = new Map<number, string>([[0, ' dev'], [64, ' alpha'], [128, ' beta'], [192, ' RC']]);
  return `PX4 ${major}.${minor}.${patch}${qualifiers.get(stage) ?? ''}`;
}

class VehicleTelemetry {
  private heartbeat: MavlinkFrame;
  private battery: string = '';
  private gps: string = '';
  private firmware: string = '';
  private firmwareReported: boolean = false;
  private clock?: Px4ClockSample;
  private cellBattery: string = '';
  private cellBatteryAt: number = 0;
  private batteryAt: number = 0;
  private gpsAt: number = 0;
  private messageId: number = 0;
  private messages: Px4StatusMessage[] = [];
  private chunks: Map<number, StatusTextChunks> = new Map();

  constructor(heartbeat: MavlinkFrame) {
    this.heartbeat = heartbeat;
  }

  snapshot(now: number): Px4VehicleStatus {
    const payload = this.heartbeat.payload;
    return {
      systemId: this.heartbeat.systemId,
      armed: ((payload[6] ?? 0) & 0x80) !== 0,
      mode: flightMode(payload),
      battery: (now - this.batteryAt < HEARTBEAT_TIMEOUT ? this.battery : '') ||
        (now - this.cellBatteryAt < HEARTBEAT_TIMEOUT ? this.cellBattery : ''),
      gps: now - this.gpsAt < HEARTBEAT_TIMEOUT ? this.gps : '',
      firmware: this.firmware,
      firmwareReported: this.firmwareReported,
      clock: this.clock,
      messages: this.messages.slice(),
    };
  }

  missingTelemetry(now: number): number[] {
    const missing: number[] = [];
    if (now - this.batteryAt >= HEARTBEAT_TIMEOUT && now - this.cellBatteryAt >= HEARTBEAT_TIMEOUT) {
      missing.push(SYS_STATUS, BATTERY_STATUS);
    }
    if (now - this.gpsAt >= HEARTBEAT_TIMEOUT) {
      missing.push(GPS_RAW_INT);
    }
    return missing;
  }

  receive(frame: MavlinkFrame, now: number): void {
    if (frame.messageId === 253) {
      this.receiveStatusText(frame, now);
      return;
    }
    if (frame.componentId !== this.heartbeat.componentId) {
      return;
    }
    switch (frame.messageId) {
      case 0:
        if (isPx4Heartbeat(frame)) {
          this.heartbeat = frame;
        }
        break;
      case SYS_STATUS:
        this.batteryAt = now;
        this.battery = batteryStatus(frame.payload, false);
        break;
      case BATTERY_STATUS:
        if ((frame.payload[32] ?? 0) === 0) {
          this.cellBatteryAt = now;
          this.cellBattery = batteryStatus(frame.payload, true);
        }
        break;
      case GPS_RAW_INT:
        this.gpsAt = now;
        this.gps = gpsStatus(frame.payload);
        break;
      case AUTOPILOT_VERSION:
        this.firmwareReported = true;
        this.firmware = firmwareVersion(frame.payload) || this.firmware;
        break;
      case SYSTEM_TIME_ID: {
        let unixMicros = 0;
        for (let index = 7; index >= 0; index--) {
          unixMicros = unixMicros * 256 + (frame.payload[index] ?? 0);
        }
        if (Number.isSafeInteger(unixMicros) && unixMicros >= 978307200000000) {
          this.clock = { unixMillis: unixMicros / 1000, receivedAt: now };
        }
        break;
      }
    }
  }

  private receiveStatusText(frame: MavlinkFrame, now: number): void {
    const payload = frame.payload;
    const id = (payload[51] ?? 0) | ((payload[52] ?? 0) << 8);
    const sequence = payload[53] ?? 0;
    const key = (frame.componentId << 16) | id;
    const bytes = payload.subarray(1, 51);
    const end = bytes.indexOf(0);
    let text = end < 0 ? bytes : bytes.subarray(0, end);
    for (const [chunkKey, pending] of this.chunks) {
      if (pending.deadline <= now) {
        this.chunks.delete(chunkKey);
      }
    }
    if (id !== 0 && sequence > 0) {
      const pending = this.chunks.get(key);
      if (!pending || pending.nextSequence !== sequence || sequence > 19) {
        this.chunks.delete(key);
        return;
      }
      const joined = new Uint8Array(pending.bytes.length + text.length);
      joined.set(pending.bytes);
      joined.set(text, pending.bytes.length);
      text = joined;
    }
    if (id !== 0 && end < 0 && bytes.length === 50) {
      if (this.chunks.size < 16 || this.chunks.has(key)) {
        this.chunks.set(key, { bytes: text, nextSequence: sequence + 1, deadline: now + 5000 });
      }
      return;
    }
    this.chunks.delete(key);
    const line = decodeText(text).trim();
    if (line) {
      this.messages.unshift({ id: ++this.messageId, time: now, severity: payload[0], text: line });
      if (this.messages.length > MAX_MESSAGES) {
        this.messages.pop();
      }
    }
  }
}

export async function monitorPx4Vehicle(transport: SerialTransport, cancellation: Cancellation,
  report: (status: Px4VehicleStatus) => void, reportTime?: (result: string) => void): Promise<void> {
  const reader = new MavlinkFrameReader(transport);
  let sequence = 0;
  let encode = encodeMavlink1;
  const send = (id: number, payload: Uint8Array): Promise<void> => writeAll(transport, encode(id, payload, sequence++));
  const deadline = Date.now() + 6000;
  let heartbeat: MavlinkFrame | undefined;
  let heartbeatWriteError = '';
  while (!heartbeat && !cancellation.cancelled && Date.now() < deadline) {
    try {
      await send(0, GCS_HEARTBEAT);
    } catch (error) {
      heartbeatWriteError = (error as Error).message;
    }
    heartbeat = await waitForPx4Heartbeat(reader, Math.min(deadline, Date.now() + 1000),
      () => cancellation.cancelled);
    encode = encode === encodeMavlink1 ? encodeMavlink2 : encodeMavlink1;
  }
  if (cancellation.cancelled) {
    return;
  }
  if (!heartbeat) {
    throw new Error(heartbeatWriteError ?
      translate('未收到 PX4 心跳 · 地面站心跳发送失败 · {0}', heartbeatWriteError) : translate('端口已打开，未收到 PX4 MAVLink 心跳。'));
  }
  const vehicle = new VehicleTelemetry(heartbeat);
  report(vehicle.snapshot(Date.now()));
  encode = heartbeat.version === 1 ? encodeMavlink1 : encodeMavlink2;
  const systemId = heartbeat.systemId;
  const componentId = heartbeat.componentId;
  const request = (messageId: number): Promise<void> =>
    send(COMMAND_LONG, requestMessagePayload(messageId, systemId, componentId)).catch(() => {});
  if (!heartbeat.signed) {
    await request(AUTOPILOT_VERSION);
  }
  if (!cancellation.cancelled) {
    const time = await offerPx4SystemTime(heartbeat, payload => send(SYSTEM_TIME_ID, payload));
    reportTime?.(time);
  }
  let heartbeatDeadline = Date.now() + HEARTBEAT_TIMEOUT;
  let nextUpdate = Date.now() + DISPLAY_INTERVAL;
  let nextHeartbeat = Date.now() + 1000;
  let nextTelemetryRequest = Date.now() + 500;
  let nextVersionRequest = Date.now() + 1500;
  let versionAttempts = 1;
  while (!cancellation.cancelled) {
    const frame = await reader.nextFrame(Math.min(heartbeatDeadline, nextUpdate));
    if (cancellation.cancelled) {
      return;
    }
    const now = Date.now();
    if (frame?.systemId === systemId) {
      vehicle.receive(frame, now);
      if (isPx4Heartbeat(frame)) {
        heartbeatDeadline = now + HEARTBEAT_TIMEOUT;
      }
    }
    if (now >= heartbeatDeadline) {
      throw new Error(translate('PX4 心跳超时，连接已断开。'));
    }
    if (now >= nextUpdate) {
      const status = vehicle.snapshot(now);
      report(status);
      nextUpdate = now + DISPLAY_INTERVAL;
      if (heartbeat.signed || cancellation.cancelled) {
        continue;
      }
      if (now >= nextHeartbeat) {
        await send(0, GCS_HEARTBEAT).catch(() => {});
        nextHeartbeat = now + 1000;
      }
      if (now >= nextTelemetryRequest) {
        await request(SYSTEM_TIME_ID);
        for (const messageId of vehicle.missingTelemetry(now)) {
          if (!cancellation.cancelled) {
            await request(messageId);
          }
        }
        nextTelemetryRequest = now + 3000;
      }
      if (!status.firmware && now >= nextVersionRequest && versionAttempts < 3 && !cancellation.cancelled) {
        if (versionAttempts === 1) {
          await send(COMMAND_LONG, commandPayload(REQUEST_AUTOPILOT_CAPABILITIES, 1, systemId, componentId))
            .catch(() => {});
        } else {
          await request(AUTOPILOT_VERSION);
        }
        versionAttempts++;
        nextVersionRequest = now + 1500;
      }
    }
  }
}
