import type { LogDownloadEvent } from './LogDownload';
import type { Px4LogFile } from './MavlinkFtp';
import type { UsbLogReadMode } from './UsbCdc';
import type { UiLanguage } from './I18n';

export enum UsbLogCommandKind {
  Connect,
  Start,
  Cancel,
}

export interface UsbLogOptions {
  name: string;
  bus: number;
  address: number;
  mode: UsbLogReadMode;
  language: UiLanguage;
  files: Px4LogFile[];
  uris: string[];
}

export interface UsbLogCommand {
  kind: UsbLogCommandKind;
  options?: UsbLogOptions;
}

export enum UsbLogReplyKind {
  Ready,
  Update,
  Finished,
}

export interface UsbLogReply {
  kind: UsbLogReplyKind;
  event?: LogDownloadEvent;
  error?: string;
}
