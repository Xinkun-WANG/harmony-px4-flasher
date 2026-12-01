import { ENGLISH } from './English';

export enum UiLanguage {
  Chinese = 'zh',
  English = 'en',
}

export type TextArgument = string | number;

let currentLanguage = UiLanguage.Chinese;

export function setUiLanguage(language: UiLanguage): void {
  currentLanguage = language;
}

export function getUiLanguage(): UiLanguage {
  return currentLanguage;
}

export function translateFor(language: UiLanguage, source: string, ...args: TextArgument[]): string {
  const template = language === UiLanguage.English ? (ENGLISH[source] ?? source) : source;
  return args.length === 0 ? template :
    template.replace(/\{(\d+)\}/g, (placeholder: string, index: string): string => {
      const value = args[Number(index)];
      return value === undefined ? placeholder : value.toString();
    });
}

export function translate(source: string, ...args: TextArgument[]): string {
  return translateFor(currentLanguage, source, ...args);
}
