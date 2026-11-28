import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError, pasteboard, serial, serialManager, usbManager } from '@kit.BasicServicesKit';
import { fileUri, picker } from '@kit.CoreFileKit';
import nativeUsb from 'libpx4_usb.so';
import { HarmonySerial, SystemSerial } from '../px4/Harmony';
import type { HarmonyTransport } from '../px4/Harmony';
import { findPx4Devices, UsbCdc, UsbLogReadMode, usbLogReadModeLabel } from '../px4/UsbCdc';
import { requestBootloader } from '../px4/Mavlink';
import { FlashPhase, Px4Bootloader } from '../px4/Protocol';
import type { BoardInfo } from '../px4/Protocol';
import { readSelectedFirmware } from '../px4/ProjectFirmware';
import type { SelectedFirmware } from '../px4/ProjectFirmware';
import { logStartTime, MavlinkFtpClient } from '../px4/MavlinkFtp';
import type { Cancellation, Px4LogFile } from '../px4/MavlinkFtp';
import { formatParameterValue, MavlinkParameterClient, parseParameterInput, Px4ParameterType } from '../px4/MavlinkParameters';
import type { Px4Parameter } from '../px4/MavlinkParameters';
import { parameterGroup, parseParameterMetadata } from '../px4/ParameterMetadata';
import type { Px4ParameterInfo } from '../px4/ParameterMetadata';
import { NativeUsbCdc } from '../px4/NativeUsbCdc';
import { downloadLogBatch, LogDownloadEventKind } from '../px4/LogDownload';
import type { LogDownloadEvent } from '../px4/LogDownload';
import { UsbLogDownloadWorker } from '../px4/UsbLogDownloadWorker';
import { FLASH_CONNECT_RETRY_MS, FIRMWARE_TARGETS, isSupportedPx4UsbId, isUsbBootloader, isUsbFirmware, reconnectedUsb, retryFor } from '../px4/Workflow';

const CANVAS = '#EDF3F6';
const SURFACE = '#FFFFFF';
const INK = '#163247';
const MUTED = '#526675';
const LINE = '#DCE6EB';
const ACCENT = '#086C60';
const SELECTED = '#E6F4EF';
const DANGER = '#A83131';

interface PortOption {
  key: string;
  label: string;
  legacyId?: number;
  systemPort?: serial.SerialPort;
  usbDevice?: Readonly<usbManager.USBDevice>;
}

class ParameterRows implements IDataSource {
  private items: Px4Parameter[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): Px4Parameter {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners = this.listeners.filter(item => item !== listener);
  }

  replace(items: Px4Parameter[]): void {
    this.items = items;
    this.listeners.forEach(listener => { listener.onDataReloaded(); });
  }
}

@Entry
@Component
struct Index {
  @State sourceUri: string = '';
  @State sourceName: string = '';
  @State projectSource: boolean = false;
  @State targetIndex: number = 0;
  @State firmwarePath: string = '';
  @State firmwareDetail: string = '';
  @State ports: PortOption[] = [];
  @State manualPortKey: string = '';
  @State showPorts: boolean = false;
  @State status: string = '选择项目目录或 .px4 文件。';
  @State error: boolean = false;
  @State busy: boolean = false;
  @State progress: number = 0;
  @State logText: string = '';
  @State logTitle: string = '烧录日志';
  @State px4Logs: Px4LogFile[] = [];
  @State logListPort: PortOption | undefined = undefined;
  @State selectedLogPaths: string[] = [];
  @State downloadingLog: boolean = false;
  @State usbLogReadMode: UsbLogReadMode = UsbLogReadMode.Native;
  @State downloadedLogUri: string = '';
  @State showLogDetails: boolean = false;
  @State parameterQuery: string = '';
  @State parameterInput: string = '';
  @State parameterCount: number = 0;
  @State visibleParameterCount: number = 0;
  @State parameterDeviceLabel: string = '';
  @State parameterPortKey: string = '';
  @State parameterGroupChoice: string = '';
  @State parameterGroups: string[] = [];
  @State parameterMetadataCount: number = 0;
  @State parameterMetadataSource: string = '';
  @State parameterMetadataReport: string = '';
  @State showParameterMetadataReport: boolean = false;
  @State parameterPageWidth: number = 0;
  @State selectedParameter: Px4Parameter | undefined = undefined;
  @State selectedParameterInfo: Px4ParameterInfo | undefined = undefined;
  @State parameterEditError: string = '';

  private session?: HarmonyTransport;
  private portScanDetail: string = '';
  private bytesToWrite: number = 0;
  private lastProgramMark: number = -1;
  private disposed: boolean = false;
  private logCancellation: Cancellation = { cancelled: false };
  private logWorker?: UsbLogDownloadWorker;
  private logScroller: Scroller = new Scroller();
  private parameterRows: ParameterRows = new ParameterRows();
  private parameters: Px4Parameter[] = [];
  private parameterMetadata: Map<string, Px4ParameterInfo> = new Map();
  private parameterSystemId: number = 0;
  private parameterDialogId: number | undefined;

  aboutToAppear(): void {
    this.disposed = false;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.logCancellation.cancelled = true;
    this.logWorker?.cancel();
    void this.closeSession();
  }

  private errorDetail(error: Error): string {
    const code = (error as BusinessError).code;
    return code ? `[${code}] ${error.message}` : error.message;
  }

  private log(line: string): void {
    this.logText = this.logText ? `${this.logText}\n${line}` : line;
    setTimeout(() => {
      if (!this.disposed) {
        this.logScroller.scrollEdge(Edge.Bottom);
      }
    }, 40);
  }

  private setStatus(status: string): void {
    this.error = false;
    this.status = status;
  }

  private setFailure(error: Error): void {
    this.status = this.errorDetail(error);
    this.error = true;
    this.log(`错误 · ${this.status}`);
  }

  private async copyDiagnostics(): Promise<void> {
    const lines: string[] = [this.status];
    if (this.sourceName) {
      lines.push(`来源：${this.sourceName}`);
    }
    if (this.firmwarePath) {
      lines.push(`固件：${this.firmwarePath} · ${this.firmwareDetail}`);
    }
    if (this.downloadedLogUri) {
      lines.push(`日志文件：${this.downloadedLogUri}`);
    }
    if (this.portScanDetail) {
      lines.push(this.portScanDetail);
    }
    if (this.logText) {
      lines.push(this.logText);
    }
    await this.copyDiagnosticText(lines.join('\n'));
  }

