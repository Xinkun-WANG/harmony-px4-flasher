import { translate } from './I18n';
import { fileIo } from '@kit.CoreFileKit';
import type { LogSink } from './MavlinkFtp';

const WRITE_BUFFER_BYTES = 1024 * 1024;

export class HarmonyLogWriter implements LogSink {
  private file: fileIo.File;
  private random: fileIo.RandomAccessFile;
  private closed: boolean = false;
  private outputOffset: number = 0;
  private bufferStart: number = 0;
  private buffer: Uint8Array = new Uint8Array(WRITE_BUFFER_BYTES);
  private buffered: number = 0;

  private constructor(file: fileIo.File, random: fileIo.RandomAccessFile) {
    this.file = file;
    this.random = random;
  }

  static async create(uri: string): Promise<HarmonyLogWriter> {
    const mode = fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC;
    const file = await fileIo.open(uri, mode);
    try {
      const random = await fileIo.createRandomAccessFile(file, fileIo.OpenMode.READ_WRITE);
      return new HarmonyLogWriter(file, random);
    } catch (error) {
      await fileIo.close(file);
      throw error as Error;
    }
  }

  async write(offset: number, data: Uint8Array): Promise<void> {
    if (this.closed) {
      throw new Error(translate('日志输出文件已关闭。'));
    }
    if (offset < 0 || offset > 0xffffffff) {
      throw new Error(translate('日志输出偏移无效：{0}。', offset));
    }
    if (offset !== this.outputOffset) {
      await this.flush();
      this.outputOffset = offset;
    }
    if (this.buffered === 0) {
      this.bufferStart = offset;
    }
    let source = 0;
    while (source < data.length) {
      if (this.buffered === this.buffer.length) {
        await this.flush();
      }
      const count = Math.min(this.buffer.length - this.buffered, data.length - source);
      this.buffer.set(data.subarray(source, source + count), this.buffered);
      this.buffered += count;
      this.outputOffset += count;
      source += count;
    }
  }

  private async flush(): Promise<void> {
    if (this.buffered === 0) {
      return;
    }
    this.random.setFilePointer(this.bufferStart);
    let written = 0;
    while (written < this.buffered) {
      const chunk = new ArrayBuffer(this.buffered - written);
      new Uint8Array(chunk).set(this.buffer.subarray(written, this.buffered));
      const count = await this.random.write(chunk);
      if (count <= 0 || count > chunk.byteLength) {
        throw new Error(translate('日志文件写入不完整。'));
      }
      written += count;
    }
    this.buffered = 0;
    this.bufferStart = this.outputOffset;
  }

  async finish(expectedSize: number): Promise<void> {
    await this.flush();
    const size = (await fileIo.stat(this.file.fd)).size;
    await this.close();
    if (size !== expectedSize) {
      throw new Error(translate('日志文件尺寸不完整：预期 {0} 字节，实际 {1} 字节。', expectedSize, size));
    }
  }

  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    await this.flush();
    this.closed = true;
    this.random.close();
    try {
      await fileIo.close(this.file);
    } catch {
    }
  }
}
