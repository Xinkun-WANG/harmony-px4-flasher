import { translate } from './I18n';
import { formatParameterValue, parseParameterInput, Px4ParameterType } from './MavlinkParameters';
import type { Px4Parameter } from './MavlinkParameters';

const AUTOPILOT_COMPONENT_ID = 1;
export const MAX_PARAMETER_FILE_BYTES = 8 * 1024 * 1024;

export interface ParameterChange {
  current: Px4Parameter;
  value: number;
}

export interface SkippedParameter {
  name: string;
  reason: string;
}

export interface ParameterImportPlan {
  sourceSystemId: number;
  changes: ParameterChange[];
  skipped: SkippedParameter[];
  unchanged: number;
}

export function exportParameterFile(systemId: number, parameters: readonly Px4Parameter[]): string {
  const lines = ['# PX4 onboard parameters', '# Vehicle-Id Component-Id Name Value Type'];
  for (const parameter of parameters) {
    let value = formatParameterValue(parameter.value, parameter.type);
    if (!Number.isFinite(parameter.value)) {
      value = Number.isNaN(parameter.value) ? 'nan' : parameter.value < 0 ? '-inf' : 'inf';
    }
    lines.push([systemId, AUTOPILOT_COMPONENT_ID, parameter.name, value, parameter.type].join('\t'));
  }
  return lines.join('\n') + '\n';
}

function parseFileValue(text: string, type: Px4ParameterType): number {
  if (type === Px4ParameterType.Float32) {
    switch (text.toLowerCase()) {
      case 'nan': return NaN;
      case 'inf':
      case '+inf':
      case 'infinity':
      case '+infinity': return Infinity;
      case '-inf':
      case '-infinity': return -Infinity;
    }
  }
  return parseParameterInput(text, type);
}

export function planParameterImport(text: string, parameters: readonly Px4Parameter[]): ParameterImportPlan {
  const currentByName = new Map(parameters.map(parameter => [parameter.name, parameter]));
  const seen = new Set<string>();
  const plan: ParameterImportPlan = { sourceSystemId: 0, changes: [], skipped: [], unchanged: 0 };
  const lines = text.split(/\r\n|\n|\r/);
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index].trim();
    if (!line || line.startsWith('#')) {
      continue;
    }
    const lineNumber = index + 1;
    const [system, component, name, textValue, textType, extra] = line.split(/\s+/);
    if (!textType || extra !== undefined || !/^\d{1,3}$/.test(system) || !/^\d{1,3}$/.test(component) ||
      !/^\d{1,3}$/.test(textType) || Number(system) < 1 || Number(system) > 255 ||
      Number(component) < 1 || Number(component) > 255 || Number(textType) < 1 || Number(textType) > 255) {
      throw new Error(translate('第 {0} 行不是有效的 QGC 参数记录。', lineNumber));
    }
    const systemId = Number(system);
    if (plan.sourceSystemId !== 0 && plan.sourceSystemId !== systemId) {
      throw new Error(translate('第 {0} 行的飞控 ID 与文件中的其他记录不同。', lineNumber));
    }
    plan.sourceSystemId = systemId;
    if (Number(component) !== AUTOPILOT_COMPONENT_ID) {
      plan.skipped.push({ name, reason: translate('属于组件 {0}', Number(component)) });
      continue;
    }
    if (!/^[A-Za-z0-9_]{1,16}$/.test(name)) {
      throw new Error(translate('第 {0} 行的 PX4 参数名无效。', lineNumber));
    }
    if (seen.has(name)) {
      throw new Error(translate('第 {0} 行重复定义了 {1}。', lineNumber, name));
    }
    seen.add(name);
    const current = currentByName.get(name);
    if (!current || Number(textType) !== current.type) {
      plan.skipped.push({ name, reason: current ? translate('类型与飞控不同') : translate('飞控没有此参数') });
      continue;
    }
    let value: number;
    try {
      value = parseFileValue(textValue, current.type);
    } catch (error) {
      throw new Error(translate('第 {0} 行 {1} · {2}', lineNumber, name, (error as Error).message));
    }
    if (value === current.value || Object.is(value, current.value)) {
      plan.unchanged++;
    } else if (!Number.isFinite(value)) {
      plan.skipped.push({ name, reason: translate('目标值为 NaN 或无穷大') });
    } else {
      plan.changes.push({ current, value });
    }
  }
  if (plan.sourceSystemId === 0) {
    throw new Error(translate('文件中没有参数记录。请选择 QGC 格式的文本参数文件。'));
  }
  return plan;
}
