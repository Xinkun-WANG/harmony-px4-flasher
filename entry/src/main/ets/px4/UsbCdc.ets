import { getUiLanguage, translate, translateFor, UiLanguage } from './I18n';
import { BusinessError, usbManager } from '@kit.BasicServicesKit';
import type { UsbLogTransport } from './Harmony';
import { isSupportedPx4Usb } from './Workflow';

const STREAM_READ_BYTES = 16 * 1024;
const STREAM_READ_TIMEOUT_MS = 250;
const STREAM_QUEUE_LIMIT = 4 * 1024 * 1024;
const STREAM_ASYNC_DEPTH = 4;
const STREAM_CALLBACK_WATCHDOG_MS = 1250;
const EMPTY_USB_USER_DATA = new Uint8Array(0);

export enum UsbLogReadMode {
  Bulk,
  AsyncSingle,
  AsyncQueued,
  Native,
}

export function usbLogReadModeLabel(mode: UsbLogReadMode, language: UiLanguage = getUiLanguage()): string {
  switch (mode) {
    case UsbLogReadMode.AsyncSingle: return translateFor(language, '异步 1 个');
    case UsbLogReadMode.AsyncQueued: return translateFor(language, '异步 {0} 个', STREAM_ASYNC_DEPTH);
    case UsbLogReadMode.Native: return translateFor(language, '原生批量');
    default: return translateFor(language, '原版单请求');
  }
}

interface AsyncReadResult {
  count: number;
  ended: number;
  timedOut: boolean;
  error?: Error;
}

interface PendingUsbRead {
  slot: AsyncReadSlot;
  started: number;
  completion: Promise<AsyncReadResult>;
}

class AsyncReadSlot {
  readonly buffer: Uint8Array;
  onComplete?: (result: AsyncReadResult) => void;

  constructor(size: number) {
    this.buffer = new Uint8Array(size);
  }

  readonly callback = (error: BusinessError, result: usbManager.SubmitTransferCallback): void => {
    const ended = Date.now();
    const count = result?.actualLength ?? 0;
    const status = result?.status;
    const timedOut = status === usbManager.UsbTransferStatus.TRANSFER_TIMED_OUT;
    if (!Number.isInteger(count) || count < 0 || count > this.buffer.length) {
      const failure = new Error(translate('USB 异步 Bulk IN 返回无效长度 {0}。', count));
      this.finish({ count: 0, ended, timedOut: false, error: failure });
    } else if (!timedOut && (error || status !== usbManager.UsbTransferStatus.TRANSFER_COMPLETED)) {
      const failure = error ?? new Error(translate('USB 异步 Bulk IN 返回状态 {0}。', status));
      this.finish({ count: 0, ended, timedOut: false, error: failure });
    } else {
      this.finish({ count, ended, timedOut });
    }
  };

  finish(result: AsyncReadResult): void {
    const complete = this.onComplete;
    this.onComplete = undefined;
    complete?.(result);
  }
}

interface CdcInterfaces {
  control: usbManager.USBInterface;
  data: usbManager.USBInterface;
  input: usbManager.USBEndpoint;
  output: usbManager.USBEndpoint;
}

export function findPx4Devices(): Readonly<usbManager.USBDevice>[] {
  return usbManager.getDevices().filter(device => isSupportedPx4Usb(device));
}

