export interface FirmwareTarget {
  buildName: string;
  label: string;
  boardId: number;
}

export const FIRMWARE_TARGETS: FirmwareTarget[] = [
  { buildName: 'px4_fmu-v6x_default', label: 'Pixhawk FMUv6X (v6x)', boardId: 53 },
  { buildName: 'px4_fmu-v6c_default', label: 'Pixhawk FMUv6C (v6c)', boardId: 56 },
  { buildName: 'px4_fmu-v6_default', label: 'PX4 FMUv6 (v6)', boardId: 52 },
  { buildName: 'px4_fmu-v5x_default', label: 'Pixhawk FMUv5X (v5x)', boardId: 51 },
  { buildName: 'px4_fmu-v5_default', label: 'Pixhawk FMUv5 (v5)', boardId: 50 },
  { buildName: 'px4_fmu-v4pro_default', label: 'Pixhawk FMUv4 Pro (v4pro)', boardId: 13 },
  { buildName: 'px4_fmu-v4_default', label: 'Pixhawk FMUv4 (v4)', boardId: 11 },
  { buildName: 'px4_fmu-v3_default', label: 'PX4 FMUv3 (v3)', boardId: 9 },
  { buildName: 'px4_fmu-v2_default', label: 'PX4 FMUv2 (v2)', boardId: 9 },
];

export const FLASH_CONNECT_RETRY_MS = 5000;

function delay(milliseconds: number): Promise<void> {
  return new Promise<void>(resolve => setTimeout(resolve, milliseconds));
}

export async function retryFor<T>(timeoutMs: number, intervalMs: number,
  attempt: () => Promise<T>, onRetry: (error: Error) => void,
  now: () => number = Date.now,
  wait: (milliseconds: number) => Promise<void> = delay): Promise<T> {
  const deadline = now() + timeoutMs;
  while (true) {
    try {
      return await attempt();
    } catch (error) {
      const remaining = deadline - now();
      if (remaining <= 0) {
        throw error as Error;
      }
      onRetry(error as Error);
      await wait(Math.min(intervalMs, remaining));
    }
  }
}

export function projectFirmwareCandidates(directoryUri: string, target: FirmwareTarget): string[] {
  const name = `${target.buildName}.px4`;
  const base = directoryUri.endsWith('/') ? directoryUri.slice(0, -1) : directoryUri;
  return [`${base}/build/${target.buildName}/${name}`, `${base}/${name}`];
}

export interface Px4UsbInfo {
  busNum: number;
  devAddress: number;
  serial: string;
  productName: string;
}

export interface Px4UsbDevice extends Px4UsbInfo {
  vendorId: number;
  productId: number;
}

interface UsbId {
  vendorId: number;
  productId: number;
}

const PX4_USB_IDS: UsbId[] = [
  { vendorId: 0x26AC, productId: 0x0010 },
  { vendorId: 0x26AC, productId: 0x0011 },
  { vendorId: 0x26AC, productId: 0x0032 },
  { vendorId: 0x3185, productId: 0x0035 },
  { vendorId: 0x3162, productId: 0x004B },
];
const PX4_NAMED_USB_VENDORS: number[] = [0x26AC, 0x3185, 0x3162];

export function isSupportedPx4UsbId(vendorId?: number, productId?: number): boolean {
  return vendorId !== undefined && productId !== undefined &&
    PX4_USB_IDS.some(id => id.vendorId === vendorId && id.productId === productId);
}

export function isSupportedPx4Usb(device: Px4UsbDevice): boolean {
  if (isSupportedPx4UsbId(device.vendorId, device.productId)) {
    return true;
  }
  return PX4_NAMED_USB_VENDORS.includes(device.vendorId) &&
    (isUsbFirmware(device) || isUsbBootloader(device));
}

export function isUsbBootloader(device: Px4UsbInfo): boolean {
  return device.productName.toUpperCase().startsWith('PX4 BL ');
}

export function isUsbFirmware(device: Px4UsbInfo): boolean {
  return device.productName.toUpperCase().startsWith('PX4 FMU ');
}

export function reconnectedUsb<T extends Px4UsbInfo>(previous: Px4UsbInfo, devices: T[],
  bootloader: boolean): T | undefined {
  const matches = devices.filter(device => device.busNum === previous.busNum &&
    device.devAddress !== previous.devAddress &&
    (bootloader ? isUsbBootloader(device) : isUsbFirmware(device)));
  if (previous.serial && previous.serial !== '0') {
    const matchingSerial = matches.filter(device => device.serial === previous.serial);
    if (matchingSerial.length > 0) {
      return matchingSerial.length === 1 ? matchingSerial[0] : undefined;
    }
  }
  if (devices.length === 1 && matches.length === 1 &&
      (!previous.serial || previous.serial === '0' || !matches[0].serial || matches[0].serial === '0')) {
    return matches[0];
  }
  return undefined;
}
