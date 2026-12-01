import { translate } from './I18n';
import { flashCrc, writeAll } from './Protocol';
import type { SerialTransport } from './Protocol';
import { metadataFtpPath, parameterMetadataFile } from './ParameterMetadata';

const HEARTBEAT_ID = 0;
export const SYSTEM_TIME_ID = 2;
export const COMMAND_LONG = 76;
const FILE_TRANSFER_ID = 110;
const COMPONENT_INFORMATION = 395;
const COMPONENT_METADATA = 397;
const REQUEST_MESSAGE = 512;
const PARAMETER_METADATA_PATH = '/etc/extras/parameters.json.xz';
const LOG_REQUEST_LIST = 117;
const LOG_ENTRY = 118;
const LOG_REQUEST_DATA = 119;
const LOG_DATA = 120;
const LOG_ERASE = 121;
const LOG_REQUEST_END = 122;
const HEARTBEAT_CRC = 50;
const FILE_TRANSFER_CRC = 84;
const FILE_TRANSFER_LENGTH = 254;
const FTP_HEADER_LENGTH = 12;
const FTP_DATA_LENGTH = 239;
const ACK = 128;
const NAK = 129;
const INVALID_SESSION = 4;
const NO_SESSIONS_AVAILABLE = 5;
const EOF = 6;
const UNKNOWN_COMMAND = 7;
const FILE_NOT_FOUND = 10;
const RESET_SESSIONS = 2;
const LIST_DIRECTORY = 3;
const OPEN_FILE_RO = 4;
const READ_FILE = 5;
const TERMINATE_SESSION = 1;
const BURST_READ_FILE = 15;
const BURST_IDLE_MS = 3000;
const MAX_FTP_REOPENS = 3;
const LOG_DATA_STALLED_REQUESTS = 2;
const LOG_DATA_BYTES = 90;
const LOG_DATA_MIN_FILE_BYTES = 256 * 1024;
const LOG_PROBE_BYTES = LOG_DATA_BYTES * 728;
const LOG_WINDOW_BYTES = LOG_DATA_BYTES * 2048;
const LOG_MIN_BYTES_PER_SECOND = 16 * 1024;
const LOG_REPAIR_GRACE_MS = 2000;
const LOG_REPAIR_MIN_COVERAGE = 0.95;
const MAX_LOG_INDEX_BYTES = 256 * 1024;
const LOG_ROOT = '/fs/microsd/log';
const ULOG_MAGIC: number[] = [0x55, 0x4c, 0x6f, 0x67, 0x01, 0x12, 0x35];

export interface MavlinkFrame {
  version: number;
  systemId: number;
  componentId: number;
  messageId: number;
  payload: Uint8Array;
  signed: boolean;
}

export interface Px4LogFile {
  path: string;
  name: string;
  relativePath: string;
  size: number;
}

export interface LogEraseResult {
  remainingFiles: number;
  logs: Px4LogFile[];
}

export interface LogSink {
  write(offset: number, data: Uint8Array): Promise<void>;
}

export interface Cancellation {
  cancelled: boolean;
}

export type DownloadProgress = (completed: number, total: number) => void;

interface FtpPacket {
  sequence: number;
  session: number;
  opcode: number;
  requestOpcode: number;
  burstComplete: boolean;
  offset: number;
  data: Uint8Array;
}

interface DirectoryEntry {
  type: string;
  name: string;
  size: number;
}

interface MissingRange {
  offset: number;
  length: number;
}

interface ReceivedLog {
  expectedOffset: number;
  bytesWritten: number;
  missing: MissingRange[];
}

interface LogDataEntry {
  id: number;
  time: number;
  size: number;
}

interface LogDataWindow {
  bytes: Uint8Array;
  filled: Uint8Array;
  endChunk: number;
  complete: boolean;
}

interface LogDataPhase {
  requests: number;
  bytes: number;
  elapsedMs: number;
  firstDataMs: number;
}

interface LogDataStats {
  initial: LogDataPhase;
  repair: LogDataPhase;
  timeouts: number;
  duplicates: number;
  writeMs: number;
}

interface DownloadState extends ReceivedLog {
  eof: boolean;
  burstRequests: number;
  burstTimeouts: number;
  burstTimeoutMs: number;
  readRequests: number;
  readBytes: number;
  readMs: number;
}

class FtpFailure extends Error {
  code: number;

  constructor(code: number, opcode: number, errno?: number) {
    super(translate('FTP 命令 {0} 失败：{1}{2}。', opcode, ftpError(code), errno === undefined ? '' : `（errno ${errno}）`));
    this.code = code;
  }
}

class LogTransferStopped extends Error {
}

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

function crcExtra(messageId: number): number | undefined {
  if (messageId === HEARTBEAT_ID) {
    return HEARTBEAT_CRC;
  }
  switch (messageId) {
    case 1: return 124; // SYS_STATUS
    case SYSTEM_TIME_ID: return 137;
    case 20: return 214; // PARAM_REQUEST_READ
    case 21: return 159; // PARAM_REQUEST_LIST
    case 22: return 220; // PARAM_VALUE
    case 23: return 168; // PARAM_SET
    case 24: return 24; // GPS_RAW_INT
    case 30: return 39; // ATTITUDE
    case COMMAND_LONG: return 152;
    case 77: return 143; // COMMAND_ACK
    case FILE_TRANSFER_ID: return FILE_TRANSFER_CRC;
    case LOG_REQUEST_LIST: return 128;
    case LOG_ENTRY: return 56;
    case LOG_REQUEST_DATA: return 116;
    case LOG_DATA: return 134;
    case LOG_ERASE: return 237;
    case LOG_REQUEST_END: return 203;
    case 147: return 154; // BATTERY_STATUS
    case 148: return 178; // AUTOPILOT_VERSION
    case 253: return 83; // STATUSTEXT
    case COMPONENT_INFORMATION: return 0;
    case COMPONENT_METADATA: return 182;
    default: return undefined;
  }
}

export function encodeMavlink2(messageId: number, payload: Uint8Array, sequence: number,
  systemId: number = 255, componentId: number = 190): Uint8Array {
  if (messageId < 0 || messageId > 0xffffff || payload.length > 255) {
    throw new Error(translate('MAVLink 消息参数无效。'));
  }
  let payloadLength = payload.length;
  while (payloadLength > 1 && payload[payloadLength - 1] === 0) {
    payloadLength--;
  }
  const checksumOffset = 10 + payloadLength;
  const frame = new Uint8Array(checksumOffset + 2);
  frame.set([0xfd, payloadLength, 0, 0, sequence & 0xff, systemId, componentId,
    messageId & 0xff, (messageId >>> 8) & 0xff, (messageId >>> 16) & 0xff]);
  frame.set(payload.subarray(0, payloadLength), 10);
  const crc = frameCrc(frame, checksumOffset, crcExtra(messageId) ?? 0);
  frame[checksumOffset] = crc & 0xff;
  frame[checksumOffset + 1] = crc >>> 8;
  return frame;
}

export function encodeMavlink1(messageId: number, payload: Uint8Array, sequence: number,
  systemId: number = 255, componentId: number = 190): Uint8Array {
  if (messageId < 0 || messageId > 255 || payload.length > 255) {
    throw new Error(translate('MAVLink 1 消息参数无效。'));
  }
  const checksumOffset = 6 + payload.length;
  const frame = new Uint8Array(checksumOffset + 2);
  frame.set([0xfe, payload.length, sequence & 0xff, systemId, componentId, messageId]);
  frame.set(payload, 6);
  new DataView(frame.buffer).setUint16(checksumOffset, frameCrc(frame, checksumOffset, crcExtra(messageId) ?? 0), true);
  return frame;
}

