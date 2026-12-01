import { translate } from './I18n';
import { HarmonyLogWriter } from './LogFile';
import type { Cancellation, MavlinkFtpClient, Px4LogFile } from './MavlinkFtp';
import type { UsbLogTransport } from './Harmony';

export enum LogDownloadEventKind {
  Status,
  Diagnostic,
  FileStarted,
  Progress,
  FileDone,
}

export interface LogDownloadEvent {
  kind: LogDownloadEventKind;
  message?: string;
  index?: number;
  bytes?: number;
}

export type LogDownloadReporter = (event: LogDownloadEvent) => void;

export async function downloadLogBatch(client: MavlinkFtpClient, usb: UsbLogTransport | undefined, files: Px4LogFile[],
  uris: string[], cancellation: Cancellation, report: LogDownloadReporter): Promise<void> {
  if (usb) {
    report({ kind: LogDownloadEventKind.Status, message: translate('正在检查飞控支持的日志传输方式…') });
    await client.prepareLogData(files, cancellation);
  }
  for (let index = 0; index < files.length; index++) {
    if (cancellation.cancelled) {
      throw new Error(translate('日志下载已取消。'));
    }
    const file = files[index];
    const uri = uris[index];
    const output = await HarmonyLogWriter.create(uri);
    const started = Date.now();
    let finished = false;
    let lastMark = -1;
    let lastUpdate = 0;
    const log = (message: string): void => report({ kind: LogDownloadEventKind.Diagnostic, message });
    usb?.takeStreamDiagnostics();
    report({ kind: LogDownloadEventKind.FileStarted, index });
    try {
      await client.download(file, output, (completed: number, total: number): void => {
        const mark = Math.floor(10 * completed / total);
        const now = Date.now();
        if (mark !== lastMark) {
          lastMark = mark;
          const percent = Math.floor(100 * completed / total);
          log(translate('Download {0}/{1} · {2}% · {3} / {4} 字节', index + 1, files.length, percent, completed.toLocaleString(), total.toLocaleString()));
        } else if (now - lastUpdate < 100) {
          return;
        }
        lastUpdate = now;
        report({ kind: LogDownloadEventKind.Progress, index, bytes: completed });
      }, cancellation);
      await output.finish(file.size);
      finished = true;
    } finally {
      if (usb) {
        log(usb.takeStreamDiagnostics());
      }
      if (!finished) {
        try {
          await output.close();
        } catch (error) {
          log(translate('关闭输出文件：{0}', (error as Error).message));
        }
      }
    }
    const seconds = Math.max((Date.now() - started) / 1000, 0.001);
    const speed = file.size / 1024 / seconds;
    log(translate('Download 完成 · {0} 秒 · {1} KiB/s · 文件尺寸校验通过', seconds.toFixed(1), speed.toFixed(1)));
    report({ kind: LogDownloadEventKind.FileDone, index, bytes: file.size });
  }
}