export function cdcInterfaces(device: usbManager.USBDevice): CdcInterfaces {
  // Supported PX4 flight stacks and bootloaders expose one CDC ACM function.
  if (device.configs.length !== 1) {
    throw new Error(translate('PX4 USB 配置数量异常。'));
  }
  const interfaces = device.configs[0].interfaces.filter(iface => iface.alternateSetting === 0);
  const controls = interfaces.filter(iface => iface.clazz === 0x02 && iface.subClass === 0x02);
  const dataInterfaces = interfaces.filter(iface => iface.clazz === 0x0a);
  if (controls.length !== 1 || dataInterfaces.length !== 1) {
    throw new Error(translate('未找到唯一一组 CDC ACM 控制和数据接口。'));
  }
  const data = dataInterfaces[0];
  const bulk = usbManager.UsbEndpointTransferType.TRANSFER_TYPE_BULK;
  const input = data.endpoints.find(endpoint => endpoint.type === bulk &&
    endpoint.direction === usbManager.USBRequestDirection.USB_REQUEST_DIR_FROM_DEVICE);
  const output = data.endpoints.find(endpoint => endpoint.type === bulk &&
    endpoint.direction === usbManager.USBRequestDirection.USB_REQUEST_DIR_TO_DEVICE);
  if (!input || !output || input.maxPacketSize < 8 || input.maxPacketSize > 1024) {
    throw new Error(translate('CDC ACM 数据接口缺少有效的 Bulk IN 或 Bulk OUT 端点。'));
  }
  return { control: controls[0], data, input, output };
}

export class UsbCdc implements UsbLogTransport {
  private pipe: usbManager.USBDevicePipe;
  private cdc: CdcInterfaces;
  private claimed: usbManager.USBInterface[] = [];
  private received: Uint8Array = new Uint8Array(0);
  private closed: boolean = false;
  private streaming: boolean = false;
  private streamTask?: Promise<void>;
  private streamMode: UsbLogReadMode = UsbLogReadMode.Bulk;
  private streamInFlight: number = 0;
  private streamInFlightPeak: number = 0;
  private streamQueue: Uint8Array[] = [];
  private streamHead: number = 0;
  private streamOffset: number = 0;
  private streamBytes: number = 0;
  private streamError?: Error;
  private streamNotify?: () => void;
  private streamReads: number = 0;
  private streamReadBytes: number = 0;
  private streamTimeouts: number = 0;
  private streamReadMs: number = 0;
  private streamReadGapMs: number = 0;
  private streamPeakBytes: number = 0;
  private streamLastReadEnd?: number;

  private constructor(pipe: usbManager.USBDevicePipe, cdc: CdcInterfaces) {
    this.pipe = pipe;
    this.cdc = cdc;
  }

  static async ensureAccess(name: string): Promise<void> {
    if (!usbManager.hasRight(name) && !await usbManager.requestRight(name)) {
      throw new Error(translate('未获得设备访问授权。'));
    }
  }

  static async connect(device: usbManager.USBDevice): Promise<UsbCdc> {
    // Re-enumeration can replace the USB address. Verify that this is still the selected device.
    const current = findPx4Devices().find(candidate => candidate.name === device.name &&
      candidate.busNum === device.busNum && candidate.devAddress === device.devAddress);
    if (!current) {
      throw new Error(translate('所选飞控已重新枚举，请刷新 USB 设备。'));
    }
    const cdc = cdcInterfaces(current);
    let session: UsbCdc | undefined;
    let step = translate('申请 USB 设备访问');
    try {
      await UsbCdc.ensureAccess(current.name);
      step = translate('打开 USB 设备');
      session = new UsbCdc(usbManager.connectDevice(current), cdc);

      step = translate('接管 CDC ACM 控制接口');
      session.claim(cdc.control);
      step = translate('接管 CDC ACM 数据接口');
      session.claim(cdc.data);

      step = translate('设置 CDC 串口参数');
      const line = new Uint8Array(7);
      new DataView(line.buffer).setUint32(0, 115200, true);
      line[6] = 8; // 8 data bits, no parity, one stop bit.
      await session.control(0x20, 0, line);
      step = translate('启用 CDC DTR/RTS');
      await session.control(0x22, 0x03, new Uint8Array(0));
      return session;
    } catch (error) {
      await session?.close();
      const cause = error as BusinessError;
      const code = cause.code ? `[${cause.code}] ` : '';
      throw new Error(translate('{0}失败。\n{1}{2}', step, code, cause.message));
    }
  }