export function requestMessagePayload(messageId: number, systemId: number, componentId: number): Uint8Array {
  return commandPayload(REQUEST_MESSAGE, messageId, systemId, componentId);
}

export function commandPayload(command: number, param1: number, systemId: number, componentId: number): Uint8Array {
  const payload = new Uint8Array(33);
  const view = new DataView(payload.buffer);
  view.setFloat32(0, param1, true);
  view.setUint16(28, command, true);
  payload[30] = systemId;
  payload[31] = componentId;
  return payload;
}

export class MavlinkStreamParser {
  private pending: Uint8Array = new Uint8Array(0);
  private recovering: boolean = false;
  checksumErrors: number = 0;

  push(chunk: Uint8Array): MavlinkFrame[] {
    let stream = chunk;
    if (this.pending.length > 0) {
      stream = new Uint8Array(this.pending.length + chunk.length);
      stream.set(this.pending);
      stream.set(chunk, this.pending.length);
    }
    const frames: MavlinkFrame[] = [];
    let start = 0;
    let incomplete = -1;
    while (start < stream.length) {
      const magic = stream[start];
      if (magic !== 0xfe && magic !== 0xfd) {
        start++;
        continue;
      }
      const v2 = magic === 0xfd;
      const headerLength = v2 ? 10 : 6;
      if (stream.length - start < headerLength) {
        if (incomplete === -1) {
          incomplete = start;
        }
        break;
      }
      const messageId = v2 ? stream[start + 7] | (stream[start + 8] << 8) | (stream[start + 9] << 16) :
        stream[start + 5];
      const extra = crcExtra(messageId);
      if (this.recovering && extra === undefined) {
        start++;
        continue;
      }
      const payloadLength = stream[start + 1];
      const signed = v2 && (stream[start + 2] & 1) !== 0;
      const checksumOffset = start + headerLength + payloadLength;
      const frameLength = headerLength + payloadLength + 2 + (signed ? 13 : 0);
      if (stream.length - start < frameLength) {
        if (incomplete === -1) {
          incomplete = start;
        }
        if (!this.recovering) {
          break;
        }
        start++;
        continue;
      }
      if (extra === undefined) {
        start += frameLength;
        continue;
      }
      const frame = stream.subarray(start, start + frameLength);
      if (frameCrc(frame, headerLength + payloadLength, extra) !==
          (frame[headerLength + payloadLength] | (frame[headerLength + payloadLength + 1] << 8))) {
        if (!this.recovering) {
          this.checksumErrors++;
          this.recovering = true;
        }
        start++;
        continue;
      }
      // After a damaged frame, recover at the next verified frame even if its
      // header fell inside the original frame's advertised length.
      this.recovering = false;
      incomplete = -1;
      start += frameLength;
      frames.push({
        version: v2 ? 2 : 1,
        systemId: frame[v2 ? 5 : 3],
        componentId: frame[v2 ? 6 : 4],
        messageId,
        payload: frame.slice(headerLength, headerLength + payloadLength),
        signed,
      });
    }
    this.pending = stream.slice(incomplete === -1 ? start : incomplete);
    return frames;
  }
}

function encodeText(text: string): Uint8Array {
  const bytes: number[] = [];
  for (let index = 0; index < text.length; index++) {
    let code = text.charCodeAt(index);
    if (code >= 0xd800 && code <= 0xdbff && index + 1 < text.length) {
      const low = text.charCodeAt(index + 1);
      if (low >= 0xdc00 && low <= 0xdfff) {
        code = 0x10000 + ((code - 0xd800) << 10) + low - 0xdc00;
        index++;
      }
    }
    if (code < 0x80) {
      bytes.push(code);
    } else if (code < 0x800) {
      bytes.push(0xc0 | (code >>> 6), 0x80 | (code & 0x3f));
    } else if (code < 0x10000) {
      bytes.push(0xe0 | (code >>> 12), 0x80 | ((code >>> 6) & 0x3f), 0x80 | (code & 0x3f));
    } else {
      bytes.push(0xf0 | (code >>> 18), 0x80 | ((code >>> 12) & 0x3f),
        0x80 | ((code >>> 6) & 0x3f), 0x80 | (code & 0x3f));
    }
  }
  return Uint8Array.from(bytes);
}

export function decodeText(data: Uint8Array): string {
  let text = '';
  for (let index = 0; index < data.length;) {
    const first = data[index++];
    let code = first;
    let continuation = 0;
    if ((first & 0xe0) === 0xc0) {
      code = first & 0x1f;
      continuation = 1;
    } else if ((first & 0xf0) === 0xe0) {
      code = first & 0x0f;
      continuation = 2;
    } else if ((first & 0xf8) === 0xf0) {
      code = first & 0x07;
      continuation = 3;
    }
    if (index + continuation > data.length) {
      text += '�';
      break;
    }
    for (let count = 0; count < continuation; count++) {
      const next = data[index++];
      if ((next & 0xc0) !== 0x80) {
        code = 0xfffd;
        break;
      }
      code = (code << 6) | (next & 0x3f);
    }
    if (code <= 0xffff) {
      text += String.fromCharCode(code);
    } else {
      code -= 0x10000;
      text += String.fromCharCode(0xd800 | (code >>> 10), 0xdc00 | (code & 0x3ff));
    }
  }
  return text;
}

function ftpError(code: number): string {
  const errors: string[] = [translate('无错误'), translate('未知失败'), translate('文件系统错误'), translate('数据尺寸无效'), translate('会话无效'), translate('无可用会话'),
    translate('已到达文件末尾'), translate('未知命令'), translate('文件已存在'), translate('文件受保护'), translate('文件不存在')];
  return errors[code] ?? translate('错误 {0}', code);
}

function joinPath(parent: string, name: string): string {
  return parent.endsWith('/') ? `${parent}${name}` : `${parent}/${name}`;
}

function isDownloadableLog(name: string, size: number): boolean {
  return name.toLowerCase().endsWith('.ulg') && size > 0;
}

export function logStartTime(relativePath: string): string | undefined {
  const date = /^(\d{4}-\d{2}-\d{2})\/(\d{2})_(\d{2})_(\d{2})(?:_replayed)?\.ulg$/i.exec(relativePath);
  if (!date) {
    return undefined;
  }
  const time = `${date[2]}:${date[3]}:${date[4]}`;
  const iso = `${date[1]}T${time}`;
  const timestamp = Date.parse(`${iso}Z`);
  if (!Number.isFinite(timestamp) || new Date(timestamp).toISOString().slice(0, 19) !== iso) {
    return undefined;
  }
  return `${date[1]} ${time}`;
}

function sortLogFiles(files: Px4LogFile[]): Px4LogFile[] {
  const sessionPath = /^sess(\d{1,5})\/log(\d{1,5})(?:_replayed)?\.ulg$/i;
  const dated: { file: Px4LogFile; startTime: string }[] = [];
  const numbered: { file: Px4LogFile; session: number; sequence: number }[] = [];
  const datedPositions: number[] = [];
  const numberedPositions: number[] = [];

  // Use the SD card's listing order as the only hint between unlike names.
  for (let index = 0; index < files.length; index++) {
    const file = files[index];
    const startTime = logStartTime(file.relativePath);
    if (startTime !== undefined) {
      dated.push({ file, startTime });
      datedPositions.push(index);
      continue;
    }
    const number = sessionPath.exec(file.relativePath);
    if (number) {
      numbered.push({ file, session: Number(number[1]), sequence: Number(number[2]) });
      numberedPositions.push(index);
    }
  }

  dated.sort((left, right) => left.startTime.localeCompare(right.startTime));
  numbered.sort((left, right) => left.session - right.session || left.sequence - right.sequence);
  datedPositions.forEach((position, index) => { files[position] = dated[index].file; });
  numberedPositions.forEach((position, index) => { files[position] = numbered[index].file; });
  return files;
}

