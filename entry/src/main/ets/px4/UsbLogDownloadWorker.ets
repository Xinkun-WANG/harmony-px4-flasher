import { translate } from './I18n';
import { ErrorEvent, MessageEvents, worker } from '@kit.ArkTS';
import type { LogDownloadReporter } from './LogDownload';
import { UsbLogCommandKind, UsbLogReplyKind } from './UsbLogWorkerProtocol';
import type { UsbLogCommand, UsbLogOptions, UsbLogReply } from './UsbLogWorkerProtocol';

export class UsbLogDownloadWorker {
  private thread?: worker.ThreadWorker;
  private cancelled: boolean = false;

  run(options: UsbLogOptions, report: LogDownloadReporter): Promise<void> {
    let thread: worker.ThreadWorker;
    try {
      thread = new worker.ThreadWorker('entry/ets/workers/UsbLogWorker.ets');
    } catch (error) {
      return Promise.reject(new Error(translate('无法创建 USB 日志工作线程 · {0}', (error as Error).message)));
    }
    this.thread = thread;
    return new Promise<void>((resolve, reject) => {
      let stopping = false;
      let exitError: Error | undefined;
      let exitTimer: number | undefined;
      const stop = (error?: Error): void => {
        if (stopping) {
          return;
        }
        stopping = true;
        exitError = error;
        exitTimer = setTimeout((): void => {
          this.thread = undefined;
          reject(new Error(translate('USB 日志工作线程未能确认退出。')));
        }, 3000);
        try {
          thread.terminate();
        } catch {
          // The onexit notification may already be queued.
        }
      };
      thread.onexit = (): void => {
        if (exitTimer !== undefined) {
          clearTimeout(exitTimer);
        }
        this.thread = undefined;
        if (!stopping) {
          reject(new Error(translate('USB 日志工作线程提前退出。')));
        } else if (exitError) {
          reject(exitError);
        } else {
          resolve();
        }
      };
      thread.onerror = (event: ErrorEvent): void => {
        stop(new Error(translate('USB 日志工作线程出错：{0}', event.message)));
      };
      thread.onmessageerror = (): void => {
        stop(new Error(translate('无法读取 USB 日志工作线程的消息。')));
      };
      thread.onmessage = (message: MessageEvents): void => {
        const reply = message.data as UsbLogReply;
        if (reply.kind === UsbLogReplyKind.Ready && !stopping) {
          try {
            const command: UsbLogCommand = {
              kind: this.cancelled ? UsbLogCommandKind.Cancel : UsbLogCommandKind.Start,
            };
            thread.postMessage(command as Object);
          } catch (error) {
            stop(error as Error);
          }
        } else if (reply.kind === UsbLogReplyKind.Update && reply.event) {
          report(reply.event);
        } else if (reply.kind === UsbLogReplyKind.Finished) {
          const error = reply.error;
          stop(error === undefined ? undefined : new Error(error));
        }
      };
      try {
        const command: UsbLogCommand = { kind: UsbLogCommandKind.Connect, options };
        thread.postMessage(command as Object);
      } catch (error) {
        stop(new Error((error as Error).message));
      }
    });
  }

  cancel(): void {
    this.cancelled = true;
    try {
      const command: UsbLogCommand = { kind: UsbLogCommandKind.Cancel };
      this.thread?.postMessage(command as Object);
    } catch {
      // A concurrent completion can already have closed the Worker.
    }
  }
}