  private async copyDiagnosticText(text: string): Promise<void> {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: '已复制诊断信息' });
    } catch {
      this.getUIContext().getPromptAction().showToast({ message: '复制失败，请选中日志文字后重试' });
    }
  }

  private async pickSource(project: boolean): Promise<void> {
    this.busy = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      if (project) {
        options.selectMode = picker.DocumentSelectMode.FOLDER;
      } else {
        options.fileSuffixFilters = ['PX4 固件|.px4'];
      }
      const uris = await new picker.DocumentViewPicker(context).select(options);
      if (uris.length === 0) {
        return;
      }
      this.sourceUri = uris[0];
      this.sourceName = new fileUri.FileUri(uris[0]).name || '所选目录';
      this.projectSource = project;
      this.progress = 0;
      this.logText = '';
      this.firmwarePath = '';
      this.firmwareDetail = '';
      await this.loadSource();
      this.setStatus('固件已就绪。连接飞控后点击开始烧录。');
    } catch (error) {
      this.setFailure(error as Error);
    } finally {
      this.busy = false;
    }
  }

  private async changeTarget(index: number): Promise<void> {
    if (index === this.targetIndex) {
      return;
    }
    this.targetIndex = index;
    this.busy = true;
    this.firmwarePath = '';
    this.firmwareDetail = '';
    try {
      if (this.sourceUri) {
        await this.loadSource();
        this.setStatus('固件已就绪。');
      }
    } catch (error) {
      this.setFailure(error as Error);
    } finally {
      this.busy = false;
    }
  }

  private async loadSource(): Promise<SelectedFirmware> {
    const selection = await readSelectedFirmware(this.sourceUri, this.projectSource, FIRMWARE_TARGETS[this.targetIndex]);
    const meta = selection.firmware.metadata;
    this.firmwarePath = selection.displayPath;
    this.firmwareDetail = `板号 ${meta.board_id} · ${meta.image_size.toLocaleString()} 字节 · ${meta.git_identity ?? '无构建标识'}`;
    return selection;
  }

  private usbOption(device: Readonly<usbManager.USBDevice>): PortOption {
    const product = device.productName || 'PX4 飞控';
    const vendorId = device.vendorId.toString(16).padStart(4, '0').toUpperCase();
    const productId = device.productId.toString(16).padStart(4, '0').toUpperCase();
    return {
      key: `usb:${device.busNum}:${device.devAddress}:${device.name}`,
      label: `${product}（USB 直连 · ${vendorId}:${productId} · ${device.busNum}/${device.devAddress}）`,
      usbDevice: device,
    };
  }

  private async scanPorts(): Promise<void> {
    const options: PortOption[] = [];
    const scan: string[] = [];
    try {
      const devices = findPx4Devices();
      for (const device of devices) {
        options.push(this.usbOption(device));
      }
      scan.push(`PX4 USB 直连：${devices.length} 个`);
    } catch (error) {
      scan.push(`USB 直连枚举：${this.errorDetail(error as Error)}`);
    }
    try {
      const systemPorts = await serial.getSerialPortList();
      let count = 0;
      for (const port of systemPorts) {
        const info = port.portInfo;
        if (info.vendorId !== undefined || info.portName.includes('ttyACM')) {
          options.push({ key: `system:${info.portName}`, label: `${info.portName}（系统串口）`, systemPort: port });
          count++;
        }
      }
      scan.push(`系统 USB 串口：${count} 个`);
    } catch (error) {
      scan.push(`系统串口枚举：${this.errorDetail(error as Error)}`);
    }
    try {
      const legacyPorts = serialManager.getPortList();
      for (const port of legacyPorts) {
        options.push({
          key: `legacy:${port.deviceName}:${port.portId}`,
          label: `${port.deviceName}（旧版 USB 串口 · ${port.portId}）`,
          legacyId: port.portId,
        });
      }
      scan.push(`旧版 USB 串口：${legacyPorts.length} 个`);
    } catch (error) {
      scan.push(`旧版 USB 串口枚举：${this.errorDetail(error as Error)}`);
    }
    this.portScanDetail = scan.join('\n');
    this.ports = options;
  }

  private async refreshPorts(): Promise<void> {
    this.busy = true;
    try {
      await this.scanPorts();
    } finally {
      this.busy = false;
    }
  }

  private pickPort(previousKey: string): PortOption {
    if (previousKey) {
      const selected = this.ports.find(port => port.key === previousKey);
      if (!selected) {
        throw new Error('手动选择的端口已断开。请刷新并重新选择，或切回自动连接。');
      }
      return selected;
    }

    const usb = this.ports.filter(port => port.usbDevice !== undefined);
    if (usb.length === 1) {
      return usb[0];
    }
    if (usb.length > 1) {
      throw new Error('找到多块 PX4 飞控。请拔掉其他飞控，或在连接设置中指定端口。');
    }
    const matching = this.ports.filter(port =>
      isSupportedPx4UsbId(port.systemPort?.portInfo.vendorId, port.systemPort?.portInfo.productId));
    if (matching.length === 1) {
      return matching[0];
    }
    throw new Error('未找到唯一可自动匹配的 PX4 飞控。请检查 USB 数据线，或在连接设置中指定端口。');
  }

  private async openPort(port: PortOption, nativeUsb: boolean = false): Promise<HarmonyTransport> {
    if (port.usbDevice) {
      return nativeUsb ? NativeUsbCdc.connect(port.usbDevice) : UsbCdc.connect(port.usbDevice);
    }
    if (port.systemPort) {
      return SystemSerial.connect(port.systemPort);
    }
    if (port.legacyId !== undefined) {
      return HarmonySerial.connect(port.legacyId);
    }
    throw new Error('所选端口已失效。');
  }

  private async closeSession(): Promise<void> {
    const session = this.session;
    this.session = undefined;
    await session?.close();
  }

  private async connectPort(port: PortOption, nativeUsb: boolean = false): Promise<HarmonyTransport> {
    const session = await this.openPort(port, nativeUsb);
    if (this.disposed) {
      await session.close();
      throw new Error('应用窗口已关闭。');
    }
    this.session = session;
    return session;
  }

  private async waitForUsb(previous: Readonly<usbManager.USBDevice>, bootloader: boolean,
    timeout: number): Promise<Readonly<usbManager.USBDevice> | undefined> {
    const deadline = Date.now() + timeout;
    while (Date.now() < deadline && !this.disposed) {
      const device = reconnectedUsb(previous, findPx4Devices(), bootloader);
      if (device) {
        return device;
      }
      await new Promise<void>(resolve => setTimeout(resolve, 250));
    }
    return undefined;
  }

  private async connectBootloader(port: PortOption): Promise<PortOption> {
    const usb = port.usbDevice;
    if (!usb || isUsbBootloader(usb) || !isUsbFirmware(usb)) {
      await this.connectPort(port);
      return port;
    }

    this.setStatus('正在请求飞控进入引导程序…');
    this.log('检测到 PX4 正在运行，等待 MAVLink 心跳。');
    const session = await this.connectPort(port);
    try {
      await requestBootloader(session);
    } finally {
      await this.closeSession();
    }

    this.setStatus('等待飞控以引导程序模式重新连接…');
    this.log('已发送引导程序重启请求，等待 USB 重新枚举。');
    const reconnected = await this.waitForUsb(usb, true, 12000);
    if (!reconnected) {
      throw new Error('未找到重新枚举的引导程序。请检查 USB 连接，刷新后再试。');
    }
    const next = this.usbOption(reconnected);
    this.log(`已找到 ${next.label}`);
    await this.connectPort(next);
    return next;
  }

  private logBoard(board: BoardInfo): void {
    const used = (100 * this.bytesToWrite / board.flashSize).toFixed(1);
    this.log(`Found board ${board.id} · 修订 ${board.revision} · Bootloader ${board.protocol}`);
    this.log(`Flash：${board.flashSize.toLocaleString()} 字节 · 镜像写入 ${this.bytesToWrite.toLocaleString()} 字节（${used}%）`);
  }

  private logProgress(phase: FlashPhase, percent: number, bytes: number, crc?: number): void {
    if (phase === FlashPhase.Erase) {
      this.setStatus(percent === 0 ? '正在擦除 Flash…' : 'Flash 擦除完成。');
      this.log(`Erase   ${percent}%`);
    } else if (phase === FlashPhase.Program) {
      this.progress = percent;
      this.setStatus(`正在写入固件 · ${percent}%`);
      const mark = Math.floor(percent / 10);
      if (mark !== this.lastProgramMark) {
        this.lastProgramMark = mark;
        this.log(`Program ${percent}% · ${bytes.toLocaleString()} / ${this.bytesToWrite.toLocaleString()} 字节`);
      }
    } else if (phase === FlashPhase.Verify) {
      this.setStatus(percent === 0 ? '正在校验 Flash CRC…' : 'Flash CRC 校验通过。');
      this.log(crc === undefined ? `Verify  ${percent}%` :
        `Verify  ${percent}% · CRC 0x${crc.toString(16).padStart(8, '0')}`);
    } else {
      this.setStatus(percent === 0 ? '正在重启飞控…' : '飞控已确认重启命令。');
      this.log(percent === 0 ? 'Rebooting…' : 'Reboot  已确认');
    }
  }

  private async flash(): Promise<void> {
    if (!this.sourceUri || this.busy) {
      return;
    }
    this.busy = true;
    let phase = '读取固件';
    try {
      const selected = await this.loadSource();
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: '确认烧录',
        message: `将擦除匹配飞控的应用固件区，并写入 ${selected.filename}。请断开飞行电池，只用 USB 供电。`,
        buttons: [
          { text: '取消', color: '#475569' },
          { text: '开始烧录', color: ACCENT },
        ],
      });
      if (result.index !== 1) {
        return;
      }

      const start = Date.now();
      this.progress = 0;
      this.logTitle = '烧录日志';
      this.logText = '';
      this.lastProgramMark = -1;
      this.bytesToWrite = selected.firmware.image.length;
      this.log(`Firmware：${this.sourceName} · ${selected.displayPath}`);
      this.log(this.firmwareDetail);
      let loggedPortKey = '';
      const connected = await retryFor(FLASH_CONNECT_RETRY_MS, 250, async (): Promise<PortOption> => {
        try {
          phase = '查找飞控';
          this.setStatus('正在查找匹配的飞控…');
          await this.scanPorts();
          const port = this.pickPort(this.manualPortKey);
          if (port.key !== loggedPortKey) {
            this.log(`Port：${port.label}`);
            loggedPortKey = port.key;
          }

          phase = '连接引导程序';
          return await this.connectBootloader(port);
        } catch (error) {
          await this.closeSession();
          throw error as Error;
        }
      }, (error: Error): void => {
        if (this.disposed) {
          throw error;
        }
        this.setStatus('连接未成功，将在 5 秒重试窗口内继续尝试…');
        this.log(`连接重试 · ${this.errorDetail(error)}`);
      });
      const session = this.session;
      if (!session) {
        throw new Error('引导程序连接已关闭。');
      }
      phase = '烧录固件';
      this.setStatus('正在读取板号和 Flash 容量…');
      await new Px4Bootloader(session).flash(selected.firmware,
        (stage: FlashPhase, percent: number, bytes: number, crc?: number): void => {
          this.logProgress(stage, percent, bytes, crc);
        }, (board: BoardInfo): void => {
          this.logBoard(board);
        });
      await this.closeSession();

      if (connected.usbDevice) {
        this.setStatus('校验通过，等待飞控重新连接…');
        try {
          const running = await this.waitForUsb(connected.usbDevice, false, 6000);
          this.log(running ? `重连：${this.usbOption(running).label}` : '等待结束，暂未检测到重启后的 USB 设备。');
        } catch (error) {
          this.log(`重连检查：${this.errorDetail(error as Error)}`);
        }
      }

      this.setStatus('烧录完成，CRC 校验通过，飞控已确认重启命令。');
      this.log(`Upload 完成 · ${((Date.now() - start) / 1000).toFixed(1)} 秒`);
    } catch (error) {
      this.setFailure(new Error(`${phase}失败。\n${this.errorDetail(error as Error)}`));
    } finally {
      await this.closeSession();
      this.busy = false;
    }
  }

  private manualPort(): PortOption | undefined {
    return this.ports.find(port => port.key === this.manualPortKey);
  }

  private async requestManualBootloader(): Promise<void> {
    this.busy = true;
    try {
      await this.scanPorts();
      const port = this.pickPort(this.manualPortKey);
      this.setStatus('等待 PX4 心跳，准备请求进入引导程序…');
      const session = await this.connectPort(port);
      await requestBootloader(session);
      this.setStatus('已发送进入引导程序的请求。设备重新连接后，刷新并选择新端口。');
      this.log(`Port：${port.label} · 已发送引导程序重启请求`);
    } catch (error) {
      this.setFailure(error as Error);
    } finally {
      await this.closeSession();
      this.busy = false;
    }
  }

  private async selectMavlinkPort(): Promise<PortOption> {
    await this.scanPorts();
    const port = this.pickPort(this.manualPortKey);
    if (port.usbDevice && isUsbBootloader(port.usbDevice)) {
      throw new Error('飞控当前处于引导程序。请先重启进入 PX4 运行态。');
    }
    this.log(`Port：${port.label}`);
    return port;
  }

  private async connectLogClient(port: PortOption): Promise<MavlinkFtpClient> {
    this.setStatus('正在等待 PX4 MAVLink 心跳…');
    const session = await this.connectPort(port);
    if (session instanceof UsbCdc) {
      this.log(`USB 接收模式 · ${usbLogReadModeLabel(UsbLogReadMode.Bulk)}`);
      session.startStreaming();
    }
    const client = new MavlinkFtpClient(session, (message: string): void => {
      this.log(`FTP · ${message}`);
    });
    await client.initialize();
    return client;
  }

  private async refreshLogs(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.progress = 0;
    this.logTitle = '日志下载';
    this.logText = '';
    this.downloadedLogUri = '';
    this.px4Logs = [];
    this.logListPort = undefined;
    this.selectedLogPaths = [];
    this.logCancellation = { cancelled: false };
    try {
      const port = await this.selectMavlinkPort();
      const client = await this.connectLogClient(port);
      this.setStatus('正在读取 SD 卡日志目录…');
      this.px4Logs = await client.listLogFiles();
      this.logListPort = port;
      this.setStatus(this.px4Logs.length > 0 ?
        `发现 ${this.px4Logs.length} 个 ULog 日志。请勾选一个或多个日志。` :
        '未发现 ULog 日志。请确认 SD 卡已安装，并且飞行日志已经正常关闭。');
      this.log(`Logs：${this.px4Logs.length} 个`);
    } catch (error) {
      this.setFailure(new Error(`日志浏览失败。\n${this.errorDetail(error as Error)}`));
    } finally {
      await this.closeSession();
      this.busy = false;
    }
  }

  private async eraseAllLogs(): Promise<void> {
    const listedPort = this.logListPort;
    if (this.busy || !listedPort) {
      return;
    }
    this.busy = true;
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: '清空全部日志？',
        message: `将永久删除 ${listedPort.label} 的 SD 卡飞行日志，包括未勾选的日志。此操作无法撤销。`,
        buttons: [
          { text: '取消', color: '#475569' },
          { text: '清空全部', color: '#B91C1C' },
        ],
      });
      if (result.index !== 1 || this.disposed) {
        return;
      }

      this.progress = 0;
      this.logText = '';
      this.logTitle = '日志清空';
      this.logListPort = undefined;
      this.logCancellation = { cancelled: false };
      const port = await this.selectMavlinkPort();
      if (port.key !== listedPort.key) {
        throw new Error('当前飞控与列表来源不同，请刷新日志列表后再清空。');
      }
      const client = await this.connectLogClient(port);
      this.setStatus('正在清空并核对 SD 卡日志…');
      const erased = await client.eraseAllLogs(this.logCancellation);
      this.px4Logs = erased.logs;
      this.selectedLogPaths = [];
      this.logListPort = port;
      if (erased.remainingFiles > 0) {
        this.setFailure(new Error(`清空未完成。SD 卡日志目录仍有 ${erased.remainingFiles} 个文件。`));
      } else {
        this.setStatus('全部日志已清空，已核对 SD 卡日志目录。');
        this.log(this.status);
      }
    } catch (error) {
      this.setFailure(new Error(`未能确认日志清空结果。请刷新列表核对。\n${this.errorDetail(error as Error)}`));
    } finally {
      await this.closeSession();
      this.busy = false;
    }
  }

  private toggleLogSelection(path: string): void {
    if (this.selectedLogPaths.includes(path)) {
      this.selectedLogPaths = this.selectedLogPaths.filter(selected => selected !== path);
    } else {
      this.selectedLogPaths = this.selectedLogPaths.concat(path);
    }
  }

  private selectAllLogs(): void {
    this.selectedLogPaths = this.px4Logs.map(file => file.path);
  }

  private clearLogSelection(): void {
    this.selectedLogPaths = [];
  }

  private formatBytes(bytes: number): string {
    if (bytes >= 1024 * 1024) {
      return `${(bytes / (1024 * 1024)).toFixed(1)} MiB`;
    }
    if (bytes >= 1024) {
      return `${(bytes / 1024).toFixed(1)} KiB`;
    }
    return `${bytes} 字节`;
  }

  private formatRemainingTime(seconds: number): string {
    const rounded = Math.ceil(seconds);
    const hours = Math.floor(rounded / 3600);
    const minutes = Math.floor(rounded / 60) % 60;
    const remainder = rounded % 60;
    if (hours > 0) {
      return `${hours} 小时 ${minutes} 分 ${remainder} 秒`;
    }
    if (minutes > 0) {
      return `${minutes} 分 ${remainder} 秒`;
    }
    return `${remainder} 秒`;
  }

  private cancelLogDownload(): void {
    if (!this.downloadingLog) {
      return;
    }
    this.logCancellation.cancelled = true;
    this.logWorker?.cancel();
    this.setStatus('正在取消批量下载…');
  }

  private async downloadLogsOnPort(port: PortOption, files: Px4LogFile[], uris: string[],
    report: (event: LogDownloadEvent) => void): Promise<void> {
    const device = port.usbDevice;
    if (device && this.usbLogReadMode !== UsbLogReadMode.Bulk) {
      this.setStatus('正在准备 USB 下载…');
      await UsbCdc.ensureAccess(device.name);
      if (this.logCancellation.cancelled) {
        throw new Error('日志下载已取消。');
      }
      const job = new UsbLogDownloadWorker();
      this.logWorker = job;
      this.log(`USB 接收模式 · ${usbLogReadModeLabel(this.usbLogReadMode)} · 独立工作线程`);
      try {
        await job.run({
          name: device.name,
          bus: device.busNum,
          address: device.devAddress,
          mode: this.usbLogReadMode,
          files: files.map((file: Px4LogFile): Px4LogFile => ({
            path: file.path, name: file.name, relativePath: file.relativePath, size: file.size,
          })),
          uris: uris.slice(),
        }, report);
      } finally {
        this.logWorker = undefined;
      }
      return;
    }
    if (this.logCancellation.cancelled) {
      throw new Error('日志下载已取消。');
    }
    const client = await this.connectLogClient(port);
    const session = this.session;
    await downloadLogBatch(client, session instanceof UsbCdc ? session : undefined,
      files, uris, this.logCancellation, report);
  }

  private async downloadSelectedLogs(): Promise<void> {
    if (this.busy) {
      return;
    }
    const selected = new Set(this.selectedLogPaths);
    const files: Px4LogFile[] = [];
    const fileNames: string[] = [];
    this.px4Logs.forEach((file: Px4LogFile, index: number): void => {
      if (selected.has(file.path)) {
        files.push(file);
        const time = logStartTime(file.relativePath)?.replace(/[ :]/g, '_') ?? '未知';
        fileNames.push(`log ${index + 1}-${time}.ulg`);
      }
    });
    if (files.length === 0) {
      return;
    }
    this.busy = true;
    this.downloadingLog = false;
    this.progress = 0;
    this.logTitle = '日志下载';
    this.logText = '';
    this.downloadedLogUri = '';
    this.logCancellation = { cancelled: false };
    let progressTimer: number | undefined;
    let completedCount = 0;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = fileNames;
      options.fileSuffixChoices = ['PX4 ULog|.ulg'];
      const uris = await new picker.DocumentViewPicker(context).save(options);
      if (uris.length === 0) {
        return;
      }
      if (uris.length !== files.length) {
        throw new Error(`保存选择器返回 ${uris.length} 个文件，但选择了 ${files.length} 个日志。`);
      }
      this.downloadingLog = true;
      this.log(`Batch：${files.length} 个日志`);
      const port = await this.selectMavlinkPort();
      const totalBytes = files.reduce((sum, file) => sum + file.size, 0);
      const batchStarted = Date.now();
      let completedBytes = 0;
      let fileBytes = 0;
      let activeIndex = -1;
      const completedUris: string[] = [];
      const updateProgress = (): void => {
        if (this.disposed || this.logCancellation.cancelled || activeIndex < 0) {
          return;
        }
        const file = files[activeIndex];
        const overall = completedBytes + fileBytes;
        const percent = Math.floor(100 * overall / totalBytes);
        const filePercent = Math.floor(100 * fileBytes / file.size);
        const elapsed = Math.max((Date.now() - batchStarted) / 1000, 0.001);
        const bytesPerSecond = overall / elapsed;
        let remaining = '预计剩余时间计算中';
        if (overall >= totalBytes) {
          remaining = '正在校验并保存文件';
        } else if (bytesPerSecond > 0 && elapsed >= 1) {
          remaining = `预计还需 ${this.formatRemainingTime((totalBytes - overall) / bytesPerSecond)}`;
        }
        this.progress = percent;
        this.setStatus(`正在下载 ${activeIndex + 1}/${files.length}：${file.relativePath} · 批量平均 ${(bytesPerSecond / 1024).toFixed(1)} KiB/s · ${remaining}\n当前文件 ${this.formatBytes(fileBytes)} / ${this.formatBytes(file.size)}（${fileBytes.toLocaleString()} / ${file.size.toLocaleString()} 字节） · ${filePercent}% · 批量总进度 ${percent}%`);
      };
      progressTimer = setInterval(updateProgress, 1000);
      await this.downloadLogsOnPort(port, files, uris, (event: LogDownloadEvent): void => {
        const index = event.index;
        if (event.kind === LogDownloadEventKind.Diagnostic && event.message !== undefined) {
          this.log(event.message);
        } else if (event.kind === LogDownloadEventKind.Status && event.message !== undefined &&
            !this.logCancellation.cancelled) {
          this.setStatus(event.message);
        } else if (event.kind === LogDownloadEventKind.FileStarted && index !== undefined) {
          activeIndex = index;
          fileBytes = 0;
          this.log(`Log：${files[index].relativePath} · ${this.formatBytes(files[index].size)}`);
          this.log(`Save：${uris[index]}`);
          updateProgress();
        } else if (event.kind === LogDownloadEventKind.Progress && index === activeIndex && event.bytes !== undefined) {
          fileBytes = event.bytes;
          if (fileBytes === files[activeIndex].size) {
            updateProgress();
          }
        } else if (event.kind === LogDownloadEventKind.FileDone && index !== undefined) {
          completedBytes += files[index].size;
          completedCount++;
          activeIndex = -1;
          completedUris.push(uris[index]);
          this.downloadedLogUri = completedUris.join('\n');
          this.progress = Math.floor(100 * completedBytes / totalBytes);
        }
      });
      this.progress = 100;
      this.setStatus(`批量下载完成：${files.length} 个日志 · ${this.formatBytes(totalBytes)}`);
    } catch (error) {
      if (this.logCancellation.cancelled) {
        this.setStatus(`批量下载已取消，已完成 ${completedCount}/${files.length} 个；当前文件可能不完整。`);
        this.log('Download 已取消 · 当前文件可能不完整');
      } else {
        this.setFailure(new Error(`批量下载失败，已完成 ${completedCount}/${files.length} 个；当前文件可能不完整。\n${this.errorDetail(error as Error)}`));
      }
    } finally {
      if (progressTimer !== undefined) {
        clearInterval(progressTimer);
      }
      await this.closeSession();
      this.downloadingLog = false;
      this.busy = false;
    }
  }

  private portOptions(): SelectOption[] {
    const automatic: SelectOption = { value: '自动匹配飞控' };
    const choices = this.ports.map((port): SelectOption => ({ value: port.label }));
    return [automatic].concat(choices);
  }

  private updateParameterRows(): void {
    const query = this.parameterQuery.trim().toUpperCase();
    const rows = this.parameters.filter(parameter => {
      const info = this.parameterMetadata.get(parameter.name);
      if (query) {
        return parameter.name.toUpperCase().includes(query) ||
          (info?.shortDescription.toUpperCase().includes(query) ?? false) ||
          (info?.longDescription.toUpperCase().includes(query) ?? false);
      }
      return !this.parameterGroupChoice || this.parameterGroupChoice === parameterGroup(info);
    });
    this.parameterRows.replace(rows);
    this.visibleParameterCount = rows.length;
  }

  private chooseParameterGroup(group: string): void {
    this.parameterGroupChoice = group;
    this.parameterQuery = '';
    this.updateParameterRows();
  }

  private parameterGroupOptions(): SelectOption[] {
    const all: SelectOption = { value: '全部分组' };
    return [all].concat(this.parameterGroups.map((group): SelectOption => ({ value: group })));
  }

  private async loadParameterMetadata(client: MavlinkParameterClient): Promise<void> {
    if (this.disposed) {
      return;
    }
    const report = (message: string): void => {
      this.parameterMetadataReport = this.parameterMetadataReport ?
        `${this.parameterMetadataReport}\n${message}` : message;
    };
    this.setStatus('正在读取飞控参数说明…');
    try {
      const data = await client.readMetadata((bytes: Uint8Array) => this.decodeMetadata(bytes), report);
      report('正在解析板载参数说明。');
      this.useParameterMetadata(this.decodeMetadata(data), '飞控固件');
      report(`板载说明已加载 · 匹配 ${this.parameterMetadataCount}/${this.parameterCount} 项参数。`);
      return;
    } catch (error) {
      report(`板载说明读取失败 · ${this.errorDetail(error as Error)}`);
    }
    if (this.disposed) {
      return;
    }
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const data = await context.resourceManager.getRawFileContent('px4-parameters.json');
      this.useParameterMetadata(this.decodeMetadata(data), 'PX4 官方参考库');
      report(`官方参考库已加载 · 匹配 ${this.parameterMetadataCount}/${this.parameterCount} 项参数。`);
    } catch (error) {
      report(`官方参考库读取失败 · ${this.errorDetail(error as Error)}`);
    }
  }

  private decodeMetadata(data: Uint8Array): string {
    return data[0] === 0xfd && data[1] === 0x37 ? nativeUsb.decodeMetadataXz(data) :
      util.TextDecoder.create('utf-8').decodeToString(data);
  }

  private useParameterMetadata(json: string, source: string): void {
    const metadata = parseParameterMetadata(json);
    const count = this.parameters.filter(item => metadata.has(item.name)).length;
    if (count === 0) {
      throw new Error('说明文件中没有匹配的参数。');
    }
    this.parameterMetadata = metadata;
    this.parameterMetadataCount = count;
    this.parameterMetadataSource = source;
  }

  private async openParameterEditor(parameter: Px4Parameter): Promise<void> {
    if (this.busy || this.selectedParameter) {
      return;
    }
    this.selectedParameterInfo = this.parameterMetadata.get(parameter.name);
    this.parameterInput = formatParameterValue(parameter.value, parameter.type);
    this.parameterEditError = '';
    this.selectedParameter = parameter;
    try {
      this.parameterDialogId = await this.getUIContext().getPromptAction().openCustomDialog({
        builder: () => { this.parameterEditor(); },
        alignment: DialogAlignment.Center,
        width: Math.min(440, Math.max(280, this.parameterPageWidth - 28)),
        backgroundColor: SURFACE,
        backgroundBlurStyle: BlurStyle.NONE,
        cornerRadius: 16,
        autoCancel: true,
        onWillDismiss: (action: DismissDialogAction) => {
          if (!this.busy) {
            action.dismiss();
          }
        },
        onDidDisappear: () => {
          this.parameterDialogId = undefined;
          this.selectedParameter = undefined;
        },
      });
    } catch (error) {
      this.selectedParameter = undefined;
      this.setFailure(error as Error);
    }
  }

  private closeParameterEditor(): void {
    if (this.parameterDialogId !== undefined) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.parameterDialogId);
    }
  }

  private async parameterClient(port: PortOption): Promise<MavlinkParameterClient> {
    this.setStatus('正在等待 PX4 MAVLink 心跳…');
    const session = await this.connectPort(port, true);
    return new MavlinkParameterClient(session, port.usbDevice ? 16 * 1024 : 1024, () => {
      if (this.disposed) {
        throw new Error('应用窗口已关闭。');
      }
    });
  }

  private async refreshParameters(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.progress = 0;
    this.logTitle = '参数';
    this.logText = '';
    this.selectedParameter = undefined;
    this.selectedParameterInfo = undefined;
    this.parameterPortKey = '';
    this.parameterDeviceLabel = '';
    this.parameters = [];
    this.parameterMetadata.clear();
    this.parameterMetadataCount = 0;
    this.parameterMetadataSource = '';
    this.parameterMetadataReport = '';
    this.showParameterMetadataReport = false;
    this.parameterGroups = [];
    this.parameterCount = 0;
    this.updateParameterRows();
    try {
      const port = await this.selectMavlinkPort();
      const client = await this.parameterClient(port);
      const systemId = await client.connect();
      this.setStatus('正在请求 PX4 参数列表…');
      let lastUpdate = 0;
      this.parameters = await client.list((received: number, total: number) => {
        const now = Date.now();
        if (now - lastUpdate >= 150) {
          lastUpdate = now;
          this.progress = Math.min(99, Math.floor(100 * received / total));
          this.setStatus(`正在读取参数 · ${received} / ${total} 项`);
        }
      });
      this.parameterSystemId = systemId;
      this.parameterPortKey = port.key;
      this.parameterDeviceLabel = port.label;
      this.parameterCount = this.parameters.length;
      await this.loadParameterMetadata(client);
      this.parameterGroups = Array.from(new Set(this.parameters.map(item =>
        parameterGroup(this.parameterMetadata.get(item.name))))).sort();
      if (!this.parameterGroups.includes(this.parameterGroupChoice)) {
        this.parameterGroupChoice = '';
      }
      this.updateParameterRows();
      this.progress = 100;
      this.setStatus(`已读取 ${this.parameterCount} 项 PX4 参数 · ${this.parameterMetadataCount > 0 ?
        `${this.parameterMetadataSource}说明覆盖 ${this.parameterMetadataCount} 项` : '没有可用的参数说明'}`);
    } catch (error) {
      this.setFailure(new Error(`读取参数失败。\n${this.errorDetail(error as Error)}`));
    } finally {
      await this.closeSession();
      this.busy = false;
    }
  }

  private async writeParameter(): Promise<void> {
    const parameter = this.selectedParameter;
    if (this.busy || !parameter || !this.parameterPortKey) {
      return;
    }
    let confirmed = false;
    this.parameterEditError = '';
    this.busy = true;
    try {
      const requested = parseParameterInput(this.parameterInput, parameter.type);
      if (requested === parameter.value) {
        this.parameterEditError = '参数值未变化。';
        return;
      }
      const oldValue = formatParameterValue(parameter.value, parameter.type);
      const newValue = formatParameterValue(requested, parameter.type);
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: '确认写入参数',
        message: `${this.parameterDeviceLabel}\n${parameter.name}\n${oldValue} → ${newValue}`,
        buttons: [
          { text: '取消', color: MUTED },
          { text: '写入', color: ACCENT },
        ],
      });
      if (result.index !== 1 || this.disposed) {
        return;
      }
      confirmed = true;
      this.progress = 0;
      this.logTitle = '参数';
      this.logText = '';
      const port = await this.selectMavlinkPort();
      if (port.key !== this.parameterPortKey) {
        throw new Error('当前连接和参数列表的来源不同。');
      }
      const client = await this.parameterClient(port);
      if (await client.connect() !== this.parameterSystemId) {
        throw new Error('飞控系统 ID 已变化。');
      }
      this.setStatus(`正在核对并写入 ${parameter.name}…`);
      const saved = await client.write(parameter, requested);
      this.parameters = this.parameters.map(item => item.name === saved.name ? saved : item);
      this.updateParameterRows();
      this.selectedParameter = saved;
      this.parameterInput = formatParameterValue(saved.value, saved.type);
      this.progress = 100;
      this.setStatus(`${saved.name} 已写入并回读确认 · ${this.parameterInput}`);
    } catch (error) {
      if (confirmed) {
        this.parameterPortKey = '';
      }
      const detail = this.errorDetail(error as Error);
      this.parameterEditError = confirmed ? `${detail}\n请重新读取参数，确认飞控上的当前值。` : detail;
      this.setFailure(new Error(this.parameterEditError));
      return;
    } finally {
      await this.closeSession();
      this.busy = false;
    }
    this.closeParameterEditor();
  }

  @Builder
  flashPage() {
    Scroll() {
      Column({ space: 16 }) {
        GridRow({ columns: 12, gutter: { x: 16, y: 14 }, breakpoints: { value: ['760vp'] } }) {
          GridCol({ span: { xs: 12, sm: 7 } }) {
            Column({ space: 15 }) {
              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center }) {
                Text('固件').fontSize(21).fontWeight(FontWeight.Bold).fontColor(INK).margin({ right: 12 })
                Row({ space: 8 }) {
                  Text('目标板卡').fontSize(13).fontColor(MUTED)
                  Select(FIRMWARE_TARGETS.map((target): SelectOption => ({ value: target.label })))
                    .selected(this.targetIndex)
                    .value(FIRMWARE_TARGETS[this.targetIndex].label)
                    .enabled(!this.busy)
                    .onSelect((index: number) => { void this.changeTarget(index); })
                }
              }.width('100%')
              Column({ space: 6 }) {
                Text(this.sourceName ? (this.projectSource ? `项目目录 · ${this.sourceName}` : `固件文件 · ${this.sourceName}`) : '尚未选择固件')
                  .fontSize(15).fontWeight(FontWeight.Medium).fontColor(this.sourceName ? INK : MUTED)
                  .copyOption(CopyOptions.LocalDevice)
                if (this.firmwarePath) {
                  if (this.projectSource) {
                    Text(this.firmwarePath).fontSize(13).fontColor(MUTED).copyOption(CopyOptions.LocalDevice)
                  }
                  Text(this.firmwareDetail).fontSize(13).fontColor(MUTED)
                }
              }.width('100%').alignItems(HorizontalAlign.Start).padding(14)
                .backgroundColor(CANVAS).borderRadius(9)
              Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
                Button('选择项目目录').type(ButtonType.Normal).enabled(!this.busy)
                  .onClick(() => { void this.pickSource(true); }).margin({ right: 8, bottom: 4 })
                Button('选择 .px4 文件').type(ButtonType.Normal).enabled(!this.busy)
                  .onClick(() => { void this.pickSource(false); }).margin({ bottom: 4 })
              }.width('100%')
              Divider().color(LINE)
              Button('开始烧录').type(ButtonType.Normal)
                .backgroundColor(this.sourceUri && !this.busy ? ACCENT : LINE)
                .fontColor(this.sourceUri && !this.busy ? SURFACE : MUTED).borderRadius(8)
                .enabled(!this.busy && this.sourceUri.length > 0)
                .onClick(() => { void this.flash(); })
            }.width('100%').alignItems(HorizontalAlign.Start).padding(18)
              .border({ width: 1, color: LINE }).borderRadius(14).backgroundColor(SURFACE)
          }
          GridCol({ span: { xs: 12, sm: 5 } }) {
            Column({ space: 14 }) {
              Text('飞控连接').fontSize(21).fontWeight(FontWeight.Bold).fontColor(INK)
              if (this.showPorts) {
                Select(this.portOptions())
                  .selected(this.ports.findIndex(port => port.key === this.manualPortKey) + 1)
                  .value(this.manualPortKey ? (this.manualPort()?.label ?? '手动端口已断开') : '自动匹配飞控')
                  .enabled(!this.busy)
                  .onSelect((index: number) => { this.manualPortKey = this.ports[index - 1]?.key ?? ''; })
                  .width('100%')
              } else {
                Text(this.manualPortKey ? (this.manualPort()?.label ?? '手动端口已断开') : '自动匹配飞控')
                  .fontSize(14).fontColor(INK).width('100%').padding(12)
                  .backgroundColor(CANVAS).borderRadius(9)
              }
              Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
                Button(this.showPorts ? '收起连接设置' : '连接设置').type(ButtonType.Normal).enabled(!this.busy)
                  .onClick(() => {
                    this.showPorts = !this.showPorts;
                    if (this.showPorts) {
                      void this.refreshPorts();
                    }
                  }).margin({ right: 8, bottom: 4 })
                if (this.showPorts) {
                  Button('刷新端口').type(ButtonType.Normal).enabled(!this.busy)
                    .onClick(() => { void this.refreshPorts(); }).margin({ right: 8, bottom: 4 })
                  if (this.manualPort() && !this.manualPort()?.usbDevice) {
                    Button('请求进入引导程序').type(ButtonType.Normal).enabled(!this.busy)
                      .onClick(() => { void this.requestManualBootloader(); }).margin({ bottom: 4 })
                  }
                }
              }.width('100%')
            }.width('100%').alignItems(HorizontalAlign.Start).padding(18)
              .border({ width: 1, color: LINE }).borderRadius(14).backgroundColor(SURFACE)
          }
        }.width('100%')

        if (this.logText && this.logTitle === '烧录日志') {
          this.operationDetails(this.logTitle, 210)
        }
      }.width('100%').alignItems(HorizontalAlign.Start).padding({ top: 14, bottom: 10 })
    }.align(Alignment.Top).width('100%').height('100%')
  }

  @Builder
  flightLogTable() {
    Column() {
      Row({ space: 12 }) {
        Blank().width(24)
        Text('序号').fontSize(12).fontWeight(FontWeight.Medium).fontColor(MUTED).width(44)
        Text('记录时间').fontSize(12).fontWeight(FontWeight.Medium).fontColor(MUTED).layoutWeight(1)
        Text('大小').fontSize(12).fontWeight(FontWeight.Medium).fontColor(MUTED)
      }.width('100%').padding({ left: 14, right: 14, top: 10, bottom: 10 }).backgroundColor(CANVAS)
      Divider().color(LINE)
      if (this.px4Logs.length > 0) {
        List() {
          ForEach(this.px4Logs, (file: Px4LogFile, index: number) => {
            ListItem() {
              Row({ space: 12 }) {
                Checkbox()
                  .width(24).height(24)
                  .shape(CheckBoxShape.CIRCLE)
                  .selectedColor(ACCENT)
                  .select(this.selectedLogPaths.includes(file.path))
                  .hitTestBehavior(HitTestMode.None)
                Text(`${index + 1}`).fontSize(14).fontColor(MUTED).width(44)
                Text(logStartTime(file.relativePath) ?? '未知').fontSize(14).fontColor(INK).layoutWeight(1)
                Text(this.formatBytes(file.size)).fontSize(13).fontColor(MUTED).textAlign(TextAlign.End)
              }.width('100%').padding({ left: 14, right: 14, top: 9, bottom: 9 })
                .backgroundColor(this.selectedLogPaths.includes(file.path) ? SELECTED : SURFACE)
                .onClick(() => {
                  if (!this.busy) {
                    this.toggleLogSelection(file.path);
                  }
                })
            }
          }, (file: Px4LogFile, index: number) => `${index}:${file.path}`)
        }.layoutWeight(1).width('100%').divider({ strokeWidth: 1, color: LINE, startMargin: 14, endMargin: 14 })
      } else {
        Column() {
          Text(this.busy ? '正在读取日志列表…' : '当前没有可下载的飞行日志')
            .fontSize(15).fontColor(MUTED)
        }.layoutWeight(1).width('100%').justifyContent(FlexAlign.Center).padding(14)
      }
    }.layoutWeight(1).width('100%').border({ width: 1, color: LINE })
      .borderRadius(12).backgroundColor(SURFACE).clip(true)
  }

  @Builder
  operationDetails(title: string, logHeight: number) {
    Column({ space: 10 }) {
      Row() {
        Text(title).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK).layoutWeight(1)
        Button('复制日志').type(ButtonType.Normal).onClick(() => { void this.copyDiagnostics(); })
      }.width('100%')
      if (title !== '烧录日志' && this.downloadedLogUri) {
        Scroll() {
          Text(`已保存：\n${this.downloadedLogUri}`).fontSize(13).fontColor(ACCENT)
            .copyOption(CopyOptions.LocalDevice).width('100%')
        }.height(60).width('100%')
      }
      if (this.logText && (title === '烧录日志' || this.logTitle !== '烧录日志')) {
        Scroll(this.logScroller) {
          Text(this.logText).fontFamily('monospace').fontSize(12).fontColor(INK)
            .copyOption(CopyOptions.LocalDevice).width('100%').padding(10)
        }.height(logHeight).width('100%').align(Alignment.TopStart).borderRadius(8).backgroundColor(CANVAS)
      }
    }.width('100%').padding(12).border({ width: 1, color: LINE }).borderRadius(12).backgroundColor(SURFACE)
  }

  @Builder
  logsPage() {
    Column({ space: 12 }) {
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center }) {
        Column({ space: 4 }) {
          Text('SD 卡飞行日志').fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK)
          if (this.logListPort) {
            Text(this.logListPort.label).fontSize(12).fontColor(MUTED)
          }
        }.alignItems(HorizontalAlign.Start).margin({ right: 12, bottom: 4 })
        Row({ space: 8 }) {
          Button('刷新列表').type(ButtonType.Normal).enabled(!this.busy)
            .onClick(() => { void this.refreshLogs(); })
          Button(this.showLogDetails ? '隐藏详情' : '操作详情').type(ButtonType.Normal)
            .enabled(this.logText.length > 0 || this.downloadedLogUri.length > 0)
            .onClick(() => { this.showLogDetails = !this.showLogDetails; })
        }.margin({ bottom: 4 })
      }.width('100%')
      this.flightLogTable()
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center }) {
        Row({ space: 8 }) {
          Text(`已选 ${this.selectedLogPaths.length} / ${this.px4Logs.length}`).fontSize(13).fontColor(MUTED)
          Button('全选').type(ButtonType.Normal).enabled(!this.busy && this.px4Logs.length > 0)
            .onClick(() => { this.selectAllLogs(); })
          Button('清空选择').type(ButtonType.Normal).enabled(!this.busy && this.selectedLogPaths.length > 0)
            .onClick(() => { this.clearLogSelection(); })
        }.margin({ right: 8, bottom: 4 })
        Row({ space: 8 }) {
          Text('USB 接收').fontSize(13).fontColor(MUTED)
          Select([
            { value: usbLogReadModeLabel(UsbLogReadMode.Bulk) },
            { value: usbLogReadModeLabel(UsbLogReadMode.AsyncSingle) },
            { value: usbLogReadModeLabel(UsbLogReadMode.AsyncQueued) },
            { value: usbLogReadModeLabel(UsbLogReadMode.Native) }
          ])
            .selected(this.usbLogReadMode)
            .value(usbLogReadModeLabel(this.usbLogReadMode))
            .enabled(!this.busy)
            .onSelect((index: number) => { this.usbLogReadMode = index as UsbLogReadMode; })
        }.margin({ bottom: 4 })
      }.width('100%')
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center }) {
        Button('清空全部日志').type(ButtonType.Normal).fontColor(DANGER)
          .enabled(!this.busy && this.logListPort !== undefined)
          .onClick(() => { void this.eraseAllLogs(); }).margin({ right: 8, bottom: 4 })
        if (this.downloadingLog) {
          Button('取消批量下载').type(ButtonType.Normal)
            .onClick(() => { this.cancelLogDownload(); }).margin({ bottom: 4 })
        } else {
          Button(`下载所选 (${this.selectedLogPaths.length})`).type(ButtonType.Normal)
            .backgroundColor(this.selectedLogPaths.length > 0 && !this.busy ? ACCENT : LINE)
            .fontColor(this.selectedLogPaths.length > 0 && !this.busy ? SURFACE : MUTED).borderRadius(8)
            .enabled(!this.busy && this.selectedLogPaths.length > 0)
            .onClick(() => { void this.downloadSelectedLogs(); }).margin({ bottom: 4 })
        }
      }.width('100%')
      if (this.showLogDetails && (this.logText || this.downloadedLogUri)) {
        this.operationDetails('操作详情', 96)
      }
    }.width('100%').height('100%').alignItems(HorizontalAlign.Start).padding({ top: 14, bottom: 10 })
  }

  @Builder
  parameterGroupsList() {
    List() {
      ListItem() {
        this.parameterGroupButton('', '全部分组')
      }
      ForEach(this.parameterGroups, (group: string) => {
        ListItem() {
          this.parameterGroupButton(group, group)
        }
      }, (group: string) => group)
    }.width(194).height('100%').padding(6).backgroundColor(SURFACE)
      .border({ width: 1, color: LINE }).borderRadius(12)
  }

  @Builder
  parameterGroupButton(group: string, label: string) {
    Button(label).type(ButtonType.Normal).width('100%').constraintSize({ minHeight: 36 })
      .fontSize(13).fontColor(this.parameterGroupChoice === group && !this.parameterQuery.trim() ? ACCENT : INK)
      .backgroundColor(this.parameterGroupChoice === group && !this.parameterQuery.trim() ? SELECTED : SURFACE)
      .borderRadius(7).onClick(() => { this.chooseParameterGroup(group); })
  }

  @Builder
  parameterTable() {
    Column() {
      Row({ space: 12 }) {
        Text('参数').layoutWeight(1).fontSize(12).fontColor(MUTED)
        Text('当前值').fontSize(12).fontColor(MUTED)
        Blank().width(12)
      }.width('100%').padding(12).backgroundColor(CANVAS)
      Divider().color(LINE)
      if (this.visibleParameterCount > 0) {
        List() {
          LazyForEach(this.parameterRows, (parameter: Px4Parameter) => {
            ListItem() {
              Row({ space: 12 }) {
                Column({ space: 4 }) {
                  Text(parameter.name).fontSize(14).fontFamily('monospace').fontColor(INK)
                  if (this.parameterMetadata.get(parameter.name)?.shortDescription) {
                    Text(this.parameterMetadata.get(parameter.name)?.shortDescription)
                      .fontSize(12).fontColor(MUTED).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                Text(formatParameterValue(parameter.value, parameter.type))
                  .textAlign(TextAlign.End).fontSize(14).fontColor(INK).maxLines(1)
                Text('›').width(12).fontSize(20).fontColor(MUTED)
              }.width('100%').constraintSize({ minHeight: 49 }).padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .backgroundColor(SURFACE).focusable(true)
                .onClick(() => { void this.openParameterEditor(parameter); })
            }
          }, (parameter: Px4Parameter) => `${parameter.name}:${parameter.value}`)
        }.width('100%').layoutWeight(1).divider({ strokeWidth: 1, color: LINE, startMargin: 12, endMargin: 12 })
      } else {
        Column() {
          Text(this.parameterCount > 0 ? '没有匹配的参数' : '连接飞控后点击「读取参数」')
            .fontSize(14).fontColor(MUTED)
        }.layoutWeight(1).width('100%').justifyContent(FlexAlign.Center).padding(14)
      }
    }.layoutWeight(1).height('100%').border({ width: 1, color: LINE })
      .borderRadius(12).backgroundColor(SURFACE).clip(true)
  }

  @Builder
  parameterList() {
    Column({ space: 12 }) {
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center }) {
        Column({ space: 4 }) {
          Text('飞控参数').fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK)
          if (this.parameterDeviceLabel) {
            Text(this.parameterDeviceLabel).fontSize(12).fontColor(MUTED)
          }
        }.alignItems(HorizontalAlign.Start).margin({ right: 12, bottom: 4 })
        Row({ space: 8 }) {
          if (this.parameterMetadataReport) {
            Button(this.showParameterMetadataReport ? '隐藏说明诊断' : '说明诊断').type(ButtonType.Normal)
              .onClick(() => { this.showParameterMetadataReport = !this.showParameterMetadataReport; })
          }
          Button(this.parameterCount > 0 ? '刷新参数' : '读取参数').type(ButtonType.Normal)
            .backgroundColor(this.busy ? LINE : ACCENT).fontColor(this.busy ? MUTED : SURFACE)
            .enabled(!this.busy).onClick(() => { void this.refreshParameters(); })
        }.margin({ bottom: 4 })
      }.width('100%')
      if (this.showParameterMetadataReport && this.parameterMetadataReport) {
        Column({ space: 4 }) {
          Button('复制说明诊断').type(ButtonType.Normal)
            .onClick(() => { void this.copyDiagnosticText(this.parameterMetadataReport); })
          Scroll() {
            Text(this.parameterMetadataReport).fontSize(12).fontColor(MUTED)
              .copyOption(CopyOptions.LocalDevice).width('100%')
          }.width('100%').constraintSize({ maxHeight: 96 }).align(Alignment.TopStart)
        }.width('100%').alignItems(HorizontalAlign.Start).padding(8).backgroundColor(SURFACE).borderRadius(8)
      }
      Row({ space: 12 }) {
        TextInput({ placeholder: '搜索全部参数的名称或说明', text: this.parameterQuery }).layoutWeight(1)
          .backgroundColor(SURFACE).fontColor(INK)
          .onChange((value: string) => {
            this.parameterQuery = value;
            this.updateParameterRows();
          })
        Text(`${this.visibleParameterCount} / ${this.parameterCount} 项`).fontSize(13).fontColor(MUTED)
      }.width('100%')
      if (this.parameterPageWidth < 680 && this.parameterGroups.length > 0 && !this.parameterQuery.trim()) {
        Select(this.parameterGroupOptions())
          .selected(this.parameterGroups.indexOf(this.parameterGroupChoice) + 1)
          .value(this.parameterGroupChoice || '全部分组')
          .onSelect((index: number) => { this.chooseParameterGroup(this.parameterGroups[index - 1] ?? ''); })
          .width('100%')
      }
      Row({ space: 12 }) {
        if (this.parameterPageWidth >= 680 && this.parameterGroups.length > 0) {
          this.parameterGroupsList()
        }
        this.parameterTable()
      }.layoutWeight(1).width('100%')
    }.width('100%').height('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  parameterEditor() {
    if (this.selectedParameter) {
      Column({ space: 12 }) {
        Column({ space: 4 }) {
          Text(this.selectedParameter.name).fontSize(20).fontWeight(FontWeight.Bold).fontFamily('monospace')
            .fontColor(INK)
          Text(parameterGroup(this.selectedParameterInfo)).fontSize(12).fontColor(MUTED)
        }.alignItems(HorizontalAlign.Start)
        Scroll() {
          Column({ space: 6 }) {
            if (this.selectedParameterInfo?.shortDescription) {
              Text(this.selectedParameterInfo.shortDescription).fontSize(14).fontWeight(FontWeight.Medium)
                .fontColor(INK).copyOption(CopyOptions.LocalDevice)
            }
            if (this.selectedParameterInfo?.longDescription &&
              this.selectedParameterInfo.longDescription !== this.selectedParameterInfo.shortDescription) {
              Text(this.selectedParameterInfo.longDescription).fontSize(13).fontColor(INK)
                .lineHeight(20).copyOption(CopyOptions.LocalDevice)
            }
            if (!this.selectedParameterInfo?.shortDescription && !this.selectedParameterInfo?.longDescription) {
              Text('暂无此参数的说明。').fontSize(13).fontColor(MUTED)
            }
            if (this.selectedParameterInfo?.rebootRequired) {
              Text('此参数修改后需要重启飞控。').fontSize(12).fontColor(MUTED)
            }
            if (this.selectedParameterInfo && this.parameterMetadataSource === 'PX4 官方参考库') {
              Text('说明来自 PX4 官方参考库').fontSize(12).fontColor(MUTED)
            }
          }.width('100%').alignItems(HorizontalAlign.Start)
        }.width('100%').constraintSize({ maxHeight: 132 }).align(Alignment.TopStart).scrollBar(BarState.Auto)
        Divider().color(LINE)
        Row({ space: 8 }) {
          Text('当前值').fontSize(13).fontColor(MUTED)
          Text(formatParameterValue(this.selectedParameter.value, this.selectedParameter.type))
            .fontSize(15).fontColor(INK)
          Text(this.selectedParameterInfo?.units ?? '').fontSize(13).fontColor(MUTED)
          Blank()
          Text(this.selectedParameter.type === Px4ParameterType.Int32 ? 'INT32' : 'FLOAT32')
            .fontSize(12).fontColor(MUTED)
        }.width('100%')
        Text('新值').fontSize(13).fontColor(MUTED)
        TextInput({ text: this.parameterInput, placeholder: '输入新值' }).width('100%')
          .backgroundColor(CANVAS).fontColor(INK)
          .enabled(!this.busy && this.parameterPortKey.length > 0)
          .onChange((value: string) => { this.parameterInput = value; this.parameterEditError = ''; })
        if (this.parameterEditError) {
          Text(this.parameterEditError).fontSize(13).fontColor(DANGER)
        }
        Row({ space: 8 }) {
          Button('取消').type(ButtonType.Normal).backgroundColor(CANVAS).fontColor(INK)
            .enabled(!this.busy).onClick(() => { this.closeParameterEditor(); })
          Button(this.busy ? '处理中…' : '写入参数').type(ButtonType.Normal)
            .backgroundColor(ACCENT).fontColor(SURFACE)
            .enabled(!this.busy && this.parameterPortKey.length > 0 && this.parameterInput.trim().length > 0)
            .onClick(() => { void this.writeParameter(); })
        }.width('100%').justifyContent(FlexAlign.End)
      }.width('100%').alignItems(HorizontalAlign.Start).padding(18)
    }
  }

  @Builder
  parametersPage() {
    Column() {
      this.parameterList()
    }.width('100%').height('100%').padding({ top: 14, bottom: 10 })
      .onAreaChange((_previous: Area, current: Area) => { this.parameterPageWidth = Number(current.width); })
  }

  @Builder
  operationStatus() {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        Blank().width(8).height(8).borderRadius(4)
          .backgroundColor(this.error ? DANGER : this.busy || this.progress >= 100 ? ACCENT : '#8196A4')
        Text(this.status).fontSize(13).fontColor(this.error ? DANGER : INK)
          .layoutWeight(1).copyOption(CopyOptions.LocalDevice)
        if (this.progress > 0) {
          Text(`${this.progress}%`).fontSize(13).fontWeight(FontWeight.Medium).fontColor(INK)
        }
      }.width('100%')
      if (this.busy || this.progress > 0) {
        Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
          .width('100%').color(this.error ? DANGER : ACCENT).style({ strokeWidth: 4 })
      }
    }.width('100%').padding({ left: 14, right: 14, top: 11, bottom: 11 })
      .border({ width: 1, color: LINE }).borderRadius(12).backgroundColor(SURFACE)
  }

  build() {
    Column() {
      Column() {
        Row({ space: 9 }) {
          Image($r('app.media.app_icon')).width(28).height(28).borderRadius(7)
          Text('PX4 烧录与日志').fontSize(20).fontWeight(FontWeight.Bold).fontColor(INK)
        }.width('100%').padding({ left: 4, top: 12, bottom: 10 })
        Tabs({ barPosition: BarPosition.Start }) {
          TabContent() {
            this.flashPage()
          }.tabBar('固件烧录')
          TabContent() {
            this.logsPage()
          }.tabBar('飞行日志')
          TabContent() {
            this.parametersPage()
          }.tabBar('参数')
        }
        .width('100%').layoutWeight(1).barMode(BarMode.Fixed).barBackgroundColor(SURFACE)
        .onChange((index: number) => {
          if (index === 1 && this.px4Logs.length === 0 && !this.busy) {
            void this.refreshLogs();
          }
        })
        this.operationStatus()
      }.width('100%').layoutWeight(1).constraintSize({ maxWidth: 1240 }).padding({ left: 16, right: 16, bottom: 12 })
    }.width('100%').height('100%').alignItems(HorizontalAlign.Center).backgroundColor(CANVAS)
  }
}
