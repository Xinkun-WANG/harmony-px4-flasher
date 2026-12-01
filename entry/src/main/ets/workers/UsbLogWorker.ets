import { setUiLanguage, translate } from '../px4/I18n';
import { MessageEvents, worker } from '@kit.ArkTS';
import { downloadLogBatch, LogDownloadEventKind } from '../px4/LogDownload';
import type { LogDownloadEvent } from '../px4/LogDownload';
import { MavlinkFtpClient } from '../px4/MavlinkFtp';
import type { Cancellation } from '../px4/MavlinkFtp';
import type { UsbLogTransport } from '../px4/Harmony';
import { NativeUsbCdc } from '../px4/NativeUsbCdc';
import { findPx4Devices, UsbCdc, UsbLogReadMode } from '../px4/UsbCdc';
import { UsbLogCommandKind, UsbLogReplyKind } from '../px4/UsbLogWorkerProtocol';
import type { UsbLogCommand, UsbLogOptions, UsbLogReply } from '../px4/UsbLogWorkerProtocol';

const port = worker.workerPort;
const cancellation: Cancellation = { cancelled: false };
let startBatch: (() => void) | undefined;

function reply(message: UsbLogReply): void {
  port.postMessage(message as Object);
}

function report(event: LogDownloadEvent): void {
  reply({ kind: UsbLogReplyKind.Update, event });
}

async function run(options: UsbLogOptions): Promise<void> {
  setUiLanguage(options.language);
  let usb: UsbLogTransport | undefined;
  let failure: string | undefined;
  try {
    if (cancellation.cancelled) {
      throw new Error(translate('日志下载已取消。'));
    }
    const device = findPx4Devices().find(candidate => candidate.name === options.name &&
      candidate.busNum === options.bus && candidate.devAddress === options.address);
    if (!device) {
      throw new Error(translate('所选飞控已断开或重新枚举。'));
    }
    const native = options.mode === UsbLogReadMode.Native;
    if (native) {
      usb = await NativeUsbCdc.connect(device);
    } else {
      const cdc = await UsbCdc.connect(device);
      usb = cdc;
      cdc.startStreaming(options.mode);
    }
    const client = new MavlinkFtpClient(usb, (message: string): void => {
      report({ kind: LogDownloadEventKind.Diagnostic, message: `FTP · ${message}` });
    }, native ? 16 * 1024 : 1024, false);
    await client.initialize();
    if (native && !cancellation.cancelled) {
      report({ kind: LogDownloadEventKind.Status, message: translate('正在验证原生 USB 收发…') });
      try {
        await client.prepareDownload(cancellation);
      } catch (error) {
        throw new Error(translate('原生 USB 收发验证失败 · {0}', (error as Error).message));
      }
      report({ kind: LogDownloadEventKind.Diagnostic, message: translate('USB · 原生收发验证通过') });
    }
    if (!cancellation.cancelled) {
      await new Promise<void>(resolve => {
        startBatch = resolve;
        reply({ kind: UsbLogReplyKind.Ready });
      });
    }
    if (cancellation.cancelled) {
      throw new Error(translate('日志下载已取消。'));
    }
    await downloadLogBatch(client, usb, options.files, options.uris, cancellation, report);
  } catch (error) {
    failure = (error as Error).message;
  } finally {
    try {
      await usb?.close();
    } catch (error) {
      failure = failure ?? (error as Error).message;
    }
    reply({ kind: UsbLogReplyKind.Finished, error: failure });
  }
}

port.onmessage = (event: MessageEvents): void => {
  const message = event.data as UsbLogCommand;
  if (message.kind === UsbLogCommandKind.Connect && message.options) {
    void run(message.options);
  }
  if (message.kind === UsbLogCommandKind.Cancel) {
    cancellation.cancelled = true;
  }
  if (message.kind === UsbLogCommandKind.Start || message.kind === UsbLogCommandKind.Cancel) {
    const start = startBatch;
    startBatch = undefined;
    start?.();
  }
};
