import { translate } from './I18n';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { MAX_PARAMETER_FILE_BYTES } from './ParameterFile';

export async function readParameterDocument(uri: string): Promise<string> {
  const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
  try {
    const size = (await fileIo.stat(file.fd)).size;
    if (size <= 0 || size > MAX_PARAMETER_FILE_BYTES) {
      throw new Error(translate('参数文件为空或超过 8 MiB。'));
    }
    const data = new Uint8Array(size);
    for (let offset = 0; offset < size;) {
      const chunk = new ArrayBuffer(Math.min(65536, size - offset));
      const count = await fileIo.read(file.fd, chunk);
      if (count <= 0 || count > chunk.byteLength) {
        throw new Error(translate('参数文件读取不完整。'));
      }
      data.set(new Uint8Array(chunk, 0, count), offset);
      offset += count;
    }
    if ((await fileIo.stat(file.fd)).size !== size) {
      throw new Error(translate('参数文件在读取期间发生变化，请重新选择。'));
    }
    return util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(data);
  } finally {
    await fileIo.close(file);
  }
}

export async function writeParameterDocument(uri: string, text: string): Promise<void> {
  const data = util.TextEncoder.create('utf-8').encodeInto(text);
  if (data.length > MAX_PARAMETER_FILE_BYTES) {
    throw new Error(translate('参数文件超过 8 MiB。'));
  }
  const file = await fileIo.open(uri, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
  try {
    for (let offset = 0; offset < data.length;) {
      const chunk = data.subarray(offset, offset + 65536);
      const buffer = chunk.buffer.slice(chunk.byteOffset, chunk.byteOffset + chunk.byteLength);
      const count = await fileIo.write(file.fd, buffer);
      if (count <= 0 || count > chunk.length) {
        throw new Error(translate('参数文件写入不完整。'));
      }
      offset += count;
    }
    await fileIo.fsync(file.fd);
    if ((await fileIo.stat(file.fd)).size !== data.length) {
      throw new Error(translate('参数文件保存后的大小与预期不符。'));
    }
  } finally {
    await fileIo.close(file);
  }
}
