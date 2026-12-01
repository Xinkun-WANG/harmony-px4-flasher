import { translate } from './I18n';
export const MAX_PACKAGE_BYTES = 12 * 1024 * 1024;
const MAX_FLASH_BYTES = 4 * 1024 * 1024;

export interface SerialTransport {
  read(buffer: Uint8Array, timeoutMs: number): Promise<number>;
  write(buffer: Uint8Array, timeoutMs: number): Promise<number>;
}

export interface BoardInfo {
  id: number;
  revision: number;
  protocol: number;
  flashSize: number;
}

export interface PackageInfo {
  magic: string;
  board_id: number;
  board_revision: number;
  image_size: number;
  image_maxsize: number;
  image: string;
  git_identity?: string;
  image_signed?: boolean;
  extf_image?: string;
}

export interface Firmware {
  metadata: PackageInfo;
  image: Uint8Array;
}

export function parsePackage(text: string, expectedBoardId?: number): PackageInfo {
  const info = JSON.parse(text) as PackageInfo;
  if (!info || info.magic !== 'PX4FWv1' ||
      !Number.isInteger(info.board_id) || info.board_id <= 0 || info.board_id > 0xffffffff ||
      !Number.isInteger(info.board_revision) || info.board_revision < 0 || info.board_revision > 0xffffffff ||
      !Number.isInteger(info.image_size) || !Number.isInteger(info.image_maxsize) ||
      info.image_size < 4 || info.image_size > info.image_maxsize ||
      info.image_maxsize > MAX_FLASH_BYTES || info.image_maxsize % 4 !== 0 ||
      typeof info.image !== 'string' || info.image.length === 0 ||
      (info.git_identity !== undefined && typeof info.git_identity !== 'string')) {
    throw new Error(translate('固件包格式无效，或板号、尺寸字段异常。'));
  }
  if (expectedBoardId !== undefined && info.board_id !== expectedBoardId) {
    throw new Error(translate('固件板号 {0} 与所选目标板号 {1} 不一致。请更换目标或固件文件。', info.board_id, expectedBoardId));
  }
  if ((info.image_signed !== undefined && info.image_signed !== false) || info.extf_image) {
    throw new Error(translate('此版本仅支持单镜像的未签名 PX4 固件。'));
  }
  return info;
}

export function makeFirmware(metadata: PackageInfo, image: Uint8Array): Firmware {
  if (image.length !== metadata.image_size ||
      (image[0] === 255 && image[1] === 255 && image[2] === 255 && image[3] === 255)) {
    throw new Error(translate('解压后的固件尺寸或首字无效。'));
  }
  const padded = new Uint8Array(Math.ceil(image.length / 4) * 4);
  padded.fill(255);
  padded.set(image);
  return { metadata, image: padded };
}

export function checkCompatibility(board: BoardInfo, firmware: Firmware): void {
  const info = firmware.metadata;
  if (board.id !== info.board_id ||
      (info.board_revision !== 0 && info.board_revision !== board.revision)) {
    throw new Error(translate('飞控板号或板卡修订号与固件不匹配。'));
  }
  if (firmware.image.length > board.flashSize || board.flashSize > info.image_maxsize) {
    throw new Error(translate('引导程序报告的 Flash 容量与固件不匹配。'));
  }
}

const crcTable = new Uint32Array(256);
for (let index = 0; index < crcTable.length; index++) {
  let entry = index;
  for (let bit = 0; bit < 8; bit++) {
    entry = (entry >>> 1) ^ ((entry & 1) ? 0xedb88320 : 0);
  }
  crcTable[index] = entry;
}

export function flashCrc(image: Uint8Array, flashSize: number): number {
  // PX4 uses a zero initial state and no final XOR, with erased bytes padded to Flash size.
  let crc = 0;
  for (let index = 0; index < image.length; index++) {
    crc = (crc >>> 8) ^ crcTable[(crc ^ image[index]) & 0xff];
  }
  for (let index = image.length; index < flashSize; index++) {
    crc = (crc >>> 8) ^ crcTable[(crc ^ 0xff) & 0xff];
  }
  return crc >>> 0;
}

const EOC = 0x20;
const GET_SYNC = 0x21;
const GET_DEVICE = 0x22;
const CHIP_ERASE = 0x23;
const PROG_MULTI = 0x27;
const GET_CRC = 0x29;
const REBOOT = 0x30;
const PROGRAM_BYTES = 252;

export enum FlashPhase {
  Erase,
  Program,
  Verify,
  Reboot,
}

export type Progress = (phase: FlashPhase, percent: number, bytes: number, verifiedCrc?: number) => void;
export type BoardObserver = (board: BoardInfo) => void;