  private claim(iface: usbManager.USBInterface): void {
    // The selected PX4 interface can be attached to the OS CDC ACM driver.
    const result = usbManager.claimInterface(this.pipe, iface, true);
    if (result !== 0) {
      throw new Error(translate('接口 {0} 返回 {1}。', iface.id, result));
    }
    this.claimed.push(iface);
  }

  private async control(request: number, value: number, data: Uint8Array): Promise<void> {
    const params: usbManager.USBDeviceRequestParams = {
      bmRequestType: 0x21, // Host-to-device, class, interface.
      bRequest: request,
      wValue: value,
      wIndex: this.cdc.control.id,
      wLength: data.length,
      data,
    };
    const count = await usbManager.usbControlTransfer(this.pipe, params, 1000);
    if (count !== data.length) {
      throw new Error(translate('USB 控制请求 0x{0} 返回 {1}。', request.toString(16), count));
    }
  }

  startStreaming(mode: UsbLogReadMode = UsbLogReadMode.Bulk): void {
    if (this.closed || this.streaming) {
      return;
    }
    if (mode !== UsbLogReadMode.Bulk && typeof usbManager.usbSubmitTransfer !== 'function') {
      throw new Error(translate('当前系统未提供异步 Bulk IN。请在 USB 接收模式中选择原版单请求。'));
    }
    this.streamMode = mode;
    this.streaming = true;
    this.streamTask = this.streamLoop();
  }

  takeStreamDiagnostics(): string {
    const wait = this.streamMode === UsbLogReadMode.Bulk ?
      translate('调用内 {0} ms · 调用间隔累计 {1} ms', this.streamReadMs, this.streamReadGapMs) :
      translate('请求等待累计 {0} ms（可重叠） · 待完成请求峰值 {1}', this.streamReadMs, this.streamInFlightPeak);
    const result = translate('USB · Bulk IN · {0} 字节 / {1} 次读取', this.streamReadBytes, this.streamReads) +
      translate(' · 超时 {0} 次 · {1} · {2}', this.streamTimeouts, usbLogReadModeLabel(this.streamMode), wait) +
      translate(' · 接收队列峰值 {0} 字节', this.streamPeakBytes) +
      translate(' · 端点包长 {0} 字节', this.cdc.input.maxPacketSize);
    this.streamReads = 0;
    this.streamReadBytes = 0;
    this.streamTimeouts = 0;
    this.streamReadMs = 0;
    this.streamReadGapMs = 0;
    this.streamPeakBytes = this.streamBytes;
    this.streamLastReadEnd = undefined;
    this.streamInFlightPeak = this.streamInFlight;
    return result;
  }

  private async streamLoop(): Promise<void> {
    try {
      if (this.streamMode === UsbLogReadMode.Bulk) {
        await this.streamBulkReads();
      } else {
        await this.streamAsyncReads(this.streamMode === UsbLogReadMode.AsyncSingle ? 1 : STREAM_ASYNC_DEPTH);
      }
    } catch (error) {
      if (!this.closed) {
        this.streamError = error as Error;
        this.notifyStream();
      }
    }
  }

  private async streamBulkReads(): Promise<void> {
    const packet = new Uint8Array(Math.max(this.cdc.input.maxPacketSize, STREAM_READ_BYTES));
    while (!this.closed) {
      if (this.streamBytes >= STREAM_QUEUE_LIMIT) {
        await new Promise<void>(resolve => setTimeout(resolve, 5));
        continue;
      }
      const started = Date.now();
      if (this.streamLastReadEnd !== undefined) {
        this.streamReadGapMs += started - this.streamLastReadEnd;
      }
      const count = await usbManager.bulkTransfer(this.pipe, this.cdc.input, packet, STREAM_READ_TIMEOUT_MS);
      if (this.closed) {
        break;
      }
      this.streamLastReadEnd = Date.now();
      const readMs = this.streamLastReadEnd - started;
      const timedOut = count === -1 && readMs >= STREAM_READ_TIMEOUT_MS;
      this.queueStreamRead(packet, timedOut ? 0 : count, readMs, timedOut);
    }
  }