export class MavlinkFrameReader {
  private transport: SerialTransport;
  private parser: MavlinkStreamParser = new MavlinkStreamParser();
  private frames: MavlinkFrame[] = [];
  private frameIndex: number = 0;
  private readBuffer: Uint8Array;

  constructor(transport: SerialTransport, readBytes: number = 1024) {
    this.transport = transport;
    this.readBuffer = new Uint8Array(readBytes);
  }

  get checksumErrors(): number {
    return this.parser.checksumErrors;
  }

  async nextFrame(deadline: number, checkCancelled?: () => void): Promise<MavlinkFrame | undefined> {
    while (Date.now() < deadline) {
      checkCancelled?.();
      if (this.frameIndex < this.frames.length) {
        return this.frames[this.frameIndex++];
      }
      const remaining = deadline - Date.now();
      const chunk = this.readBuffer;
      const count = await this.transport.read(chunk, Math.max(1, Math.min(250, remaining)));
      if (count < 0 || count > chunk.length) {
        throw new Error(translate('串口返回无效的读取长度 {0}。', count));
      }
      if (count > 0) {
        this.frames = this.parser.push(chunk.subarray(0, count));
        this.frameIndex = 0;
      }
    }
    return undefined;
  }
}

export function isPx4Heartbeat(frame: MavlinkFrame): boolean {
  return frame.messageId === HEARTBEAT_ID && frame.systemId !== 0 && frame.componentId === 1 &&
    frame.payload.length >= 6 && frame.payload[5] === 12;
}

export async function waitForPx4Heartbeat(reader: MavlinkFrameReader, deadline: number,
  cancelled?: () => boolean): Promise<MavlinkFrame | undefined> {
  while (Date.now() < deadline && !cancelled?.()) {
    const frame = await reader.nextFrame(Math.min(deadline, Date.now() + 250));
    if (frame && isPx4Heartbeat(frame)) {
      return frame;
    }
  }
  return undefined;
}

export async function offerPx4SystemTime(heartbeat: MavlinkFrame,
  send: (payload: Uint8Array) => Promise<void>): Promise<string> {
  if (heartbeat.signed) {
    return translate('已跳过授时，暂不支持带 MAVLink 签名的连接。');
  }
  if (((heartbeat.payload[6] ?? 0) & 0x80) !== 0) {
    return translate('飞控已解锁，已跳过授时。');
  }
  const unixMicros = Date.now() * 1000;
  if (!Number.isSafeInteger(unixMicros) || unixMicros < 978307200000000) {
    return translate('鸿蒙设备的系统时间无效，已跳过授时。');
  }
  const payload = new Uint8Array(12);
  const view = new DataView(payload.buffer);
  view.setUint32(0, unixMicros % 0x100000000, true);
  view.setUint32(4, Math.floor(unixMicros / 0x100000000), true);
  // PX4 only uses time_unix_usec to set its clock. Leave time_boot_ms at zero.
  try {
    await send(payload);
    return translate('已通过 MAVLink 发送鸿蒙设备时间。');
  } catch (error) {
    return translate('授时发送失败 · {0}', (error as Error).message);
  }
}

export async function synchronizePx4Time(transport: SerialTransport): Promise<string> {
  const frame = await waitForPx4Heartbeat(new MavlinkFrameReader(transport), Date.now() + 6000);
  if (frame) {
    return offerPx4SystemTime(frame, payload => writeAll(transport, encodeMavlink2(SYSTEM_TIME_ID, payload, 0)));
  }
  throw new Error(translate('未收到 PX4 MAVLink 心跳。请确认飞控处于 PX4 运行态。'));
}

export class MavlinkFtpClient {
  private transport: SerialTransport;
  private frameReader: MavlinkFrameReader;
  private sequence: number = 0;
  private expectedIncomingSeqNumber: number = 0;
  private targetSystemId: number = 0;
  private targetComponentId: number = 1;
  private prepared: boolean = false;
  private logDataEntries: Map<string, LogDataEntry> = new Map();
  private logDataDisabled: boolean = false;
  private diagnostic?: (message: string) => void;
  private allowDownloadFallback: boolean;

  constructor(transport: SerialTransport, diagnostic?: (message: string) => void,
    reader: number | MavlinkFrameReader = 1024,
    allowDownloadFallback: boolean = true) {
    this.transport = transport;
    this.diagnostic = diagnostic;
    this.frameReader = typeof reader === 'number' ? new MavlinkFrameReader(transport, reader) : reader;
    this.allowDownloadFallback = allowDownloadFallback;
  }

  static onParameterLink(transport: SerialTransport, reader: MavlinkFrameReader, systemId: number,
    diagnostic: (message: string) => void): MavlinkFtpClient {
    const client = new MavlinkFtpClient(transport, diagnostic, reader);
    client.targetSystemId = systemId;
    return client;
  }

