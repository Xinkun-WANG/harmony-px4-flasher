import { translate } from './I18n';
import { util } from '@kit.ArkTS';
import { BusinessError, serial, serialManager, zlib } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { MAX_PACKAGE_BYTES, makeFirmware, parsePackage } from './Protocol';
import type { Firmware, SerialTransport } from './Protocol';

export interface HarmonyTransport extends SerialTransport {
  close(): Promise<void>;
}

export interface UsbLogTransport extends HarmonyTransport {
  takeStreamDiagnostics(): string;
}

export class HarmonySerial implements HarmonyTransport {
  private portId: number;

  private constructor(portId: number) {
    this.portId = portId;
  }

  static async connect(portId: number): Promise<HarmonySerial> {
    if (!serialManager.hasSerialRight(portId) && !await serialManager.requestSerialRight(portId)) {
      throw new Error(translate('串口授权未通过。'));
    }
    serialManager.open(portId);
    try {
      serialManager.setAttribute(portId, {
        baudRate: serialManager.BaudRates.BAUDRATE_115200,
        dataBits: serialManager.DataBits.DATABIT_8,
        parity: serialManager.Parity.PARITY_NONE,
        stopBits: serialManager.StopBits.STOPBIT_1,
      });
      return new HarmonySerial(portId);
    } catch (error) {
      try {
        serialManager.close(portId);
      } catch {
        // The port may have disconnected.
      }
      throw error as Error;
    }
  }

  async read(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    try {
      return await serialManager.read(this.portId, buffer, timeoutMs);
    } catch (error) {
      if ((error as BusinessError).code === 31400006) {
        return 0;
      }
      throw error as Error;
    }
  }

  write(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    return serialManager.write(this.portId, buffer, timeoutMs);
  }

  async close(): Promise<void> {
    try {
      serialManager.close(this.portId);
    } catch {
      // Rebooting the board can remove the port before close.
    }
  }
}

export class SystemSerial implements HarmonyTransport {
  private port: serial.SerialPort;
  private received: Uint8Array = new Uint8Array(0);
  private onReceive?: () => void;
  private closed: boolean = false;
  private overflow: boolean = false;

  private constructor(port: serial.SerialPort) {
    this.port = port;
  }

  static async connect(port: serial.SerialPort): Promise<SystemSerial> {
    await port.open({ baudRate: 115200 });
    const session = new SystemSerial(port);
    try {
      port.onDataRead((data: Uint8Array): void => {
        session.receive(data);
      });
      return session;
    } catch (error) {
      await session.close();
      throw error as Error;
    }
  }

  private notifyReader(): void {
    const callback = this.onReceive;
    this.onReceive = undefined;
    callback?.();
  }

  private receive(data: Uint8Array): void {
    if (this.closed || this.overflow || data.length === 0) {
      return;
    }
    if (this.received.length + data.length > 4 * 1024 * 1024) {
      this.overflow = true;
    } else {
      const next = new Uint8Array(this.received.length + data.length);
      next.set(this.received);
      next.set(data, this.received.length);
      this.received = next;
    }
    this.notifyReader();
  }

  async read(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    if (this.received.length === 0 && !this.closed && !this.overflow && timeoutMs > 0) {
      await new Promise<void>((resolve): void => {
        const timeoutId = setTimeout(() => {
          this.onReceive = undefined;
          resolve();
        }, timeoutMs);
        this.onReceive = (): void => {
          clearTimeout(timeoutId);
          resolve();
        };
      });
    }
    if (this.closed || this.overflow) {
      throw new Error(this.closed ? translate('系统串口已关闭。') : translate('系统串口接收缓冲区已满，请重新检测端口。'));
    }
    const count = Math.min(this.received.length, buffer.length);
    if (count > 0) {
      buffer.set(this.received.subarray(0, count));
      this.received = this.received.slice(count);
    }
    return count;
  }

  write(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    return this.port.write(buffer, timeoutMs);
  }

  async close(): Promise<void> {
    this.closed = true;
    this.notifyReader();
    try {
      await this.port.close();
    } catch {
      // USB may have re-enumerated. The service releases the old port on disconnect.
    }
  }
}

export async function loadFirmware(uri: string, expectedBoardId: number): Promise<Firmware> {
  const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
  let bytes: Uint8Array;
  try {
    const size = (await fileIo.stat(file.fd)).size;
    if (size <= 0 || size > MAX_PACKAGE_BYTES) {
      throw new Error(translate('固件文件为空或超过 12 MiB。'));
    }
    bytes = new Uint8Array(size);
    for (let offset = 0; offset < size;) {
      const chunk = new ArrayBuffer(Math.min(65536, size - offset));
      const count = await fileIo.read(file.fd, chunk, { offset });
      if (count <= 0) {
        throw new Error(translate('固件文件读取不完整。'));
      }
      bytes.set(new Uint8Array(chunk, 0, count), offset);
      offset += count;
    }
  } finally {
    await fileIo.close(file);
  }

  const metadata = parsePackage(util.TextDecoder.create('utf-8').decodeToString(bytes), expectedBoardId);
  const compressed = new util.Base64Helper().decodeSync(metadata.image);
  const source = compressed.buffer.slice(compressed.byteOffset, compressed.byteOffset + compressed.byteLength);
  const dest = new ArrayBuffer(metadata.image_size);
  const output = await zlib.createZipSync().uncompress(dest, source);
  if (output.status !== 0 || output.destLen !== metadata.image_size) {
    throw new Error(translate('固件解压失败或尺寸不符。'));
  }
  return makeFirmware(metadata, new Uint8Array(dest));
}