  private async streamAsyncReads(depth: number): Promise<void> {
    const pending: PendingUsbRead[] = [];
    const free: AsyncReadSlot[] = [];
    for (let index = 0; index < depth; index++) {
      free.push(new AsyncReadSlot(Math.max(this.cdc.input.maxPacketSize, STREAM_READ_BYTES)));
    }
    const watchdog = setInterval((): void => {
      const now = Date.now();
      for (const read of pending) {
        if (now - read.started >= STREAM_CALLBACK_WATCHDOG_MS) {
          read.slot.finish({
            count: 0, ended: now, timedOut: false, error: new Error(translate('USB 异步 Bulk IN 未返回完成回调。')),
          });
        }
      }
    }, STREAM_READ_TIMEOUT_MS);
    try {
      while (!this.closed) {
        while (free.length > 0 && this.streamBytes < STREAM_QUEUE_LIMIT) {
          const slot = free[free.length - 1];
          free.pop();
          pending.push(this.submitAsyncRead(slot));
        }
        if (pending.length === 0) {
          await new Promise<void>(resolve => setTimeout(resolve, 5));
          continue;
        }
        // USB carries a byte stream. Consume callbacks in submission order.
        const read = pending[0];
        const result = await read.completion;
        pending.shift();
        if (this.closed) {
          break;
        }
        if (result.error) {
          throw result.error;
        }
        this.queueStreamRead(read.slot.buffer, result.count, result.ended - read.started, result.timedOut);
        free.push(read.slot);
      }
    } finally {
      // Let the short USB timeout drain outstanding reads before releasing the pipe.
      for (const read of pending) {
        await read.completion;
      }
      clearInterval(watchdog);
    }
  }

  private submitAsyncRead(slot: AsyncReadSlot): PendingUsbRead {
    const started = Date.now();
    const completion = new Promise<AsyncReadResult>(resolve => {
      slot.onComplete = (result: AsyncReadResult): void => {
        this.streamInFlight--;
        resolve(result);
      };
    });
    const transfer: usbManager.UsbDataTransferParams = {
      devPipe: this.pipe,
      endpoint: this.cdc.input.address,
      flags: usbManager.UsbTransferFlags.USB_TRANSFER_FREE_TRANSFER,
      type: usbManager.UsbEndpointTransferType.TRANSFER_TYPE_BULK,
      timeout: STREAM_READ_TIMEOUT_MS,
      length: slot.buffer.length,
      buffer: slot.buffer,
      userData: EMPTY_USB_USER_DATA,
      isoPacketCount: 0,
      callback: slot.callback,
    };
    this.streamInFlight++;
    try {
      usbManager.usbSubmitTransfer(transfer);
    } catch (error) {
      slot.finish({ count: 0, ended: Date.now(), timedOut: false, error: error as Error });
      const failure = error as BusinessError;
      throw new Error(translate('无法提交 USB 异步 Bulk IN（{0}）。{1}', failure.code ?? translate('未知错误'), failure.message));
    }
    this.streamInFlightPeak = Math.max(this.streamInFlightPeak, this.streamInFlight);
    return { slot, started, completion };
  }

  private queueStreamRead(packet: Uint8Array, count: number, waitMs: number, timedOut: boolean): void {
    this.streamReads++;
    this.streamReadMs += waitMs;
    if (timedOut) {
      this.streamTimeouts++;
    }
    if (!Number.isInteger(count) || count < 0 || count > packet.length) {
      throw new Error(translate('USB Bulk IN 端点 0x{0} 返回 {1}。', this.cdc.input.address.toString(16), count));
    }
    if (count > 0) {
      this.streamQueue.push(packet.slice(0, count));
      this.streamBytes += count;
      this.streamPeakBytes = Math.max(this.streamPeakBytes, this.streamBytes);
      this.streamReadBytes += count;
      this.notifyStream();
    }
  }

  private notifyStream(): void {
    const notify = this.streamNotify;
    this.streamNotify = undefined;
    notify?.();
  }

