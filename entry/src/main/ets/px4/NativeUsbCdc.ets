import { translate } from './I18n';
import { usbManager } from '@kit.BasicServicesKit';
import nativeUsb from 'libpx4_usb.so';
import type { UsbLogTransport } from './Harmony';
import { cdcInterfaces, UsbCdc } from './UsbCdc';

export class NativeUsbCdc implements UsbLogTransport {
  private pipe: usbManager.USBDevicePipe;
  private session: Object;
  private closed: boolean = false;

  private constructor(pipe: usbManager.USBDevicePipe, session: Object) {
    this.pipe = pipe;
    this.session = session;
  }

  static async connect(device: usbManager.USBDevice): Promise<NativeUsbCdc> {
    await UsbCdc.ensureAccess(device.name);
    const cdc = cdcInterfaces(device);
    const pipe = usbManager.connectDevice(device);
    try {
      const fd = usbManager.getFileDescriptor(pipe);
      if (!Number.isInteger(fd) || fd < 0 || fd >= 88000000) {
        throw new Error(translate('获取 USB 文件描述符失败（{0}）。', fd));
      }
      const session = nativeUsb.open(fd, cdc.control.id, cdc.data.id, cdc.input.address, cdc.output.address);
      return new NativeUsbCdc(pipe, session);
    } catch (error) {
      try {
        usbManager.closePipe(pipe);
      } catch {
        // The device can disconnect during native USB setup.
      }
      throw error as Error;
    }
  }

  async read(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    const data = await nativeUsb.read(this.session, buffer.length, timeoutMs);
    buffer.set(data);
    return data.length;
  }

  write(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    return nativeUsb.write(this.session, buffer, timeoutMs);
  }

  takeStreamDiagnostics(): string {
    return nativeUsb.diagnostics(this.session);
  }

  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    this.closed = true;
    try {
      nativeUsb.close(this.session);
    } finally {
      try {
        usbManager.closePipe(this.pipe);
      } catch {
        // The device may already have disconnected.
      }
    }
  }
}
