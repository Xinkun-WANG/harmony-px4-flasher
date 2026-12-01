import { translate } from './I18n';
export interface Px4ParameterChoice {
  value: number;
  description: string;
}

export interface Px4ParameterInfo {
  group: string;
  shortDescription: string;
  longDescription: string;
  units: string;
  rebootRequired: boolean;
  values?: Px4ParameterChoice[];
  bitmask?: Px4ParameterChoice[];
}

export interface ParameterMetadataFile {
  path: string;
  crc?: number;
}

function text(value: unknown): string {
  return typeof value === 'string' ? value.trim() : '';
}

function parseChoices(entries: unknown, field: 'value' | 'index'): Px4ParameterChoice[] {
  const choices: Px4ParameterChoice[] = [];
  const seen = new Set<number>();
  if (!Array.isArray(entries)) {
    return choices;
  }
  for (const entry of entries as unknown[]) {
    if (!entry || typeof entry !== 'object') {
      continue;
    }
    const fields = entry as Record<string, unknown>;
    const value = fields[field];
    const description = text(fields.description);
    if (typeof value !== 'number' || !Number.isFinite(value) || !description || seen.has(value) ||
        (field === 'index' && (!Number.isInteger(value) || value < 0 || value > 31))) {
      continue;
    }
    choices.push({ value, description });
    seen.add(value);
  }
  return choices;
}

export function parameterChoiceIndex(choices: Px4ParameterChoice[], value: number, float32: boolean): number {
  return choices.findIndex(choice => Object.is(float32 ? Math.fround(choice.value) : choice.value, value));
}

export function parameterBitEnabled(value: number, index: number): boolean {
  return (value & (1 << index)) !== 0;
}

export function setParameterBit(value: number, index: number, enabled: boolean): number {
  const mask = 1 << index;
  return enabled ? value | mask : value & ~mask;
}

export function metadataFtpPath(uri: string): string | undefined {
  if (!uri.startsWith('mftp://')) {
    return undefined;
  }
  const path = uri.slice('mftp://'.length).replace(/^\/+/, '');
  if (!path || path.length > 200 || !/^[A-Za-z0-9_./-]+$/.test(path) ||
    path.split('/').some(segment => segment === '.' || segment === '..' || !segment)) {
    return undefined;
  }
  return `/${path}`;
}

export function parameterMetadataFile(json: string): ParameterMetadataFile | undefined {
  const root: unknown = JSON.parse(json);
  if (!root || typeof root !== 'object' || !('metadataTypes' in root) || !Array.isArray(root.metadataTypes)) {
    throw new Error(translate('PX4 组件元数据格式无效。'));
  }
  for (const entry of root.metadataTypes as unknown[]) {
    if (!entry || typeof entry !== 'object') {
      continue;
    }
    const fields = entry as Record<string, unknown>;
    if (fields.type !== 1) {
      continue;
    }
    const path = metadataFtpPath(text(fields.uri)) ?? metadataFtpPath(text(fields.uriFallback));
    if (path) {
      const crc = fields.fileCrc;
      return { path, crc: typeof crc === 'number' && Number.isInteger(crc) && crc >= 0 && crc <= 0xffffffff ? crc : undefined };
    }
  }
  return undefined;
}

export function parseParameterMetadata(json: string): Map<string, Px4ParameterInfo> {
  const root: unknown = JSON.parse(json);
  if (!root || typeof root !== 'object' || !('parameters' in root) || !Array.isArray(root.parameters)) {
    throw new Error(translate('PX4 参数说明格式无效。'));
  }
  const result = new Map<string, Px4ParameterInfo>();
  for (const entry of root.parameters as unknown[]) {
    if (!entry || typeof entry !== 'object') {
      continue;
    }
    const fields = entry as Record<string, unknown>;
    const name = text(fields.name);
    if (!name) {
      continue;
    }
    const info: Px4ParameterInfo = {
      group: text(fields.group),
      shortDescription: text(fields.shortDesc),
      longDescription: text(fields.longDesc),
      units: text(fields.units),
      rebootRequired: fields.rebootRequired === true,
    };
    const values = parseChoices(fields.values, 'value');
    const bitmask = parseChoices(fields.bitmask, 'index');
    if (values.length > 0) {
      info.values = values;
    }
    if (bitmask.length > 0) {
      info.bitmask = bitmask;
    }
    result.set(name, info);
  }
  return result;
}

export function parameterGroup(info?: Px4ParameterInfo): string {
  return info?.group || translate('未分类');
}