  private waitForStream(timeoutMs: number): Promise<void> {
    return new Promise<void>(resolve => {
      let completed = false;
      const finish = (): void => {
        if (completed) {
          return;
        }
        completed = true;
        clearTimeout(timer);
        if (this.streamNotify === finish) {
          this.streamNotify = undefined;
        }
        resolve();
      };
      const timer = setTimeout(finish, timeoutMs);
      this.streamNotify = finish;
      if (this.streamBytes > 0 || this.streamError || this.closed) {
        finish();
      }
    });
  }

  private async readStreaming(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    const deadline = Date.now() + timeoutMs;
    while (this.streamBytes === 0) {
      if (this.streamError) {
        throw this.streamError;
      }
      if (this.closed) {
        throw new Error(translate('USB 直连已关闭。'));
      }
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        return 0;
      }
      await this.waitForStream(remaining);
    }
    let count = 0;
    while (count < buffer.length && this.streamHead < this.streamQueue.length) {
      const packet = this.streamQueue[this.streamHead];
      const available = packet.length - this.streamOffset;
      const length = Math.min(buffer.length - count, available);
      buffer.set(packet.subarray(this.streamOffset, this.streamOffset + length), count);
      count += length;
      this.streamOffset += length;
      this.streamBytes -= length;
      if (this.streamOffset === packet.length) {
        this.streamHead++;
        this.streamOffset = 0;
      }
    }
    if (this.streamHead === this.streamQueue.length) {
      this.streamQueue = [];
      this.streamHead = 0;
    } else if (this.streamHead > 64) {
      this.streamQueue = this.streamQueue.slice(this.streamHead);
      this.streamHead = 0;
    }
    return count;
  }

  async read(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    if (this.closed) {
      throw new Error(translate('USB 直连已关闭。'));
    }
    if (this.streaming) {
      return this.readStreaming(buffer, timeoutMs);
    }
    if (this.received.length === 0) {
      // Aggregate USB packets to reduce host API overhead during MAVLink FTP bursts.
      const packet = new Uint8Array(Math.max(this.cdc.input.maxPacketSize, 16 * 1024));
      const start = Date.now();
      const count = await usbManager.bulkTransfer(this.pipe, this.cdc.input, packet, timeoutMs);
      if (count === -1 && Date.now() - start >= timeoutMs) {
        // bulkTransfer can return -1 on both timeout and driver failure.
        // Immediate failures still surface as I/O errors.
        return 0;
      }
      if (count < 0 || count > packet.length) {
        throw new Error(translate('USB Bulk IN 端点 0x{0} 返回 {1}。', this.cdc.input.address.toString(16), count));
      }
      this.received = packet.subarray(0, count);
    }
    const count = Math.min(buffer.length, this.received.length);
    buffer.set(this.received.subarray(0, count));
    this.received = this.received.subarray(count);
    return count;
  }

  write(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    if (this.closed) {
      return Promise.reject(new Error(translate('USB 直连已关闭。')));
    }
    return usbManager.bulkTransfer(this.pipe, this.cdc.output, buffer, timeoutMs);
  }

  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    this.closed = true;
    const wasStreaming = this.streaming;
    this.streaming = false;
    this.received = new Uint8Array(0);
    this.streamQueue = [];
    this.streamBytes = 0;
    this.notifyStream();
    if (this.streamMode !== UsbLogReadMode.Bulk) {
      await this.streamTask;
    }
    if (wasStreaming) {
      try {
        await this.control(0x22, 0, new Uint8Array(0));
      } catch {
        // A disconnected flight controller may not receive the DTR/RTS release.
      }
    }
    for (let index = this.claimed.length - 1; index >= 0; index--) {
      try {
        usbManager.releaseInterface(this.pipe, this.claimed[index]);
      } catch {
        // The USB device may already have disconnected.
      }
    }
    try {
      usbManager.closePipe(this.pipe);
    } catch {
      // The USB device may already have disconnected.
    }
  }
}