  async initialize(timeoutMs: number = 6000): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const frame = await this.nextFrame(deadline);
      if (!frame) {
        break;
      }
      if (!isPx4Heartbeat(frame)) {
        continue;
      }
      if (((frame.payload[6] ?? 0) & 0x80) !== 0) {
        throw new Error(translate('飞控已解锁，无法操作日志。请先解除武装。'));
      }
      const firstConnection = this.targetSystemId === 0;
      this.targetSystemId = frame.systemId;
      this.targetComponentId = frame.componentId;
      if (firstConnection) {
        const result = await offerPx4SystemTime(frame,
          payload => writeAll(this.transport, this.messageFrame(SYSTEM_TIME_ID, payload)));
        this.diagnostic?.(result);
      }
      return;
    }
    throw new Error(translate('没有收到 PX4 MAVLink 心跳。日志下载需要飞控运行 PX4，而不是停留在引导程序。'));
  }

  async listLogFiles(): Promise<Px4LogFile[]> {
    return this.readLogFiles(false);
  }

  async eraseAllLogs(cancellation?: Cancellation): Promise<LogEraseResult> {
    this.checkCancelled(cancellation);
    await this.initialize();
    await this.prepareDownload(cancellation);
    this.checkCancelled(cancellation);
    await this.sendLogRequest(LOG_ERASE, new Uint8Array(2));
    // LOG_ERASE has no ACK. Read the directory to verify the result.
    const remaining = await this.readLogFiles(true, cancellation);
    return {
      remainingFiles: remaining.length,
      logs: remaining.filter(file => isDownloadableLog(file.name, file.size)),
    };
  }

  private async readLogFiles(includeAllFiles: boolean, cancellation?: Cancellation): Promise<Px4LogFile[]> {
    await this.prepareDownload(cancellation);
    try {
      return sortLogFiles(await this.walkLogDirectory(LOG_ROOT, '', 0, includeAllFiles, cancellation));
    } catch (error) {
      if (!(error instanceof FtpFailure) || error.code !== FILE_NOT_FOUND) {
        throw error;
      }
    }
    return sortLogFiles(await this.walkLogDirectory('@MAV_LOG', '', 0, includeAllFiles, cancellation));
  }

  async download(file: Px4LogFile, sink: LogSink, progress: DownloadProgress,
    cancellation?: Cancellation): Promise<void> {
    const entry = this.logDataEntries.get(file.relativePath);
    const received: ReceivedLog = { expectedOffset: 0, bytesWritten: 0, missing: [] };
    if (!this.logDataDisabled && entry?.size === file.size && file.size >= LOG_DATA_MIN_FILE_BYTES) {
      await this.downloadLogData(file, entry.id, sink, progress, received, cancellation);
      if (received.bytesWritten === file.size) {
        return;
      }
    }
    await this.downloadFtp(file, sink, progress, received, cancellation);
  }

  private async downloadFtp(file: Px4LogFile, sink: LogSink, progress: DownloadProgress, received: ReceivedLog,
    cancellation?: Cancellation): Promise<void> {
    await this.prepareDownload(cancellation);
    this.checkCancelled(cancellation);
    const offset = received.expectedOffset;
    const state: DownloadState = {
      expectedOffset: offset,
      bytesWritten: received.bytesWritten,
      eof: offset === file.size,
      missing: received.missing,
      burstRequests: 0,
      burstTimeouts: 0,
      burstTimeoutMs: 0,
      readRequests: 0,
      readBytes: 0,
      readMs: 0,
    };
    const checksumErrors = this.frameReader.checksumErrors;
    let burstSupported = true;
    let failures = 0;
    let reopens = 0;
    try {
      await this.openLogFile(file, cancellation);
      progress(state.bytesWritten, file.size);
      while ((burstSupported && !state.eof) || state.bytesWritten < file.size) {
        this.checkCancelled(cancellation);
        const before = state.bytesWritten;
        const beforeExpected = state.expectedOffset;
        try {
          if (burstSupported && !state.eof) {
            burstSupported = await this.receiveBurst(file, state, sink, progress, cancellation);
          } else {
            await this.readMissing(file, state, sink, progress, cancellation);
          }
        } catch (error) {
          if (!(error instanceof FtpFailure) || error.code !== INVALID_SESSION || reopens >= MAX_FTP_REOPENS) {
            throw error;
          }
          this.checkCancelled(cancellation);
          reopens++;
          this.prepared = false;
          this.diagnostic?.(translate('FTP 会话失效 · 已保存 {0} 字节 · 重新打开续传（{1}/{2}）', state.bytesWritten, reopens, MAX_FTP_REOPENS));
          await this.prepareDownload(cancellation);
          await this.openLogFile(file, cancellation);
          failures = 0;
          continue;
        }
        if (state.bytesWritten === before && state.expectedOffset === beforeExpected) {
          failures++;
          if (failures >= 5) {
            throw new Error(translate('日志下载在 {0} / {1} 字节处连续超时。', state.bytesWritten, file.size));
          }
        } else {
          failures = 0;
        }
      }
      if (state.bytesWritten !== file.size || state.missing.length !== 0) {
        throw new Error(translate('日志下载结束后仍存在未补齐的数据块。'));
      }
      progress(file.size, file.size);
    } finally {
      await this.terminateFtp();
      this.diagnostic?.(translate('已写入 {0} / {1} 字节 · 起始偏移 {2} · 突发请求 {3} 次 · 空等超时 {4} 次', state.bytesWritten, file.size, offset, state.burstRequests, state.burstTimeouts) +
        translate('（{0} ms） · ReadFile {1} 次 / {2} 字节 / {3} ms', state.burstTimeoutMs, state.readRequests, state.readBytes, state.readMs) +
        translate(' · 重开会话 {0} 次 · MAVLink 校验失败 {1} 次', reopens, this.frameReader.checksumErrors - checksumErrors));
    }
  }

  private async openLogFile(file: Px4LogFile, cancellation?: Cancellation): Promise<void> {
    const opened = await this.request(OPEN_FILE_RO, 0, 0, encodeText(file.path), 1500, 3, 0, cancellation);
    this.requireAck(opened, false);
    const actualSize = this.openedFileSize(opened);
    if (actualSize !== file.size || actualSize < 16) {
      throw new Error(translate('日志尺寸已变化或文件无效：目录记录 {0} 字节，打开后为 {1} 字节。', file.size, actualSize));
    }
  }

  async prepareLogData(files: Px4LogFile[], cancellation?: Cancellation): Promise<void> {
    if (!files.some(file => file.size >= LOG_DATA_MIN_FILE_BYTES)) {
      return;
    }
    await this.prepareDownload(cancellation);
    this.checkCancelled(cancellation);
    const entries = new Map<number, LogDataEntry>();
    try {
      const request = new Uint8Array(6);
      request[2] = 255;
      request[3] = 255;
      await this.sendLogRequest(LOG_REQUEST_LIST, request);
      const deadline = Date.now() + BURST_IDLE_MS;
      let total = 0;
      while (total === 0 || entries.size < total) {
        const frame = await this.waitVehicleFrame(LOG_ENTRY, deadline, cancellation);
        if (!frame) {
          break;
        }
        const payload = new Uint8Array(14);
        payload.set(frame.payload.subarray(0, payload.length));
        const view = new DataView(payload.buffer);
        const count = view.getUint16(10, true);
        const id = view.getUint16(8, true);
        if (count === 0 || count > 10000 || (total > 0 && total !== count) || id >= count) {
          this.logDataUnavailable(translate('飞控返回的 LOG_ENTRY 无效'));
          return;
        }
        total = count;
        entries.set(id, { id, time: view.getUint32(0, true), size: view.getUint32(4, true) });
      }
      if (entries.size === 0) {
        this.logDataUnavailable(translate('飞控未返回 LOG_ENTRY'));
        return;
      }

      // PX4 creates this index in LOG_REQUEST_LIST order. A MAVLink log ID alone
      // has no path, so use the index and match the corresponding LOG_ENTRY.
      const index = decodeText(await this.readFtpSample('/fs/microsd/logdata.txt', cancellation));
      const lines = index.trimEnd().split('\n');
      if (lines.length !== total) {
        this.logDataUnavailable(translate('飞控日志索引与 LOG_ENTRY 数量不同'));
        return;
      }
      const pattern = /^(\d+) (\d+) \/fs\/microsd\/log\/(.+\.ulg)$/i;
      const matched = new Map<string, LogDataEntry>();
      for (let id = 0; id < lines.length; id++) {
        const record = pattern.exec(lines[id]);
        const entry = entries.get(id);
        if (record && entry?.time === Number(record[1]) && entry.size === Number(record[2])) {
          matched.set(record[3], entry);
        }
      }
      if (!this.allowDownloadFallback) {
        const unmatched = files.find(file => file.size >= LOG_DATA_MIN_FILE_BYTES &&
          matched.get(file.relativePath)?.size !== file.size);
        if (unmatched) {
          this.logDataUnavailable(translate('日志索引无法匹配 {0}', unmatched.relativePath));
        }
      }
      this.logDataEntries = matched;
      this.diagnostic?.(translate('LOG_DATA · 已核对 {0} 个日志路径', matched.size));
    } catch (error) {
      if (error instanceof LogTransferStopped || !this.allowDownloadFallback) {
        throw error;
      }
      this.logDataUnavailable(translate('无法核对飞控日志索引 · {0}', (error as Error).message));
    } finally {
      await this.endLogData();
    }
  }

  private logDataUnavailable(message: string): void {
    if (!this.allowDownloadFallback) {
      throw new Error(`LOG_DATA · ${message}`);
    }
    this.diagnostic?.(translate('LOG_DATA · {0}，使用 FTP。', message));
  }

  private async readFtpSample(path: string, cancellation?: Cancellation, fileSize?: number): Promise<Uint8Array> {
    try {
      const size = await this.openReadOnly(path, cancellation);
      if (size <= 0 || (fileSize === undefined ? size > MAX_LOG_INDEX_BYTES : size !== fileSize)) {
        throw new Error(translate('FTP 文件尺寸与预期不符。'));
      }
      return await this.readOpenedFtpFile(fileSize === undefined ? size : Math.min(size, FTP_DATA_LENGTH),
        5000, cancellation);
    } finally {
      await this.terminateFtp();
    }
  }

  async readParameterMetadata(systemId: number, decode: (data: Uint8Array) => string): Promise<Uint8Array> {
    if (this.targetSystemId === 0) {
      await this.initialize();
    }
    if (this.targetSystemId !== systemId) {
      throw new Error(translate('飞控系统 ID 已变化。'));
    }
    // PX4 can replay the previous FTP response when a new client reuses its sequence number.
    this.expectedIncomingSeqNumber = Math.floor(Math.random() * 0x8000);
    let metadata: ReturnType<typeof parameterMetadataFile>;
    try {
      const generalPath = await this.requestMetadataPath(COMPONENT_METADATA, 8) ??
        await this.requestMetadataPath(COMPONENT_INFORMATION, 12);
      if (generalPath) {
        const general = await this.readMetadataFile(generalPath, 5000);
        metadata = parameterMetadataFile(decode(general));
        if (!metadata) {
          this.diagnostic?.(translate('组件索引未给出板载参数文件。'));
        }
      } else {
        this.diagnostic?.(translate('飞控未返回可用的组件索引路径。'));
      }
    } catch (error) {
      if (error instanceof LogTransferStopped) {
        throw error;
      }
      this.diagnostic?.(translate('组件索引读取或解析失败 · {0}', (error as Error).message));
    }
    if (!metadata) {
      this.diagnostic?.(translate('检查 PX4 标准板载路径 · {0}', PARAMETER_METADATA_PATH));
    }
    const data = await this.readMetadataFile(metadata?.path ?? PARAMETER_METADATA_PATH, 30000);
    if (metadata?.crc !== undefined) {
      const actual = flashCrc(data, data.length);
      if (actual !== metadata.crc) {
        throw new Error(translate('PX4 参数说明文件的 CRC 校验失败（收到 {0}，预期 {1}）。', actual.toString(16), metadata.crc.toString(16)));
      }
      this.diagnostic?.(translate('板载参数说明 CRC 校验通过。'));
    }
    return data;
  }

  private async requestMetadataPath(messageId: number, uriOffset: number): Promise<string | undefined> {
    const payload = requestMessagePayload(messageId, this.targetSystemId, this.targetComponentId);
    await writeAll(this.transport, this.messageFrame(COMMAND_LONG, payload));
    const reply = await this.waitVehicleFrame(messageId, Date.now() + 900);
    if (!reply) {
      return undefined;
    }
    const uri = reply.payload.subarray(uriOffset, uriOffset + 100);
    const end = uri.indexOf(0);
    const path = metadataFtpPath(decodeText(end < 0 ? uri : uri.subarray(0, end)));
    if (path) {
      this.diagnostic?.(translate('组件消息 {0} · {1}', messageId, path));
    }
    return path;
  }

  private async readMetadataFile(path: string, timeout: number): Promise<Uint8Array> {
    this.diagnostic?.(translate('正在读取板载文件 · {0}', path));
    try {
      let size: number;
      try {
        size = await this.openReadOnly(path, undefined, 1);
      } catch (error) {
        if (!(error instanceof FtpFailure) || error.code !== NO_SESSIONS_AVAILABLE) {
          throw error;
        }
        this.diagnostic?.(translate('FTP 无可用会话，清理后重试。'));
        const reset = await this.request(RESET_SESSIONS, 0, 0, new Uint8Array(0), 900, 1);
        this.requireAck(reset, false);
        size = await this.openReadOnly(path, undefined, 1);
      }
      try {
        if (size <= 0 || size > 1024 * 1024) {
          throw new Error(translate('板载说明文件大小无效（{0} 字节）。', size));
        }
        const data = await this.readOpenedFtpFile(size, timeout, undefined, 2);
        this.diagnostic?.(translate('板载文件已收到 · {0} · {1} 字节', path, size));
        return data;
      } finally {
        await this.terminateFtp();
      }
    } catch (error) {
      if (error instanceof LogTransferStopped) {
        throw error;
      }
      throw new Error(`${path} · ${(error as Error).message}`);
    }
  }

  private async openReadOnly(path: string, cancellation?: Cancellation, retries: number = 0): Promise<number> {
    const opened = await this.request(OPEN_FILE_RO, 0, 0, encodeText(path), 1500, retries, 0, cancellation);
    this.requireAck(opened, false);
    return this.openedFileSize(opened);
  }

  private async readOpenedFtpFile(size: number, timeoutMs: number, cancellation?: Cancellation,
    retries: number = 0): Promise<Uint8Array> {
    const data = new Uint8Array(size);
    const deadline = Date.now() + timeoutMs;
    let offset = 0;
    while (offset < data.length) {
      const length = Math.min(FTP_DATA_LENGTH, data.length - offset);
      const remaining = deadline - Date.now();
      if (remaining < retries + 1) {
        throw new Error(translate('FTP 文件读取超时（{0}/{1} 字节）。', offset, size));
      }
      const reply = await this.request(READ_FILE, 0, offset, new Uint8Array(0),
        Math.min(1500, Math.floor(remaining / (retries + 1))), retries, length, cancellation);
      this.requireAck(reply, false);
      if (reply.offset !== offset || reply.data.length === 0 || reply.data.length > length) {
        throw new Error(translate('FTP 文件分块无效。'));
      }
      data.set(reply.data, offset);
      offset += reply.data.length;
    }
    return data;
  }

  private async downloadLogData(file: Px4LogFile, id: number, sink: LogSink, progress: DownloadProgress,
    received: ReceivedLog, cancellation?: Cancellation): Promise<void> {
    let sample: Uint8Array;
    try {
      sample = await this.readFtpSample(file.path, cancellation, file.size);
      this.validateUlogHeader(sample);
    } catch (error) {
      if (error instanceof LogTransferStopped) {
        throw error;
      }
      this.logDataUnavailable(translate('无法核对文件样本 · {0}', (error as Error).message));
      return;
    }

    const stats: LogDataStats = {
      initial: { requests: 0, bytes: 0, elapsedMs: 0, firstDataMs: 0 },
      repair: { requests: 0, bytes: 0, elapsedMs: 0, firstDataMs: 0 },
      timeouts: 0,
      duplicates: 0,
      writeMs: 0,
    };
    const checksumErrors = this.frameReader.checksumErrors;
    const started = Date.now();
    progress(0, file.size);
    try {
      while (received.expectedOffset < file.size) {
        const offset = received.expectedOffset;
        const length = Math.min(offset === 0 ? LOG_PROBE_BYTES : LOG_WINDOW_BYTES, file.size - offset);
        const window = await this.readLogDataWindow(id, offset, length, stats, cancellation);
        if (offset === 0 && !this.matchesLogDataSample(window, sample)) {
          this.logDataUnavailable(translate('试传未取得匹配的文件样本'));
          this.logDataDisabled = true;
          break;
        }
        const before = received.bytesWritten;
        if (window.endChunk > 0) {
          const writeStarted = Date.now();
          try {
            await this.saveLogDataWindow(window, received, sink);
          } finally {
            stats.writeMs += Date.now() - writeStarted;
          }
          progress(received.bytesWritten, file.size);
        }
        if (!window.complete) {
          this.logDataUnavailable(translate('区间未补齐 · 已保留 {0} / {1} 字节', received.bytesWritten - before, length));
          this.logDataDisabled = true;
          break;
        }
      }
    } finally {
      await this.endLogData();
      const seconds = Math.max((Date.now() - started) / 1000, 0.001);
      const first = stats.initial;
      const repair = stats.repair;
      const firstSpeed = first.elapsedMs > 0 ? translate(' · 首轮有效 {0} KiB/s', (1000 * first.bytes / 1024 / first.elapsedMs).toFixed(1)) : '';
      this.diagnostic?.(translate('LOG_DATA 诊断 · 首轮 {0} 次 / {1} 新字节 / {2} ms', first.requests, first.bytes, first.elapsedMs) +
        translate('（等首个新包 {0} ms） · 补读 {1} 次 / {2} 新字节', first.firstDataMs, repair.requests, repair.bytes) +
        translate(' / {0} ms（等首个新包 {1} ms） · 等包到期 {2} 次', repair.elapsedMs, repair.firstDataMs, stats.timeouts) +
        translate(' · 区间内重复帧 {0} · CRC 失败 {1}', stats.duplicates, this.frameReader.checksumErrors - checksumErrors) +
        translate(' · 本地写入 {0} ms{1}', stats.writeMs, firstSpeed));
      const requests = first.requests + repair.requests;
      this.diagnostic?.(translate('LOG_DATA · {0} 字节 / {1} · {2} 次区间请求', received.bytesWritten, file.size, requests) +
        translate(' · {0} 秒 · {1} KiB/s', seconds.toFixed(1), (received.bytesWritten / 1024 / seconds).toFixed(1)));
    }
  }

  private matchesLogDataSample(window: LogDataWindow, sample: Uint8Array): boolean {
    const chunks = Math.ceil(sample.length / LOG_DATA_BYTES);
    return window.endChunk >= chunks &&
      window.filled.subarray(0, chunks).every((value: number): boolean => value === 1) &&
      sample.every((byte: number, index: number): boolean => byte === window.bytes[index]);
  }

  private async saveLogDataWindow(window: LogDataWindow, received: ReceivedLog, sink: LogSink): Promise<void> {
    const base = received.expectedOffset;
    let first = 0;
    while (first < window.endChunk) {
      const filled = window.filled[first] === 1;
      let end = first + 1;
      while (end < window.endChunk && window.filled[end] === window.filled[first]) {
        end++;
      }
      const startByte = first * LOG_DATA_BYTES;
      const endByte = Math.min(end * LOG_DATA_BYTES, window.bytes.length);
      if (filled) {
        await sink.write(base + startByte, window.bytes.subarray(startByte, endByte));
        received.bytesWritten += endByte - startByte;
      } else {
        received.missing.push({ offset: base + startByte, length: endByte - startByte });
      }
      first = end;
    }
    received.expectedOffset = base + Math.min(window.endChunk * LOG_DATA_BYTES, window.bytes.length);
  }

  private async readLogDataWindow(id: number, offset: number, length: number, stats: LogDataStats,
    cancellation?: Cancellation): Promise<LogDataWindow> {
    const bytes = new Uint8Array(length);
    const filled = new Uint8Array(Math.ceil(length / LOG_DATA_BYTES));
    const probeMs = Math.max(BURST_IDLE_MS, Math.ceil(1000 * length / LOG_MIN_BYTES_PER_SECOND));
    let stopAt = Date.now() + (offset === 0 ? probeMs : 2 * probeMs);
    let firstMissing = 0;
    let endChunk = 0;
    let receivedBytes = 0;
    let stalledRequests = 0;
    let phase = stats.initial;
    while (firstMissing < filled.length && Date.now() < stopAt && stalledRequests < LOG_DATA_STALLED_REQUESTS) {
      this.checkCancelled(cancellation);
      let end = firstMissing + 1;
      while (end < filled.length && filled[end] === 0) {
        end++;
      }
      const startByte = firstMissing * LOG_DATA_BYTES;
      const payload = new Uint8Array(12);
      const view = new DataView(payload.buffer);
      view.setUint32(0, offset + startByte, true);
      view.setUint32(4, Math.min(end * LOG_DATA_BYTES, length) - startByte, true);
      view.setUint16(8, id, true);
      const requestStarted = Date.now();
      const before = receivedBytes;
      let firstDataAt: number | undefined;
      phase.requests++;
      try {
        await this.sendLogRequest(LOG_REQUEST_DATA, payload);
        let deadline = Math.min(stopAt, Date.now() + BURST_IDLE_MS);
        while (firstMissing < end) {
          const frame = await this.waitVehicleFrame(LOG_DATA, deadline, cancellation);
          if (!frame) {
            stats.timeouts++;
            break;
          }
          const data = frame.payload;
          if (data.length < 7) {
            continue;
          }
          const header = new DataView(data.buffer, data.byteOffset, data.byteLength);
          const relative = header.getUint32(0, true) - offset;
          const count = data[6];
          if (header.getUint16(4, true) !== id || relative < 0 || relative >= length ||
              relative % LOG_DATA_BYTES !== 0 || count !== Math.min(LOG_DATA_BYTES, length - relative)) {
            continue;
          }
          const chunk = relative / LOG_DATA_BYTES;
          if (filled[chunk] === 0) {
            const receivedAt = Date.now();
            firstDataAt = firstDataAt ?? receivedAt;
            bytes.set(data.subarray(7, 7 + count), relative);
            filled[chunk] = 1;
            endChunk = Math.max(endChunk, chunk + 1);
            receivedBytes += count;
            phase.bytes += count;
            deadline = Math.min(stopAt, receivedAt + BURST_IDLE_MS);
            while (firstMissing < filled.length && filled[firstMissing] !== 0) {
              firstMissing++;
            }
          } else {
            stats.duplicates++;
          }
          if (chunk === end - 1) {
            break;
          }
        }
      } finally {
        const ended = Date.now();
        phase.elapsedMs += ended - requestStarted;
        phase.firstDataMs += (firstDataAt ?? ended) - requestStarted;
      }
      if (phase === stats.initial && firstMissing < filled.length &&
          receivedBytes >= length * LOG_REPAIR_MIN_COVERAGE) {
        stopAt = Math.max(stopAt, Date.now() + LOG_REPAIR_GRACE_MS);
      }
      phase = stats.repair;
      stalledRequests = receivedBytes === before ? stalledRequests + 1 : 0;
    }
    return { bytes, filled, endChunk, complete: firstMissing === filled.length };
  }

  private sendLogRequest(messageId: number, payload: Uint8Array): Promise<void> {
    payload[payload.length - 2] = this.targetSystemId;
    payload[payload.length - 1] = this.targetComponentId;
    return writeAll(this.transport, this.messageFrame(messageId, payload));
  }

  private async endLogData(): Promise<void> {
    try {
      await this.sendLogRequest(LOG_REQUEST_END, new Uint8Array(2));
    } catch {
    }
  }

  private async terminateFtp(): Promise<void> {
    try {
      await this.request(TERMINATE_SESSION, 0, 0, new Uint8Array(0), 300, 0);
    } catch {
    }
  }

  private openedFileSize(opened: FtpPacket): number {
    return opened.data.length === 4 ?
      new DataView(opened.data.buffer, opened.data.byteOffset, 4).getUint32(0, true) : 0;
  }

  async prepareDownload(cancellation?: Cancellation): Promise<void> {
    if (this.targetSystemId === 0) {
      await this.initialize();
    }
    if (!this.prepared) {
      const response = await this.request(RESET_SESSIONS, 0, 0, new Uint8Array(0), 1500, 3, 0, cancellation);
      this.requireAck(response, false);
      this.prepared = true;
    }
  }

  private async walkLogDirectory(root: string, relative: string, depth: number, includeAllFiles: boolean,
    cancellation?: Cancellation): Promise<Px4LogFile[]> {
    if (depth > 4) {
      throw new Error(translate('日志目录层级过深。'));
    }
    const path = relative ? joinPath(root, relative) : root;
    const entries = await this.listDirectory(path, cancellation);
    const files: Px4LogFile[] = [];
    for (const entry of entries) {
      if (!this.validEntryName(entry.name)) {
        continue;
      }
      const child = relative ? `${relative}/${entry.name}` : entry.name;
      if (entry.type === 'D') {
        files.push(...await this.walkLogDirectory(root, child, depth + 1, includeAllFiles, cancellation));
      } else if (entry.type === 'F' && (includeAllFiles || isDownloadableLog(entry.name, entry.size))) {
        files.push({ path: joinPath(root, child), name: entry.name, relativePath: child, size: entry.size });
      }
      if (files.length > 10000) {
        throw new Error(translate('日志文件数量超过 10000，已停止枚举。'));
      }
    }
    return files;
  }

  private validEntryName(name: string): boolean {
    return name.length > 0 && name !== '.' && name !== '..' && !name.includes('/') && !name.includes('\\');
  }

  private async listDirectory(path: string, cancellation?: Cancellation): Promise<DirectoryEntry[]> {
    const encoded = encodeText(path);
    const result: DirectoryEntry[] = [];
    let offset = 0;
    while (true) {
      const response = await this.request(LIST_DIRECTORY, 0, offset, encoded, 1500, 3, 0, cancellation);
      if (response.opcode === NAK) {
        if (response.data[0] === EOF) {
          return result;
        }
        this.requireAck(response, false);
      }
      let count = 0;
      let start = 0;
      for (let index = 0; index <= response.data.length; index++) {
        if (index !== response.data.length && response.data[index] !== 0) {
          continue;
        }
        if (index === start) {
          start = index + 1;
          continue;
        }
        const entry = decodeText(response.data.subarray(start, index));
        start = index + 1;
        count++;
        const type = entry.charAt(0);
        if (type === 'S') {
          continue;
        }
        const fields = entry.slice(1).split('\t');
        const size = fields.length > 1 ? Number(fields[1]) : 0;
        if ((type !== 'F' && type !== 'D') || !Number.isSafeInteger(size) || size < 0) {
          continue;
        }
        result.push({ type, name: fields[0], size });
      }
      if (count === 0) {
        throw new Error(translate('日志目录返回了无法解析的内容。'));
      }
      offset += count;
    }
  }

  private async receiveBurst(file: Px4LogFile, state: DownloadState, sink: LogSink,
    progress: DownloadProgress, cancellation?: Cancellation): Promise<boolean> {
    const sequence = this.nextFtpSequence();
    state.burstRequests++;
    await writeAll(this.transport, this.ftpFrame(sequence, BURST_READ_FILE, 0, state.expectedOffset,
      new Uint8Array(0), FTP_DATA_LENGTH));
    let deadline = Date.now() + BURST_IDLE_MS;
    while (true) {
      this.checkCancelled(cancellation);
      const response = await this.waitFtp(BURST_READ_FILE, deadline, undefined, cancellation);
      if (!response) {
        this.expectedIncomingSeqNumber = (this.expectedIncomingSeqNumber - 2) & 0xffff;
        state.burstTimeouts++;
        state.burstTimeoutMs += BURST_IDLE_MS;
        return true;
      }
      if (response.opcode === ACK) {
        const late = response.offset < state.expectedOffset;
        const currentEnd = response.burstComplete &&
          ((response.sequence - this.expectedIncomingSeqNumber) & 0xffff) < 0x8000;
        await this.acceptChunk(file, state, response, sink, progress);
        deadline = Date.now() + BURST_IDLE_MS;
        if (late && !currentEnd) {
          continue;
        }
        if (response.burstComplete) {
          this.expectedIncomingSeqNumber = response.sequence;
          return true;
        }
        this.expectedIncomingSeqNumber = (response.sequence + 1) & 0xffff;
        continue;
      }
      const age = (this.expectedIncomingSeqNumber - 1 - response.sequence) & 0xffff;
      if (age < 0x8000) {
        continue;
      }
      const error = response.data[0];
      if (error === UNKNOWN_COMMAND && this.allowDownloadFallback) {
        this.diagnostic?.(translate('固件不支持 BurstReadFile，回退到 ReadFile 顺序下载。'));
        return false;
      }
      if (error === EOF) {
        if (response.sequence !== this.expectedIncomingSeqNumber) {
          this.expectedIncomingSeqNumber = response.sequence;
          this.diagnostic?.(translate('EOF 序列不连续，按 QGC 规则从数据前沿重新请求。'));
          return true;
        }
        state.eof = true;
        this.diagnostic?.(translate('Burst 正常 EOF · 数据前沿 {0} / {1} · 已接收 {2}', state.expectedOffset, file.size, state.bytesWritten));
        return true;
      }
      this.requireAck(response, false);
    }
  }

  private async readMissing(file: Px4LogFile, state: DownloadState, sink: LogSink,
    progress: DownloadProgress, cancellation?: Cancellation): Promise<void> {
    const hole = state.missing[0];
    const offset = hole ? hole.offset : state.expectedOffset;
    const available = hole ? hole.length : file.size - offset;
    const length = Math.min(FTP_DATA_LENGTH, available);
    if (length <= 0) {
      throw new Error(translate('日志缺块状态无效。'));
    }
    state.readRequests++;
    const started = Date.now();
    const response = await this.request(READ_FILE, 0, offset, new Uint8Array(0), 1500, 4, length, cancellation);
    state.readMs += Date.now() - started;
    this.requireAck(response, false);
    if (response.offset !== offset || response.data.length === 0 || response.data.length > length) {
      throw new Error(translate('ReadFile 返回了与缺块不符的数据。'));
    }
    if (offset === 0) {
      this.validateUlogHeader(response.data);
    }
    await sink.write(offset, response.data);
    state.readBytes += response.data.length;
    state.bytesWritten += response.data.length;
    if (hole) {
      hole.offset += response.data.length;
      hole.length -= response.data.length;
      if (hole.length === 0) {
        state.missing.shift();
      }
    } else {
      state.expectedOffset = offset + response.data.length;
    }
    progress(state.bytesWritten, file.size);
  }

  private validateUlogHeader(data: Uint8Array): void {
    for (let index = 0; index < ULOG_MAGIC.length; index++) {
      if (data[index] !== ULOG_MAGIC[index]) {
        throw new Error(translate('下载的文件不是有效的 ULog 日志。'));
      }
    }
  }

  private claimMissingRange(state: DownloadState, offset: number, length: number): boolean {
    for (let index = 0; index < state.missing.length; index++) {
      const hole = state.missing[index];
      const holeEnd = hole.offset + hole.length;
      if (offset < hole.offset || offset + length > holeEnd) {
        continue;
      }
      const afterOffset = offset + length;
      const afterLength = holeEnd - afterOffset;
      if (offset === hole.offset) {
        if (afterLength === 0) {
          state.missing.splice(index, 1);
        } else {
          hole.offset = afterOffset;
          hole.length = afterLength;
        }
      } else {
        hole.length = offset - hole.offset;
        if (afterLength > 0) {
          state.missing.splice(index + 1, 0, { offset: afterOffset, length: afterLength });
        }
      }
      return true;
    }
    return false;
  }

  private async acceptChunk(file: Px4LogFile, state: DownloadState, packet: FtpPacket,
    sink: LogSink, progress: DownloadProgress): Promise<void> {
    if (packet.session !== 0 || packet.data.length === 0 || packet.offset >= file.size ||
        packet.offset + packet.data.length > file.size) {
      throw new Error(translate('FTP 返回了无效的日志分块。'));
    }
    if (packet.offset === 0) {
      this.validateUlogHeader(packet.data);
    }
    if (packet.offset < state.expectedOffset) {
      if (!this.claimMissingRange(state, packet.offset, packet.data.length)) {
        return;
      }
      await sink.write(packet.offset, packet.data);
      state.bytesWritten += packet.data.length;
      progress(state.bytesWritten, file.size);
      return;
    }
    if (packet.offset > state.expectedOffset) {
      state.missing.push({ offset: state.expectedOffset, length: packet.offset - state.expectedOffset });
    }
    await sink.write(packet.offset, packet.data);
    state.bytesWritten += packet.data.length;
    state.expectedOffset = packet.offset + packet.data.length;
    progress(state.bytesWritten, file.size);
  }

  private async request(opcode: number, session: number, offset: number, data: Uint8Array,
    timeoutMs: number = 1500, retries: number = 3, size: number = 0,
    cancellation?: Cancellation): Promise<FtpPacket> {
    const sequence = this.nextFtpSequence();
    const frame = this.ftpFrame(sequence, opcode, session, offset, data, size);
    for (let attempt = 0; attempt <= retries; attempt++) {
      this.checkCancelled(cancellation);
      await writeAll(this.transport, frame);
      const response = await this.waitFtp(opcode, Date.now() + timeoutMs, (sequence + 1) & 0xffff, cancellation);
      if (response) {
        return response;
      }
    }
    throw new Error(translate('FTP 命令 {0} 响应超时。', opcode));
  }

  private requireAck(packet: FtpPacket, allowEof: boolean): void {
    if (packet.opcode === ACK) {
      return;
    }
    const code = packet.data[0] ?? 1;
    if (packet.opcode === NAK && allowEof && code === EOF) {
      return;
    }
    throw new FtpFailure(code, packet.requestOpcode, code === 2 ? packet.data[1] : undefined);
  }

  private nextFtpSequence(): number {
    const sequence = (this.expectedIncomingSeqNumber + 1) & 0xffff;
    this.expectedIncomingSeqNumber = (this.expectedIncomingSeqNumber + 2) & 0xffff;
    return sequence;
  }

  private ftpFrame(sequence: number, opcode: number, session: number, offset: number,
    data: Uint8Array, size: number): Uint8Array {
    if (data.length > FTP_DATA_LENGTH || size > 255 || offset < 0 || offset > 0xffffffff) {
      throw new Error(translate('FTP 请求参数无效。'));
    }
    const payload = new Uint8Array(FILE_TRANSFER_LENGTH);
    payload[0] = 0;
    payload[1] = this.targetSystemId;
    payload[2] = this.targetComponentId;
    const start = 3;
    new DataView(payload.buffer).setUint16(start, sequence, true);
    payload[start + 2] = session;
    payload[start + 3] = opcode;
    payload[start + 4] = data.length > 0 ? data.length : size;
    payload[start + 5] = 0;
    payload[start + 6] = 0;
    payload[start + 7] = 0;
    new DataView(payload.buffer).setUint32(start + 8, offset, true);
    payload.set(data, start + FTP_HEADER_LENGTH);
    return this.messageFrame(FILE_TRANSFER_ID, payload);
  }

  private messageFrame(messageId: number, payload: Uint8Array): Uint8Array {
    const frame = encodeMavlink2(messageId, payload, this.sequence);
    this.sequence = (this.sequence + 1) & 0xff;
    return frame;
  }

  private parseFtp(frame: MavlinkFrame): FtpPacket {
    if (frame.signed) {
      throw new Error(translate('暂不支持带 MAVLink 签名的日志下载。'));
    }
    const start = 3;
    const size = frame.payload[start + 4] ?? 0;
    if (size > FTP_DATA_LENGTH) {
      throw new Error(translate('FTP 响应尺寸无效。'));
    }
    const end = start + FTP_HEADER_LENGTH + size;
    let payload = frame.payload;
    if (payload.length < end) {
      // MAVLink 2 omits trailing zero bytes from the wire representation.
      payload = new Uint8Array(end);
      payload.set(frame.payload);
    }
    const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
    return {
      sequence: view.getUint16(start, true),
      session: payload[start + 2],
      opcode: payload[start + 3],
      requestOpcode: payload[start + 5],
      burstComplete: payload[start + 6] !== 0,
      offset: view.getUint32(start + 8, true),
      data: payload.subarray(start + FTP_HEADER_LENGTH, end),
    };
  }

  private async waitFtp(requestOpcode: number, deadline: number,
    expectedSequence?: number, cancellation?: Cancellation): Promise<FtpPacket | undefined> {
    while (Date.now() < deadline) {
      const frame = await this.nextFrame(deadline, cancellation);
      if (!frame) {
        return undefined;
      }
      this.checkVehicleArmed(frame);
      if (frame.messageId !== FILE_TRANSFER_ID || frame.systemId !== this.targetSystemId) {
        continue;
      }
      const packet = this.parseFtp(frame);
      if (packet.requestOpcode !== requestOpcode ||
          (expectedSequence !== undefined && packet.sequence !== expectedSequence)) {
        continue;
      }
      return packet;
    }
    return undefined;
  }

  private async waitVehicleFrame(messageId: number, deadline: number,
    cancellation?: Cancellation): Promise<MavlinkFrame | undefined> {
    while (Date.now() < deadline) {
      const frame = await this.nextFrame(deadline, cancellation);
      if (!frame) {
        break;
      }
      this.checkVehicleArmed(frame);
      if (frame.messageId === messageId && frame.systemId === this.targetSystemId &&
          frame.componentId === this.targetComponentId) {
        if (frame.signed) {
          throw new Error(translate('暂不支持带 MAVLink 签名的日志下载。'));
        }
        return frame;
      }
    }
    return undefined;
  }

  private checkVehicleArmed(frame: MavlinkFrame): void {
    if (frame.messageId === HEARTBEAT_ID && frame.systemId === this.targetSystemId &&
        frame.payload.length >= 7 && (frame.payload[6] & 0x80) !== 0) {
      throw new LogTransferStopped(translate('飞控在日志操作期间解锁，已停止传输。'));
    }
  }

  private nextFrame(deadline: number, cancellation?: Cancellation): Promise<MavlinkFrame | undefined> {
    return this.frameReader.nextFrame(deadline, () => this.checkCancelled(cancellation));
  }

  private checkCancelled(cancellation?: Cancellation): void {
    if (cancellation?.cancelled) {
      throw new LogTransferStopped(translate('日志下载已取消。'));
    }
  }
}
