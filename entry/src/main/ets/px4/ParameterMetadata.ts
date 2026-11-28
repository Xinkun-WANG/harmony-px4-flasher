export interface Px4ParameterInfo {
  group: string;
  shortDescription: string;
  longDescription: string;
  units: string;
  rebootRequired: boolean;
}

export interface ParameterMetadataFile {
  path: string;
  crc?: number;
}

function text(value: unknown): string {
  return typeof value === 'string' ? value.trim() : '';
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
    throw new Error('PX4 组件元数据格式无效。');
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
    throw new Error('PX4 参数说明格式无效。');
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
    result.set(name, {
      group: text(fields.group),
      shortDescription: text(fields.shortDesc),
      longDescription: text(fields.longDesc),
      units: text(fields.units),
      rebootRequired: fields.rebootRequired === true,
    });
  }
  return result;
}

export function parameterGroup(info?: Px4ParameterInfo): string {
  return info?.group || '未分类';
}
