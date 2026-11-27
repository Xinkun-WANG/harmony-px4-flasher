import { BusinessError } from '@kit.BasicServicesKit';
import { fileUri } from '@kit.CoreFileKit';
import { loadFirmware } from './Harmony';
import type { Firmware } from './Protocol';
import { projectFirmwareCandidates } from './Workflow';
import type { FirmwareTarget } from './Workflow';

export interface SelectedFirmware {
  filename: string;
  displayPath: string;
  firmware: Firmware;
}

export async function readSelectedFirmware(uri: string, project: boolean,
  target: FirmwareTarget): Promise<SelectedFirmware> {
  if (!project) {
    const filename = new fileUri.FileUri(uri).name;
    return { filename, displayPath: filename, firmware: await loadFirmware(uri, target.boardId) };
  }

  const candidates = projectFirmwareCandidates(uri, target);
  const prefix = uri.endsWith('/') ? uri.length : uri.length + 1;
  for (const candidate of candidates) {
    const relative = candidate.slice(prefix);
    try {
      const firmware = await loadFirmware(candidate, target.boardId);
      return { filename: `${target.buildName}.px4`, displayPath: relative, firmware };
    } catch (error) {
      const cause = error as BusinessError;
      if (cause.code === 13900002 || cause.code === 13900018) {
        continue;
      }
      const detail = cause.code ? `[${cause.code}] ${cause.message}` : cause.message;
      throw new Error(`无法读取 ${relative}。\n${detail}`);
    }
  }
  throw new Error(`目录内未找到 ${target.buildName}.px4。已检查 build/${target.buildName}/ 和目录根部。`);
}