export class Px4Bootloader {
  private transport: SerialTransport;

  constructor(transport: SerialTransport) {
    this.transport = transport;
  }

  async identify(): Promise<BoardInfo> {
    await this.exchange(Uint8Array.of(GET_SYNC, EOC), 0, 700);
    const protocol = await this.readInfo(1);
    if (protocol < 3 || protocol > 5) {
      throw new Error(translate('不支持引导协议版本 {0}（支持 3–5）。', protocol));
    }
    const id = await this.readInfo(2);
    const revision = await this.readInfo(3);
    const flashSize = await this.readInfo(4);
    if (flashSize < 4 || flashSize > MAX_FLASH_BYTES || flashSize % 4 !== 0) {
      throw new Error(translate('引导程序返回异常的 Flash 容量 {0}。', flashSize));
    }
    return { id, revision, protocol, flashSize };
  }

  async flash(firmware: Firmware, progress: Progress, onBoard?: BoardObserver): Promise<void> {
    const board = await this.identify();
    onBoard?.(board);
    checkCompatibility(board, firmware);
    const image = firmware.image;
    const expectedCrc = flashCrc(image, board.flashSize);

    progress(FlashPhase.Erase, 0, 0);
    await this.exchange(Uint8Array.of(CHIP_ERASE, EOC), 0, 30000);
    progress(FlashPhase.Erase, 100, 0);

    let lastPercent = -1;
    for (let offset = 0; offset < image.length; offset += PROGRAM_BYTES) {
      const length = Math.min(PROGRAM_BYTES, image.length - offset);
      const packet = new Uint8Array(length + 3);
      packet[0] = PROG_MULTI;
      packet[1] = length;
      packet.set(image.subarray(offset, offset + length), 2);
      packet[packet.length - 1] = EOC;
      await this.exchange(packet, 0, 1500);
      const percent = Math.floor(100 * (offset + length) / image.length);
      if (percent !== lastPercent) {
        progress(FlashPhase.Program, percent, offset + length);
        lastPercent = percent;
      }
    }

    progress(FlashPhase.Verify, 0, image.length);
    const checksum = await this.exchange(Uint8Array.of(GET_CRC, EOC), 4, 5000);
    const receivedCrc = new DataView(checksum.buffer).getUint32(0, true);
    if (receivedCrc !== expectedCrc) {
      throw new Error(translate('Flash CRC 校验失败。预期 0x{0}，读到 0x{1}。', expectedCrc.toString(16), receivedCrc.toString(16)));
    }

    progress(FlashPhase.Verify, 100, image.length, receivedCrc);
    progress(FlashPhase.Reboot, 0, image.length);
    try {
      await this.exchange(Uint8Array.of(REBOOT, EOC), 0, 2000);
    } catch (error) {
      throw new Error(translate('Flash CRC 已校验通过，但重启未确认。{0}', (error as Error).message));
    }
    progress(FlashPhase.Reboot, 100, image.length);
  }

  private async readInfo(field: number): Promise<number> {
    const data = await this.exchange(Uint8Array.of(GET_DEVICE, field, EOC), 4, 1200);
    return new DataView(data.buffer).getUint32(0, true);
  }

  private async exchange(command: Uint8Array, length: number, timeoutMs: number): Promise<Uint8Array> {
    await writeAll(this.transport, command);
    const result = new Uint8Array(length + 2);
    const deadline = Date.now() + timeoutMs;
    let offset = 0;

    while (offset < result.length) {
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        throw new Error(translate('引导程序响应超时（命令 0x{0}）。', command[0].toString(16)));
      }
      // Use a fresh buffer. Some native APIs write starting at the ArrayBuffer base.
      const chunk = new Uint8Array(result.length - offset);
      const count = await this.transport.read(chunk, Math.min(remaining, 500));
      if (count < 0 || count > chunk.length) {
        throw new Error(translate('串口返回无效的读取长度 {0}。', count));
      }
      result.set(chunk.subarray(0, count), offset);
      offset += count;
    }

    const status = result[length + 1];
    if (result[length] !== 0x12 || status !== 0x10) {
      throw new Error(translate('引导程序未确认命令 0x{0}（响应 0x{1}）。', command[0].toString(16), status.toString(16)));
    }
    return result;
  }
}

export async function writeAll(transport: SerialTransport, packet: Uint8Array): Promise<void> {
  const deadline = Date.now() + 2000;
  let offset = 0;
  while (offset < packet.length) {
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      throw new Error(translate('串口写入超时。'));
    }
    const length = packet.length - offset;
    const count = await transport.write(packet.slice(offset), remaining);
    if (count <= 0 || count > length) {
      throw new Error(translate('串口未完成写入。'));
    }
    offset += count;
  }
}
