import { BusinessError, usbManager } from '@kit.BasicServicesKit';
import type { HarmonyTransport } from './Harmony';
import { isSupportedPx4Usb } from './Workflow';

interface CdcInterfaces {
  control: usbManager.USBInterface;
  data: usbManager.USBInterface;
  input: usbManager.USBEndpoint;
  output: usbManager.USBEndpoint;
}

export function findPx4Devices(): Readonly<usbManager.USBDevice>[] {
  return usbManager.getDevices().filter(device => isSupportedPx4Usb(device));
}

function cdcInterfaces(device: usbManager.USBDevice): CdcInterfaces {
  // Supported PX4 flight stacks and bootloaders expose one CDC ACM function.
  if (device.configs.length !== 1) {
    throw new Error('PX4 USB 配置数量异常。');
  }
  const interfaces = device.configs[0].interfaces.filter(iface => iface.alternateSetting === 0);
  const controls = interfaces.filter(iface => iface.clazz === 0x02 && iface.subClass === 0x02);
  const dataInterfaces = interfaces.filter(iface => iface.clazz === 0x0a);
  if (controls.length !== 1 || dataInterfaces.length !== 1) {
    throw new Error('未找到唯一一组 CDC ACM 控制和数据接口。');
  }
  const data = dataInterfaces[0];
  const bulk = usbManager.UsbEndpointTransferType.TRANSFER_TYPE_BULK;
  const input = data.endpoints.find(endpoint => endpoint.type === bulk &&
    endpoint.direction === usbManager.USBRequestDirection.USB_REQUEST_DIR_FROM_DEVICE);
  const output = data.endpoints.find(endpoint => endpoint.type === bulk &&
    endpoint.direction === usbManager.USBRequestDirection.USB_REQUEST_DIR_TO_DEVICE);
  if (!input || !output || input.maxPacketSize < 8 || input.maxPacketSize > 1024) {
    throw new Error('CDC ACM 数据接口缺少有效的 Bulk IN 或 Bulk OUT 端点。');
  }
  return { control: controls[0], data, input, output };
}

export class UsbCdc implements HarmonyTransport {
  private pipe: usbManager.USBDevicePipe;
  private cdc: CdcInterfaces;
  private claimed: usbManager.USBInterface[] = [];
  private received: Uint8Array = new Uint8Array(0);
  private closed: boolean = false;

  private constructor(pipe: usbManager.USBDevicePipe, cdc: CdcInterfaces) {
    this.pipe = pipe;
    this.cdc = cdc;
  }

  static async connect(device: usbManager.USBDevice): Promise<UsbCdc> {
    // Re-enumeration can replace the USB address. Verify that this is still the selected device.
    const current = findPx4Devices().find(candidate => candidate.name === device.name &&
      candidate.busNum === device.busNum && candidate.devAddress === device.devAddress);
    if (!current) {
      throw new Error('所选飞控已重新枚举，请刷新 USB 设备。');
    }
    const cdc = cdcInterfaces(current);
    let session: UsbCdc | undefined;
    let step = '申请 USB 设备访问';
    try {
      if (!usbManager.hasRight(current.name) && !await usbManager.requestRight(current.name)) {
        throw new Error('未获得设备访问授权。');
      }
      step = '打开 USB 设备';
      session = new UsbCdc(usbManager.connectDevice(current), cdc);

      step = '接管 CDC ACM 控制接口';
      session.claim(cdc.control);
      step = '接管 CDC ACM 数据接口';
      session.claim(cdc.data);

      step = '设置 CDC 串口参数';
      const line = new Uint8Array(7);
      new DataView(line.buffer).setUint32(0, 115200, true);
      line[6] = 8; // 8 data bits, no parity, one stop bit.
      await session.control(0x20, 0, line);
      step = '启用 CDC DTR/RTS';
      await session.control(0x22, 0x03, new Uint8Array(0));
      return session;
    } catch (error) {
      await session?.close();
      const cause = error as BusinessError;
      const code = cause.code ? `[${cause.code}] ` : '';
      throw new Error(`${step}失败。\n${code}${cause.message}`);
    }
  }

  private claim(iface: usbManager.USBInterface): void {
    // The selected PX4 interface can be attached to the OS CDC ACM driver.
    const result = usbManager.claimInterface(this.pipe, iface, true);
    if (result !== 0) {
      throw new Error(`接口 ${iface.id} 返回 ${result}。`);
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
      throw new Error(`USB 控制请求 0x${request.toString(16)} 返回 ${count}。`);
    }
  }

  async read(buffer: Uint8Array, timeoutMs: number): Promise<number> {
    if (this.closed) {
      throw new Error('USB 直连已关闭。');
    }
    if (this.received.length === 0) {
      // Read one full USB packet. PX4 protocol consumers can request only one or two bytes.
      const packet = new Uint8Array(this.cdc.input.maxPacketSize);
      const start = Date.now();
      const count = await usbManager.bulkTransfer(this.pipe, this.cdc.input, packet, timeoutMs);
      if (count === -1 && Date.now() - start >= timeoutMs) {
        // bulkTransfer can return -1 on both timeout and driver failure.
        // Immediate failures still surface as I/O errors.
        return 0;
      }
      if (count < 0 || count > packet.length) {
        throw new Error(`USB Bulk IN 端点 0x${this.cdc.input.address.toString(16)} 返回 ${count}。`);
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
      return Promise.reject(new Error('USB 直连已关闭。'));
    }
    return usbManager.bulkTransfer(this.pipe, this.cdc.output, buffer, timeoutMs);
  }

  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.received = new Uint8Array(0);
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
