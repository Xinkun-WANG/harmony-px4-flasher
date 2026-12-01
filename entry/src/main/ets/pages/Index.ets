import { bundleManager, common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { BusinessError, commonEventManager, pasteboard, serial, serialManager, usbManager } from '@kit.BasicServicesKit';
import { fileUri, picker } from '@kit.CoreFileKit';
import nativeUsb from 'libpx4_usb.so';
import { HarmonySerial, SystemSerial } from '../px4/Harmony';
import type { HarmonyTransport } from '../px4/Harmony';
import { findPx4Devices, UsbCdc, UsbLogReadMode, usbLogReadModeLabel } from '../px4/UsbCdc';
import { confirmFirmwareHeartbeat, requestBootloader, requestFirmwareReboot } from '../px4/Mavlink';
import { FlashPhase, Px4Bootloader } from '../px4/Protocol';
import type { BoardInfo, PackageInfo } from '../px4/Protocol';
import { readSelectedFirmware } from '../px4/ProjectFirmware';
import type { SelectedFirmware } from '../px4/ProjectFirmware';
import { logStartTime, MavlinkFtpClient, synchronizePx4Time } from '../px4/MavlinkFtp';
import type { Cancellation, Px4LogFile } from '../px4/MavlinkFtp';
import { formatVehicleClock, monitorPx4Vehicle, statusMessageLevel } from '../px4/MavlinkVehicle';
import type { Px4StatusMessage, Px4VehicleStatus } from '../px4/MavlinkVehicle';
import { setUiLanguage, translateFor, UiLanguage } from '../px4/I18n';
import type { TextArgument } from '../px4/I18n';
import { formatParameterValue, MavlinkParameterClient, parseParameterInput, Px4ParameterType } from '../px4/MavlinkParameters';
import type { Px4Parameter } from '../px4/MavlinkParameters';
import { parameterBitEnabled, parameterChoiceIndex, parameterGroup, parseParameterMetadata,
  setParameterBit } from '../px4/ParameterMetadata';
import type { Px4ParameterChoice, Px4ParameterInfo } from '../px4/ParameterMetadata';
import { exportParameterFile, planParameterImport } from '../px4/ParameterFile';
import type { ParameterChange, ParameterImportPlan } from '../px4/ParameterFile';
import { readParameterDocument, writeParameterDocument } from '../px4/ParameterDocuments';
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
const VEHICLE_TAB = 0;
const LOG_TAB = 2;
const REPOSITORY_URL = 'https://github.com/Xinkun-WANG/harmony-px4-flasher';
const LICENSE_URL = 'https://polyformproject.org/licenses/noncommercial/1.0.0';
const UI_PREFERENCES = 'app_settings';
const UI_LANGUAGE_KEY = 'interface_language';

interface PortOption {
  key: string;
  legacyName?: string;
  legacyId?: number;
  systemPort?: serial.SerialPort;
  usbDevice?: Readonly<usbManager.USBDevice>;
}

class ListRows<T> implements IDataSource {
  private items: T[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): T {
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

  replace(items: T[]): void {
    this.items = items;
    this.listeners.forEach(listener => { listener.onDataReloaded(); });
  }
}

@Component
struct VehicleMetric {
  @Prop label: string = '';
  @Prop value: string = '';

  build() {
    Column({ space: 6 }) {
      Text(this.label).fontSize(12).fontColor(MUTED)
      Text(this.value).fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK)
        .copyOption(CopyOptions.LocalDevice)
    }.width('100%').alignItems(HorizontalAlign.Start).padding(12)
      .backgroundColor(SURFACE).border({ width: 1, color: LINE }).borderRadius(8)
  }
}

@Entry
@Component
struct Index {
  @State settingsVisible: boolean = false;
  @State uiLanguage: UiLanguage = UiLanguage.Chinese;
  @State aboutVisible: boolean = false;
  @State appVersion: string = '';
  @State sourceUri: string = '';
  @State sourceName: string = '';
  @State projectSource: boolean = false;
  @State targetIndex: number = 0;
  @State firmwarePath: string = '';
  @State firmwareInfo: PackageInfo | undefined = undefined;
  @State ports: PortOption[] = [];
  @State manualPortKey: string = '';
  @State showPorts: boolean = false;
  @State timeSyncStatus: string = '';
  @State activeTabIndex: number = VEHICLE_TAB;
  @State vehicleWatching: boolean = false;
  @State vehicleConnected: boolean = false;
  @State vehicleStatus: Px4VehicleStatus | undefined = undefined;
  @State vehiclePort: PortOption | undefined = undefined;
  @State vehicleConnectionStatus: string = '';
  @State vehicleTimeStatus: string = '';
  @State status: string = '';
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
  @State parameterDevice: PortOption | undefined = undefined;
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
  @State parameterImportPlan: ParameterImportPlan | undefined = undefined;
  @State parameterImportFileName: string = '';
  @State importingParameters: boolean = false;
  @State parameterImportStopRequested: boolean = false;
  @State parameterRestartPending: boolean = false;

  private session?: HarmonyTransport;
  private settings?: preferences.Preferences;
  private portScanDetail: string = '';
  private bytesToWrite: number = 0;
  private lastProgramMark: number = -1;
  private disposed: boolean = false;
  private pageVisible: boolean = false;
  private usbEvents?: commonEventManager.CommonEventSubscriber;
  private timeSyncTimer?: number;
  private timeSyncUsbKey: string = '';
  private vehicleCancellation: Cancellation = { cancelled: false };
  private vehicleTask?: Promise<void>;
  private vehicleAutoUsbKey: string = '';
  private logCancellation: Cancellation = { cancelled: false };
  private logWorker?: UsbLogDownloadWorker;
  private logScroller: Scroller = new Scroller();
  private parameterRows: ListRows<Px4Parameter> = new ListRows<Px4Parameter>();
  private parameterImportRows: ListRows<ParameterChange> = new ListRows<ParameterChange>();
  private parameters: Px4Parameter[] = [];
  private parameterMetadata: Map<string, Px4ParameterInfo> = new Map();
  private parameterSystemId: number = 0;
  private parameterTargetKey: string = '';
  private pendingParameterRestarts: Set<string> = new Set<string>();
  private parameterDialogId: number | undefined;
  private parameterImportDialogId: number | undefined;

  aboutToAppear(): void {
    this.disposed = false;
    this.readSettings();
    try {
      const subscriber = commonEventManager.createSubscriberSync({
        events: [commonEventManager.Support.COMMON_EVENT_USB_DEVICE_ATTACHED,
          commonEventManager.Support.COMMON_EVENT_USB_DEVICE_DETACHED],
      });
      this.usbEvents = subscriber;
      commonEventManager.subscribe(subscriber, (error: BusinessError): void => {
        if (error && !this.disposed) {
          this.timeSyncStatus = this.text('无法监听 USB 插拔 · {0}', this.errorDetail(error));
        } else if (!error) {
          this.scheduleUsbTimeSync();
        }
      });
    } catch (error) {
      this.timeSyncStatus = this.text('无法监听 USB 插拔 · {0}', this.errorDetail(error as Error));
    }
  }

  onPageShow(): void {
    this.pageVisible = true;
    this.scheduleUsbTimeSync();
  }

  onPageHide(): void {
    this.pageVisible = false;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    if (this.timeSyncTimer !== undefined) {
      clearTimeout(this.timeSyncTimer);
      this.timeSyncTimer = undefined;
    }
    if (this.usbEvents) {
      const subscriber = this.usbEvents;
      this.usbEvents = undefined;
      try {
        commonEventManager.unsubscribe(subscriber);
      } catch {
        // The event service may already be unavailable as the window closes.
      }
    }
    this.logCancellation.cancelled = true;
    this.logWorker?.cancel();
    this.vehicleCancellation.cancelled = true;
    void this.closeSession();
  }

  private errorDetail(error: Error): string {
    const code = (error as BusinessError).code;
    return code ? `[${code}] ${error.message}` : error.message;
  }

  private text(source: string, ...args: TextArgument[]): string {
    return translateFor(this.uiLanguage, source, ...args);
  }

  private appSettings(): preferences.Preferences {
    if (!this.settings) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.settings = preferences.getPreferencesSync(context, { name: UI_PREFERENCES });
    }
    return this.settings;
  }

  private readSettings(): void {
    try {
      const language = this.appSettings().getSync(UI_LANGUAGE_KEY, UiLanguage.Chinese);
      this.uiLanguage = language === UiLanguage.English ? UiLanguage.English : UiLanguage.Chinese;
      setUiLanguage(this.uiLanguage);
    } catch {
      // Keep the default language if the preferences are unavailable.
    }
  }

  private async chooseLanguage(language: UiLanguage): Promise<void> {
    this.settingsVisible = false;
    if (this.uiLanguage === language) {
      return;
    }
    this.uiLanguage = language;
    setUiLanguage(language);
    this.updateParameterGroups();
    this.updateParameterRows();
    try {
      const settings = this.appSettings();
      settings.putSync(UI_LANGUAGE_KEY, language);
      await settings.flush();
    } catch {
      this.getUIContext().getPromptAction().showToast({ message: this.text('无法保存界面语言。') });
    }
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
    this.log(this.text('错误 · {0}', this.status));
  }

  private async copyDiagnostics(): Promise<void> {
    const lines: string[] = [this.status || this.text('选择项目目录或 .px4 文件。')];
    if (this.sourceName) {
      lines.push(this.text('来源：{0}', this.sourceName));
    }
    if (this.firmwarePath) {
      lines.push(this.text('固件：{0} · {1}', this.firmwarePath, this.firmwareDetail()));
    }
    if (this.downloadedLogUri) {
      lines.push(this.text('日志文件：{0}', this.downloadedLogUri));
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
      this.getUIContext().getPromptAction().showToast({ message: this.text('已复制诊断信息') });
    } catch {
      this.getUIContext().getPromptAction().showToast({ message: this.text('复制失败，请选中日志文字后重试') });
    }
  }

  private async toggleAbout(): Promise<void> {
    this.settingsVisible = false;
    this.aboutVisible = !this.aboutVisible;
    if (this.aboutVisible && !this.appVersion) {
      try {
        const bundle = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
        this.appVersion = bundle.versionName;
      } catch {
        this.appVersion = this.text('暂不可用');
      }
    }
  }

  private async openAboutLink(url: string): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await context.openLink(url, { appLinkingOnly: false });
      this.aboutVisible = false;
    } catch {
      this.getUIContext().getPromptAction().showToast({ message: this.text('无法打开链接。') });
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
        options.fileSuffixFilters = [this.text('PX4 固件|.px4')];
      }
      const uris = await new picker.DocumentViewPicker(context).select(options);
      if (uris.length === 0) {
        return;
      }
      this.sourceUri = uris[0];
      this.sourceName = new fileUri.FileUri(uris[0]).name || this.text('所选目录');
      this.projectSource = project;
      this.progress = 0;
      this.logText = '';
      this.firmwarePath = '';
      this.firmwareInfo = undefined;
      await this.loadSource();
      this.setStatus(this.text('固件已就绪。连接飞控后点击开始烧录。'));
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
    this.firmwareInfo = undefined;
    try {
      if (this.sourceUri) {
        await this.loadSource();
        this.setStatus(this.text('固件已就绪。'));
      }
    } catch (error) {
      this.setFailure(error as Error);
    } finally {
      this.busy = false;
    }
  }

  private async loadSource(): Promise<SelectedFirmware> {
    const selection = await readSelectedFirmware(this.sourceUri, this.projectSource, FIRMWARE_TARGETS[this.targetIndex]);
    this.firmwarePath = selection.displayPath;
    this.firmwareInfo = selection.firmware.metadata;
    return selection;
  }

  private firmwareDetail(): string {
    const meta = this.firmwareInfo;
    return meta ? this.text('板号 {0} · {1} 字节 · {2}', meta.board_id, meta.image_size.toLocaleString(),
      meta.git_identity ?? this.text('无构建标识')) : '';
  }

  private usbOption(device: Readonly<usbManager.USBDevice>): PortOption {
    return {
      key: `usb:${device.busNum}:${device.devAddress}:${device.name}`,
      usbDevice: device,
    };
  }

  private portLabel(port?: PortOption): string {
    if (!port) {
      return '';
    }
    const device = port.usbDevice;
    if (device) {
      const product = device.productName || this.text('PX4 飞控');
      const vendorId = device.vendorId.toString(16).padStart(4, '0').toUpperCase();
      const productId = device.productId.toString(16).padStart(4, '0').toUpperCase();
      return this.text('{0}（USB 直连 · {1}:{2} · {3}/{4}）', product, vendorId, productId,
        device.busNum, device.devAddress);
    }
    if (port.systemPort) {
      return this.text('{0}（系统串口）', port.systemPort.portInfo.portName);
    }
    return this.text('{0}（旧版 USB 串口 · {1}）', port.legacyName ?? '', port.legacyId ?? '');
  }

  private async scanPorts(): Promise<void> {
    const options: PortOption[] = [];
    const scan: string[] = [];
    try {
      const devices = findPx4Devices();
      for (const device of devices) {
        options.push(this.usbOption(device));
      }
      scan.push(this.text('PX4 USB 直连：{0} 个', devices.length));
    } catch (error) {
      scan.push(this.text('USB 直连枚举：{0}', this.errorDetail(error as Error)));
    }
    try {
      const systemPorts = await serial.getSerialPortList();
      let count = 0;
      for (const port of systemPorts) {
        const info = port.portInfo;
        if (info.vendorId !== undefined || info.portName.includes('ttyACM')) {
          options.push({ key: `system:${info.portName}`, systemPort: port });
          count++;
        }
      }
      scan.push(this.text('系统 USB 串口：{0} 个', count));
    } catch (error) {
      scan.push(this.text('系统串口枚举：{0}', this.errorDetail(error as Error)));
    }
    try {
      const legacyPorts = serialManager.getPortList();
      for (const port of legacyPorts) {
        options.push({
          key: `legacy:${port.deviceName}:${port.portId}`,
          legacyName: port.deviceName,
          legacyId: port.portId,
        });
      }
      scan.push(this.text('旧版 USB 串口：{0} 个', legacyPorts.length));
    } catch (error) {
      scan.push(this.text('旧版 USB 串口枚举：{0}', this.errorDetail(error as Error)));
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
        throw new Error(this.text('手动选择的端口已断开。请刷新并重新选择，或切回自动连接。'));
      }
      return selected;
    }

    const usb = this.ports.filter(port => port.usbDevice !== undefined);
    if (usb.length === 1) {
      return usb[0];
    }
    if (usb.length > 1) {
      throw new Error(this.text('找到多块 PX4 飞控。请拔掉其他飞控，或在连接设置中指定端口。'));
    }
    const matching = this.ports.filter(port =>
      isSupportedPx4UsbId(port.systemPort?.portInfo.vendorId, port.systemPort?.portInfo.productId));
    if (matching.length === 1) {
      return matching[0];
    }
    throw new Error(this.text('未找到唯一可自动匹配的 PX4 飞控。请检查 USB 数据线，或在连接设置中指定端口。'));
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
    throw new Error(this.text('所选端口已失效。'));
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
      throw new Error(this.text('应用窗口已关闭。'));
    }
    this.session = session;
    return session;
  }

  private scheduleUsbTimeSync(): void {
    if (!this.pageVisible || this.disposed || this.timeSyncTimer !== undefined) {
      return;
    }
    this.timeSyncTimer = setTimeout((): void => {
      this.timeSyncTimer = undefined;
      void this.syncNewUsbDevice();
    }, 250);
  }

  private async syncNewUsbDevice(): Promise<void> {
    if (!this.pageVisible || this.disposed) {
      return;
    }
    if (this.busy) {
      if (!this.vehicleWatching) {
        this.scheduleUsbTimeSync();
      }
      return;
    }
    let port: PortOption | undefined;
    try {
      const ports = findPx4Devices().map(device => this.usbOption(device));
      if (this.timeSyncUsbKey && !ports.some(port => port.key === this.timeSyncUsbKey)) {
        this.timeSyncUsbKey = '';
        this.timeSyncStatus = '';
      }
      if (this.vehicleAutoUsbKey && !ports.some(candidate => candidate.key === this.vehicleAutoUsbKey)) {
        this.vehicleAutoUsbKey = '';
      }
      port = this.manualPortKey ? ports.find(candidate => candidate.key === this.manualPortKey) :
        (ports.length === 1 ? ports[0] : undefined);
    } catch (error) {
      this.timeSyncStatus = this.text('授时失败 · {0}', this.errorDetail(error as Error));
      return;
    }
    if (!port?.usbDevice || isUsbBootloader(port.usbDevice)) {
      return;
    }
    if (this.activeTabIndex === VEHICLE_TAB) {
      if (port.key !== this.vehicleAutoUsbKey) {
        this.startVehicleMonitor(port);
      }
      return;
    }
    if (port.key === this.timeSyncUsbKey) {
      return;
    }
    this.busy = true;
    try {
      await this.syncTimeOnPort(port);
    } finally {
      this.busy = false;
    }
  }

  private async syncTimeOnPort(port: PortOption): Promise<void> {
    if (port.usbDevice) {
      this.timeSyncUsbKey = port.key;
    }
    this.timeSyncStatus = this.text('正在连接 PX4 并等待 MAVLink 心跳…');
    try {
      const session = await this.connectPort(port);
      try {
        this.timeSyncStatus = await synchronizePx4Time(session);
      } finally {
        await this.closeSession();
      }
    } catch (error) {
      this.timeSyncStatus = this.text('授时失败 · {0}', this.errorDetail(error as Error));
    }
  }

  private async syncTimeNow(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      await this.scanPorts();
      const port = this.pickPort(this.manualPortKey);
      if (port.usbDevice && isUsbBootloader(port.usbDevice)) {
        this.timeSyncStatus = this.text('飞控处于引导程序。进入 PX4 运行态后即可授时。');
        return;
      }
      await this.syncTimeOnPort(port);
    } catch (error) {
      this.timeSyncStatus = this.text('授时失败 · {0}', this.errorDetail(error as Error));
    } finally {
      this.busy = false;
    }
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

    this.setStatus(this.text('正在请求飞控进入引导程序…'));
    this.log(this.text('检测到 PX4 正在运行，等待 MAVLink 心跳。'));
    const session = await this.connectPort(port);
    try {
      await requestBootloader(session);
    } finally {
      await this.closeSession();
    }

    this.setStatus(this.text('等待飞控以引导程序模式重新连接…'));
    this.log(this.text('已发送引导程序重启请求，等待 USB 重新枚举。'));
    const reconnected = await this.waitForUsb(usb, true, 12000);
    if (!reconnected) {
      throw new Error(this.text('未找到重新枚举的引导程序。请检查 USB 连接，刷新后再试。'));
    }
    const next = this.usbOption(reconnected);
    this.log(this.text('已找到 {0}', this.portLabel(next)));
    await this.connectPort(next);
    return next;
  }

  private logBoard(board: BoardInfo): void {
    const used = (100 * this.bytesToWrite / board.flashSize).toFixed(1);
    this.log(this.text('Found board {0} · 修订 {1} · Bootloader {2}', board.id, board.revision, board.protocol));
    this.log(this.text('Flash：{0} 字节 · 镜像写入 {1} 字节（{2}%）', board.flashSize.toLocaleString(), this.bytesToWrite.toLocaleString(), used));
  }

  private logProgress(phase: FlashPhase, percent: number, bytes: number, crc?: number): void {
    if (phase === FlashPhase.Erase) {
      this.setStatus(percent === 0 ? this.text('正在擦除 Flash…') : this.text('Flash 擦除完成。'));
      this.log(`Erase   ${percent}%`);
    } else if (phase === FlashPhase.Program) {
      this.progress = percent;
      this.setStatus(this.text('正在写入固件 · {0}%', percent));
      const mark = Math.floor(percent / 10);
      if (mark !== this.lastProgramMark) {
        this.lastProgramMark = mark;
        this.log(this.text('Program {0}% · {1} / {2} 字节', percent, bytes.toLocaleString(), this.bytesToWrite.toLocaleString()));
      }
    } else if (phase === FlashPhase.Verify) {
      this.setStatus(percent === 0 ? this.text('正在校验 Flash CRC…') : this.text('Flash CRC 校验通过。'));
      this.log(crc === undefined ? `Verify  ${percent}%` :
        `Verify  ${percent}% · CRC 0x${crc.toString(16).padStart(8, '0')}`);
    } else {
      this.setStatus(percent === 0 ? this.text('正在重启飞控…') : this.text('飞控已确认重启命令。'));
      this.log(percent === 0 ? 'Rebooting…' : this.text('Reboot  已确认'));
    }
  }

  private async flash(): Promise<void> {
    if (!this.sourceUri || this.busy) {
      return;
    }
    this.busy = true;
    let phase = this.text('读取固件');
    try {
      const selected = await this.loadSource();
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: this.text('确认烧录'),
        message: this.text('将擦除匹配飞控的应用固件区，并写入 {0}。请断开飞行电池，只用 USB 供电。', selected.filename),
        buttons: [
          { text: this.text('取消'), color: '#475569' },
          { text: this.text('开始烧录'), color: ACCENT },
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
      this.log(this.firmwareDetail());
      let loggedPortKey = '';
      const connected = await retryFor(FLASH_CONNECT_RETRY_MS, 250, async (): Promise<PortOption> => {
        try {
          phase = this.text('查找飞控');
          this.setStatus(this.text('正在查找匹配的飞控…'));
          await this.scanPorts();
          const port = this.pickPort(this.manualPortKey);
          if (port.key !== loggedPortKey) {
            this.log(this.text('Port：{0}', this.portLabel(port)));
            loggedPortKey = port.key;
          }

          phase = this.text('连接引导程序');
          return await this.connectBootloader(port);
        } catch (error) {
          await this.closeSession();
          throw error as Error;
        }
      }, (error: Error): void => {
        if (this.disposed) {
          throw error;
        }
        this.setStatus(this.text('连接未成功，将在 5 秒重试窗口内继续尝试…'));
        this.log(this.text('连接重试 · {0}', this.errorDetail(error)));
      });
      const session = this.session;
      if (!session) {
        throw new Error(this.text('引导程序连接已关闭。'));
      }
      phase = this.text('烧录固件');
      this.setStatus(this.text('正在读取板号和 Flash 容量…'));
      await new Px4Bootloader(session).flash(selected.firmware,
        (stage: FlashPhase, percent: number, bytes: number, crc?: number): void => {
          this.logProgress(stage, percent, bytes, crc);
        }, (board: BoardInfo): void => {
          this.logBoard(board);
        });
      await this.closeSession();

      if (connected.usbDevice) {
        this.setStatus(this.text('校验通过，等待飞控重新连接…'));
        try {
          const running = await this.waitForUsb(connected.usbDevice, false, 6000);
          this.log(running ? this.text('重连：{0}', this.portLabel(this.usbOption(running))) :
            this.text('等待结束，暂未检测到重启后的 USB 设备。'));
          if (running && !this.disposed) {
            await this.syncTimeOnPort(this.usbOption(running));
            this.log(this.timeSyncStatus);
          }
        } catch (error) {
          this.log(this.text('重连检查：{0}', this.errorDetail(error as Error)));
        }
      }

      this.setStatus(this.text('烧录完成，CRC 校验通过，飞控已确认重启命令。'));
      this.log(this.text('Upload 完成 · {0} 秒', ((Date.now() - start) / 1000).toFixed(1)));
    } catch (error) {
      this.setFailure(new Error(this.text('{0}失败。\n{1}', phase, this.errorDetail(error as Error))));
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
      this.setStatus(this.text('等待 PX4 心跳，准备请求进入引导程序…'));
      const session = await this.connectPort(port);
      await requestBootloader(session);
      this.setStatus(this.text('已发送进入引导程序的请求。设备重新连接后，刷新并选择新端口。'));
      this.log(this.text('Port：{0} · 已发送引导程序重启请求', this.portLabel(port)));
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
      throw new Error(this.text('飞控当前处于引导程序。请先重启进入 PX4 运行态。'));
    }
    this.log(this.text('Port：{0}', this.portLabel(port)));
    return port;
  }

  private startVehicleMonitor(selected?: PortOption): void {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.progress = 0;
    this.vehicleWatching = true;
    this.vehicleConnected = false;
    this.vehicleStatus = undefined;
    this.vehiclePort = undefined;
    this.vehicleTimeStatus = '';
    this.vehicleConnectionStatus = this.text('正在等待 PX4 MAVLink 心跳…');
    this.vehicleCancellation = { cancelled: false };
    this.vehicleTask = this.runVehicleMonitor(this.vehicleCancellation, selected);
  }

  private async runVehicleMonitor(cancellation: Cancellation, selected?: PortOption): Promise<void> {
    try {
      const port = selected ?? await this.selectMavlinkPort();
      if (port.usbDevice) {
        this.vehicleAutoUsbKey = port.key;
      }
      if (cancellation.cancelled) {
        return;
      }
      let session: HarmonyTransport;
      try {
        session = await this.connectPort(port, true);
      } catch (error) {
        if (!port.usbDevice || cancellation.cancelled || this.disposed || !usbManager.hasRight(port.usbDevice.name)) {
          throw error as Error;
        }
        session = await this.connectPort(port);
      }
      await monitorPx4Vehicle(session, cancellation, (status: Px4VehicleStatus): void => {
        this.vehicleStatus = status;
        if (!this.vehicleConnected) {
          this.vehiclePort = port;
          this.vehicleConnected = true;
        }
      }, (result: string): void => {
        this.timeSyncStatus = result;
        this.vehicleTimeStatus = result;
        if (port.usbDevice) {
          this.timeSyncUsbKey = port.key;
        }
      });
    } catch (error) {
      if (!cancellation.cancelled) {
        this.vehicleConnectionStatus = this.errorDetail(error as Error);
      }
    } finally {
      try {
        await this.closeSession();
      } catch (error) {
        if (!cancellation.cancelled && this.vehicleConnected) {
          this.vehicleConnectionStatus = this.errorDetail(error as Error);
        }
      } finally {
        if (cancellation.cancelled) {
          this.vehicleConnectionStatus = this.text('已断开飞控。');
        }
        this.vehicleConnected = false;
        this.vehicleWatching = false;
        this.vehicleTask = undefined;
        this.busy = false;
        this.scheduleUsbTimeSync();
      }
    }
  }

  private async switchTab(index: number): Promise<void> {
    const previous = this.activeTabIndex;
    this.activeTabIndex = index;
    if (index !== VEHICLE_TAB && this.vehicleTask) {
      this.vehicleCancellation.cancelled = true;
      await this.vehicleTask;
    }
    if (this.activeTabIndex === VEHICLE_TAB && index === VEHICLE_TAB && previous !== VEHICLE_TAB) {
      this.vehicleAutoUsbKey = '';
      this.scheduleUsbTimeSync();
    }
    if (this.activeTabIndex === LOG_TAB && this.px4Logs.length === 0 && !this.busy && !this.disposed) {
      await this.refreshLogs();
    }
  }

  private async copyVehicleMessages(): Promise<void> {
    const messages = this.vehicleStatus?.messages ?? [];
    const lines = messages.slice().reverse().map(message =>
      `${new Date(message.time).toLocaleTimeString()} [${statusMessageLevel(message.severity)}] ${message.text}`);
    if (lines.length > 0) {
      await this.copyDiagnosticText(lines.join('\n'));
    }
  }

  private async connectLogClient(port: PortOption): Promise<MavlinkFtpClient> {
    this.setStatus(this.text('正在等待 PX4 MAVLink 心跳…'));
    const session = await this.connectPort(port);
    if (session instanceof UsbCdc) {
      this.log(this.text('USB 接收模式 · {0}', usbLogReadModeLabel(UsbLogReadMode.Bulk)));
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
    this.logTitle = this.text('日志下载');
    this.logText = '';
    this.downloadedLogUri = '';
    this.px4Logs = [];
    this.logListPort = undefined;
    this.selectedLogPaths = [];
    this.logCancellation = { cancelled: false };
    try {
      const port = await this.selectMavlinkPort();
      const client = await this.connectLogClient(port);
      this.setStatus(this.text('正在读取 SD 卡日志目录…'));
      this.px4Logs = await client.listLogFiles();
      this.logListPort = port;
      this.setStatus(this.px4Logs.length > 0 ?
        this.text('发现 {0} 个 ULog 日志。请勾选一个或多个日志。', this.px4Logs.length) :
        this.text('未发现 ULog 日志。请确认 SD 卡已安装，并且飞行日志已经正常关闭。'));
      this.log(this.text('Logs：{0} 个', this.px4Logs.length));
    } catch (error) {
      this.setFailure(new Error(this.text('日志浏览失败。\n{0}', this.errorDetail(error as Error))));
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
        title: this.text('清空全部日志？'),
        message: this.text('将永久删除 {0} 的 SD 卡飞行日志，包括未勾选的日志。此操作无法撤销。', this.portLabel(listedPort)),
        buttons: [
          { text: this.text('取消'), color: '#475569' },
          { text: this.text('清空全部'), color: '#B91C1C' },
        ],
      });
      if (result.index !== 1 || this.disposed) {
        return;
      }

      this.progress = 0;
      this.logText = '';
      this.logTitle = this.text('日志清空');
      this.logListPort = undefined;
      this.logCancellation = { cancelled: false };
      const port = await this.selectMavlinkPort();
      if (port.key !== listedPort.key) {
        throw new Error(this.text('当前飞控与列表来源不同，请刷新日志列表后再清空。'));
      }
      const client = await this.connectLogClient(port);
      this.setStatus(this.text('正在清空并核对 SD 卡日志…'));
      const erased = await client.eraseAllLogs(this.logCancellation);
      this.px4Logs = erased.logs;
      this.selectedLogPaths = [];
      this.logListPort = port;
      if (erased.remainingFiles > 0) {
        this.setFailure(new Error(this.text('清空未完成。SD 卡日志目录仍有 {0} 个文件。', erased.remainingFiles)));
      } else {
        this.setStatus(this.text('全部日志已清空，已核对 SD 卡日志目录。'));
        this.log(this.status);
      }
    } catch (error) {
      this.setFailure(new Error(this.text('未能确认日志清空结果。请刷新列表核对。\n{0}', this.errorDetail(error as Error))));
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
    return this.text('{0} 字节', bytes);
  }

  private formatRemainingTime(seconds: number): string {
    const rounded = Math.ceil(seconds);
    const hours = Math.floor(rounded / 3600);
    const minutes = Math.floor(rounded / 60) % 60;
    const remainder = rounded % 60;
    if (hours > 0) {
      return this.text('{0} 小时 {1} 分 {2} 秒', hours, minutes, remainder);
    }
    if (minutes > 0) {
      return this.text('{0} 分 {1} 秒', minutes, remainder);
    }
    return this.text('{0} 秒', remainder);
  }

  private cancelLogDownload(): void {
    if (!this.downloadingLog) {
      return;
    }
    this.logCancellation.cancelled = true;
    this.logWorker?.cancel();
    this.setStatus(this.text('正在取消批量下载…'));
  }

  private async downloadLogsOnPort(port: PortOption, files: Px4LogFile[], uris: string[],
    report: (event: LogDownloadEvent) => void): Promise<void> {
    const device = port.usbDevice;
    if (device && this.usbLogReadMode !== UsbLogReadMode.Bulk) {
      this.setStatus(this.text('正在准备 USB 下载…'));
      await UsbCdc.ensureAccess(device.name);
      if (this.logCancellation.cancelled) {
        throw new Error(this.text('日志下载已取消。'));
      }
      const job = new UsbLogDownloadWorker();
      this.logWorker = job;
      this.log(this.text('USB 接收模式 · {0} · 独立工作线程', usbLogReadModeLabel(this.usbLogReadMode)));
      try {
        await job.run({
          name: device.name,
          bus: device.busNum,
          address: device.devAddress,
          mode: this.usbLogReadMode,
          language: this.uiLanguage,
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
      throw new Error(this.text('日志下载已取消。'));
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
        const time = logStartTime(file.relativePath)?.replace(/[ :]/g, '_') ?? this.text('未知');
        fileNames.push(`log ${index + 1}-${time}.ulg`);
      }
    });
    if (files.length === 0) {
      return;
    }
    this.busy = true;
    this.downloadingLog = false;
    this.progress = 0;
    this.logTitle = this.text('日志下载');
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
        throw new Error(this.text('保存选择器返回 {0} 个文件，但选择了 {1} 个日志。', uris.length, files.length));
      }
      this.downloadingLog = true;
      this.log(this.text('Batch：{0} 个日志', files.length));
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
        let remaining = this.text('预计剩余时间计算中');
        if (overall >= totalBytes) {
          remaining = this.text('正在校验并保存文件');
        } else if (bytesPerSecond > 0 && elapsed >= 1) {
          remaining = this.text('预计还需 {0}', this.formatRemainingTime((totalBytes - overall) / bytesPerSecond));
        }
        this.progress = percent;
        this.setStatus(this.text('正在下载 {0}/{1}：{2} · 批量平均 {3} KiB/s · {4}\n当前文件 {5} / {6}（{7} / {8} 字节） · {9}% · 批量总进度 {10}%',
          activeIndex + 1, files.length, file.relativePath, (bytesPerSecond / 1024).toFixed(1), remaining, this.formatBytes(fileBytes), this.formatBytes(file.size), fileBytes.toLocaleString(), file.size.toLocaleString(), filePercent, percent));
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
      this.setStatus(this.text('批量下载完成：{0} 个日志 · {1}', files.length, this.formatBytes(totalBytes)));
    } catch (error) {
      if (this.logCancellation.cancelled) {
        this.setStatus(this.text('批量下载已取消，已完成 {0}/{1} 个；当前文件可能不完整。', completedCount, files.length));
        this.log(this.text('Download 已取消 · 当前文件可能不完整'));
      } else {
        this.setFailure(new Error(this.text('批量下载失败，已完成 {0}/{1} 个；当前文件可能不完整。\n{2}', completedCount, files.length, this.errorDetail(error as Error))));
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
    const automatic: SelectOption = { value: this.text('自动匹配飞控') };
    const choices = this.ports.map((port): SelectOption => ({ value: this.portLabel(port) }));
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

  private updateParameterGroups(): void {
    this.parameterGroups = Array.from(new Set(this.parameters.map(item =>
      parameterGroup(this.parameterMetadata.get(item.name))))).sort();
    if (!this.parameterGroups.includes(this.parameterGroupChoice)) {
      this.parameterGroupChoice = '';
    }
  }

  private parameterGroupOptions(): SelectOption[] {
    const all: SelectOption = { value: this.text('全部分组') };
    return [all].concat(this.parameterGroups.map((group): SelectOption => ({ value: group })));
  }

  private parameterDisplayValue(parameter: Px4Parameter, value: number): string {
    const number = formatParameterValue(value, parameter.type);
    const choices = this.parameterMetadata.get(parameter.name)?.values;
    if (choices) {
      const index = parameterChoiceIndex(choices, value, parameter.type === Px4ParameterType.Float32);
      if (index >= 0) {
        return `${number} · ${choices[index].description}`;
      }
    }
    return number;
  }

  private draftParameterValue(): number {
    try {
      return this.selectedParameter ? parseParameterInput(this.parameterInput, this.selectedParameter.type) : NaN;
    } catch {
      return NaN;
    }
  }

  private parameterValueOptions(): SelectOption[] {
    return (this.selectedParameterInfo?.values ?? []).map((choice): SelectOption =>
      ({ value: `${choice.value} · ${choice.description}` }));
  }

  private draftParameterChoice(): number {
    return parameterChoiceIndex(this.selectedParameterInfo?.values ?? [], this.draftParameterValue(),
      this.selectedParameter?.type === Px4ParameterType.Float32);
  }

  private chooseParameterValue(index: number): void {
    const choice = this.selectedParameterInfo?.values?.[index];
    if (choice && this.selectedParameter) {
      this.parameterInput = formatParameterValue(choice.value, this.selectedParameter.type);
      this.parameterEditError = '';
    }
  }

  private chooseParameterBit(index: number, enabled: boolean): void {
    const value = this.draftParameterValue();
    if (Number.isInteger(value)) {
      this.parameterInput = setParameterBit(value, index, enabled).toString();
      this.parameterEditError = '';
    }
  }

  private async loadParameterMetadata(client: MavlinkParameterClient): Promise<void> {
    if (this.disposed) {
      return;
    }
    const report = (message: string): void => {
      this.parameterMetadataReport = this.parameterMetadataReport ?
        `${this.parameterMetadataReport}\n${message}` : message;
    };
    this.setStatus(this.text('正在读取飞控参数说明…'));
    try {
      const data = await client.readMetadata((bytes: Uint8Array) => this.decodeMetadata(bytes), report);
      report(this.text('正在解析板载参数说明。'));
      this.useParameterMetadata(this.decodeMetadata(data), '飞控固件');
      report(this.text('板载说明已加载 · 匹配 {0}/{1} 项参数。', this.parameterMetadataCount, this.parameterCount));
      return;
    } catch (error) {
      report(this.text('板载说明读取失败 · {0}', this.errorDetail(error as Error)));
    }
    if (this.disposed) {
      return;
    }
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const data = await context.resourceManager.getRawFileContent('px4-parameters.json');
      this.useParameterMetadata(this.decodeMetadata(data), 'PX4 官方参考库');
      report(this.text('官方参考库已加载 · 匹配 {0}/{1} 项参数。', this.parameterMetadataCount, this.parameterCount));
    } catch (error) {
      report(this.text('官方参考库读取失败 · {0}', this.errorDetail(error as Error)));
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
      throw new Error(this.text('说明文件中没有匹配的参数。'));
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
    this.setStatus(this.text('正在等待 PX4 MAVLink 心跳…'));
    const session = await this.connectPort(port, true);
    return new MavlinkParameterClient(session, port.usbDevice ? 16 * 1024 : 1024, () => {
      if (this.disposed) {
        throw new Error(this.text('应用窗口已关闭。'));
      }
    }, (message: string): void => { this.log(message); });
  }

  private async connectParameterTarget(): Promise<MavlinkParameterClient> {
    const port = await this.selectMavlinkPort();
    if (port.key !== this.parameterPortKey) {
      throw new Error(this.text('当前连接和参数列表的来源不同。'));
    }
    const client = await this.parameterClient(port);
    await client.connect(this.parameterSystemId);
    return client;
  }

  private rememberParameterRestart(parameter: Px4Parameter): void {
    if (this.parameterTargetKey && this.parameterMetadata.get(parameter.name)?.rebootRequired) {
      this.pendingParameterRestarts.add(this.parameterTargetKey);
      this.parameterRestartPending = true;
    }
  }

  private async restartParameterTarget(): Promise<void> {
    if (this.busy || !this.parameterPortKey) {
      return;
    }
    this.busy = true;
    let sent = false;
    try {
      const decision = await this.getUIContext().getPromptAction().showDialog({
        title: this.text('重启飞控'),
        message: this.text('{0}\n系统 ID {1}', this.portLabel(this.parameterDevice), this.parameterSystemId),
        buttons: [{ text: this.text('取消'), color: MUTED }, { text: this.text('重启'), color: ACCENT }],
      });
      if (decision.index !== 1 || this.disposed) {
        return;
      }
      const port = await this.selectMavlinkPort();
      if (port.key !== this.parameterPortKey) {
        throw new Error(this.text('当前连接和参数列表的来源不同。'));
      }
      const systemId = this.parameterSystemId;
      const session = await this.connectPort(port);
      const before = await requestFirmwareReboot(session, systemId, !port.usbDevice);
      sent = true;
      this.parameterPortKey = '';
      this.progress = 0;
      this.logTitle = this.text('参数');
      this.setStatus(this.text('已发送重启命令，等待原飞控重新连接…'));
      await this.closeSession();
      if (port.usbDevice) {
        const running = await this.waitForUsb(port.usbDevice, false, 12000);
        if (!running) {
          throw new Error(this.text('未检测到原飞控重新枚举。'));
        }
        const reconnected = this.usbOption(running);
        if (this.manualPortKey === port.key) {
          this.manualPortKey = reconnected.key;
        }
        await confirmFirmwareHeartbeat(await this.connectPort(reconnected), systemId, false);
      } else {
        await new Promise<void>(resolve => setTimeout(resolve, 1200));
        const after = await retryFor(8000, 250, async (): Promise<number | undefined> => {
          await this.scanPorts();
          const current = this.ports.find(candidate => candidate.key === port.key);
          if (!current) {
            throw new Error(this.text('等待原串口重新出现。'));
          }
          try {
            return await confirmFirmwareHeartbeat(await this.connectPort(current), systemId, true, 1500);
          } finally {
            await this.closeSession();
          }
        }, (): void => {});
        if (before === undefined || after === undefined || after >= before) {
          throw new Error(this.text('已重新收到心跳，但未能通过飞控运行时间确认重启。'));
        }
      }
      this.pendingParameterRestarts.delete(this.parameterTargetKey);
      this.parameterRestartPending = false;
      this.setStatus(this.text('已确认原飞控重启并重新连接。请重新读取参数。'));
    } catch (error) {
      const message = this.errorDetail(error as Error);
      this.setFailure(new Error(sent ? this.text('重启命令已发送，重启未确认 · {0}', message) : this.text('重启失败 · {0}', message)));
    } finally {
      try {
        await this.closeSession();
      } finally {
        this.busy = false;
      }
    }
  }

  private async refreshParameters(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.progress = 0;
    this.logTitle = this.text('参数');
    this.logText = '';
    this.selectedParameter = undefined;
    this.selectedParameterInfo = undefined;
    this.parameterPortKey = '';
    this.parameterRestartPending = false;
    this.parameterDevice = undefined;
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
      this.setStatus(this.text('正在请求 PX4 参数列表…'));
      let lastUpdate = 0;
      this.parameters = await client.list((received: number, total: number) => {
        const now = Date.now();
        if (now - lastUpdate >= 150) {
          lastUpdate = now;
          this.progress = Math.min(99, Math.floor(100 * received / total));
          this.setStatus(this.text('正在读取参数 · {0} / {1} 项', received, total));
        }
      });
      this.parameterSystemId = systemId;
      this.parameterPortKey = port.key;
      const serialNumber = port.usbDevice?.serial;
      const identity = serialNumber && serialNumber !== '0' ? `usb-serial:${serialNumber}` : port.key;
      this.parameterTargetKey = `${identity}/${systemId}`;
      this.parameterRestartPending = this.pendingParameterRestarts.has(this.parameterTargetKey);
      this.parameterDevice = port;
      this.parameterCount = this.parameters.length;
      await this.loadParameterMetadata(client);
      this.updateParameterGroups();
      this.updateParameterRows();
      this.progress = 100;
      this.setStatus(this.text('已读取 {0} 项 PX4 参数 · {1}',
        this.parameterCount, this.parameterMetadataCount > 0 ?
        this.text('{0}说明覆盖 {1} 项', this.text(this.parameterMetadataSource), this.parameterMetadataCount) :
        this.text('没有可用的参数说明')));
    } catch (error) {
      this.setFailure(new Error(this.text('读取参数失败。\n{0}', this.errorDetail(error as Error))));
    } finally {
      await this.closeSession();
      this.busy = false;
    }
  }

  private async saveParameterFile(): Promise<void> {
    if (this.busy || !this.parameterPortKey || this.parameters.length === 0) {
      return;
    }
    this.busy = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const options = new picker.DocumentSaveOptions();
      const stamp = new Date().toISOString().slice(0, 19).replace(/[:T]/g, '-') + 'Z';
      options.newFileNames = [`px4-params-${this.parameterSystemId}-${stamp}.params`];
      options.fileSuffixChoices = [this.text('QGC 参数|.params')];
      const uris = await new picker.DocumentViewPicker(context).save(options);
      if (uris.length === 0 || this.disposed) {
        return;
      }
      await writeParameterDocument(uris[0], exportParameterFile(this.parameterSystemId, this.parameters));
      const name = new fileUri.FileUri(uris[0]).name || this.text('参数文件');
      this.setStatus(this.text('已导出全部 {0} 项参数 · {1}', this.parameters.length, name));
    } catch (error) {
      this.setFailure(new Error(this.text('参数导出失败 · {0}', this.errorDetail(error as Error))));
    } finally {
      this.busy = false;
    }
  }

  private async loadParameterFile(): Promise<void> {
    if (this.busy || !this.parameterPortKey || this.parameterImportPlan) {
      return;
    }
    this.busy = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      options.fileSuffixFilters = [this.text('参数文件|.params,.param,.txt')];
      const uris = await new picker.DocumentViewPicker(context).select(options);
      if (uris.length === 0 || this.disposed) {
        return;
      }
      const plan = planParameterImport(await readParameterDocument(uris[0]), this.parameters);
      if (this.disposed) {
        return;
      }
      this.parameterImportFileName = new fileUri.FileUri(uris[0]).name || this.text('参数文件');
      this.parameterImportRows.replace(plan.changes);
      this.parameterImportPlan = plan;
      this.parameterImportDialogId = await this.getUIContext().getPromptAction().openCustomDialog({
        builder: () => { this.parameterImportDialog(); },
        alignment: DialogAlignment.Center,
        width: Math.min(580, Math.max(280, this.parameterPageWidth - 28)),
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
          this.parameterImportDialogId = undefined;
          this.parameterImportPlan = undefined;
          this.parameterImportRows.replace([]);
        },
      });
    } catch (error) {
      this.parameterImportPlan = undefined;
      this.parameterImportRows.replace([]);
      this.setFailure(new Error(this.text('参数文件加载失败 · {0}', this.errorDetail(error as Error))));
    } finally {
      this.busy = false;
    }
  }

  private closeParameterImport(): void {
    if (this.parameterImportDialogId !== undefined) {
      this.getUIContext().getPromptAction().closeCustomDialog(this.parameterImportDialogId);
    }
  }

  private async copySkippedParameters(): Promise<void> {
    const skipped = this.parameterImportPlan?.skipped ?? [];
    if (skipped.length > 0) {
      await this.copyDiagnosticText(skipped.map(item => `${item.name}\t${item.reason}`).join('\n'));
    }
  }

  private async applyParameterImport(): Promise<void> {
    const plan = this.parameterImportPlan;
    if (this.busy || !this.parameterPortKey || !plan || plan.changes.length === 0) {
      return;
    }
    this.busy = true;
    this.importingParameters = true;
    this.parameterImportStopRequested = false;
    this.progress = 0;
    this.logTitle = this.text('参数');
    this.logText = '';
    const saved = new Map<string, Px4Parameter>();
    const total = plan.changes.length;
    let activeName = '';
    try {
      const client = await this.connectParameterTarget();
      for (const change of plan.changes) {
        if (this.parameterImportStopRequested || this.disposed) {
          break;
        }
        activeName = change.current.name;
        this.setStatus(this.text('正在写入 {0} · 已确认 {1} / {2} 项', activeName, saved.size, total));
        const confirmed = await client.write(change.current, change.value);
        saved.set(confirmed.name, confirmed);
        this.rememberParameterRestart(confirmed);
        this.progress = Math.floor(100 * saved.size / total);
        activeName = '';
      }
      if (saved.size === total) {
        this.setStatus(this.text('导入完成 · 已写入并回读 {0} 项 · 跳过 {1} 项', saved.size, plan.skipped.length));
      } else {
        this.setStatus(this.text('已停止导入 · 已写入并回读 {0} / {1} 项', saved.size, total));
      }
    } catch (error) {
      this.parameterPortKey = '';
      const affected = activeName ? this.text(' · {0} 未确认', activeName) : '';
      this.setFailure(new Error(this.text('导入中止 · 已回读 {0} / {1} 项{2}\n{3}\n请刷新参数核对飞控当前值。', saved.size, total, affected, this.errorDetail(error as Error))));
    } finally {
      if (saved.size > 0) {
        this.parameters = this.parameters.map(parameter => saved.get(parameter.name) ?? parameter);
        this.updateParameterRows();
      }
      try {
        await this.closeSession();
      } finally {
        this.importingParameters = false;
        this.busy = false;
      }
    }
    if (!this.disposed) {
      this.closeParameterImport();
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
        this.parameterEditError = this.text('参数值未变化。');
        return;
      }
      const oldValue = this.parameterDisplayValue(parameter, parameter.value);
      const newValue = this.parameterDisplayValue(parameter, requested);
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: this.text('确认写入参数'),
        message: `${this.portLabel(this.parameterDevice)}\n${parameter.name}\n${oldValue} → ${newValue}`,
        buttons: [
          { text: this.text('取消'), color: MUTED },
          { text: this.text('写入'), color: ACCENT },
        ],
      });
      if (result.index !== 1 || this.disposed) {
        return;
      }
      confirmed = true;
      this.progress = 0;
      this.logTitle = this.text('参数');
      this.logText = '';
      const client = await this.connectParameterTarget();
      this.setStatus(this.text('正在核对并写入 {0}…', parameter.name));
      const saved = await client.write(parameter, requested);
      this.rememberParameterRestart(saved);
      this.parameters = this.parameters.map(item => item.name === saved.name ? saved : item);
      this.updateParameterRows();
      this.selectedParameter = saved;
      this.parameterInput = formatParameterValue(saved.value, saved.type);
      this.progress = 100;
      this.setStatus(this.text('{0} 已写入并回读确认 · {1}', saved.name, this.parameterInput));
    } catch (error) {
      if (confirmed) {
        this.parameterPortKey = '';
      }
      const detail = this.errorDetail(error as Error);
      this.parameterEditError = confirmed ? this.text('{0}\n请重新读取参数，确认飞控上的当前值。', detail) : detail;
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
                Text(this.text('固件')).fontSize(21).fontWeight(FontWeight.Bold).fontColor(INK).margin({ right: 12 })
                Row({ space: 8 }) {
                  Text(this.text('目标板卡')).fontSize(13).fontColor(MUTED)
                  Select(FIRMWARE_TARGETS.map((target): SelectOption => ({ value: target.label })))
                    .selected(this.targetIndex)
                    .value(FIRMWARE_TARGETS[this.targetIndex].label)
                    .enabled(!this.busy)
                    .onSelect((index: number) => { void this.changeTarget(index); })
                }
              }.width('100%')
              Column({ space: 6 }) {
                Text(this.sourceName ? (this.projectSource ? this.text('项目目录 · {0}', this.sourceName) : this.text('固件文件 · {0}', this.sourceName)) : this.text('尚未选择固件'))
                  .fontSize(15).fontWeight(FontWeight.Medium).fontColor(this.sourceName ? INK : MUTED)
                  .copyOption(CopyOptions.LocalDevice)
                if (this.firmwarePath) {
                  if (this.projectSource) {
                    Text(this.firmwarePath).fontSize(13).fontColor(MUTED).copyOption(CopyOptions.LocalDevice)
                  }
                  Text(this.firmwareDetail()).fontSize(13).fontColor(MUTED)
                }
              }.width('100%').alignItems(HorizontalAlign.Start).padding(14)
                .backgroundColor(CANVAS).borderRadius(9)
              Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
                Button(this.text('选择项目目录')).type(ButtonType.Normal).enabled(!this.busy)
                  .onClick(() => { void this.pickSource(true); }).margin({ right: 8, bottom: 4 })
                Button(this.text('选择 .px4 文件')).type(ButtonType.Normal).enabled(!this.busy)
                  .onClick(() => { void this.pickSource(false); }).margin({ bottom: 4 })
              }.width('100%')
              Divider().color(LINE)
              Button(this.text('开始烧录')).type(ButtonType.Normal)
                .backgroundColor(this.sourceUri && !this.busy ? ACCENT : LINE)
                .fontColor(this.sourceUri && !this.busy ? SURFACE : MUTED).borderRadius(8)
                .enabled(!this.busy && this.sourceUri.length > 0)
                .onClick(() => { void this.flash(); })
            }.width('100%').alignItems(HorizontalAlign.Start).padding(18)
              .border({ width: 1, color: LINE }).borderRadius(14).backgroundColor(SURFACE)
          }
          GridCol({ span: { xs: 12, sm: 5 } }) {
            Column({ space: 14 }) {
              Text(this.text('飞控连接')).fontSize(21).fontWeight(FontWeight.Bold).fontColor(INK)
              if (this.showPorts) {
                Select(this.portOptions())
                  .selected(this.ports.findIndex(port => port.key === this.manualPortKey) + 1)
                  .value(this.manualPortKey ? (this.portLabel(this.manualPort()) || this.text('手动端口已断开')) : this.text('自动匹配飞控'))
                  .enabled(!this.busy)
                  .onSelect((index: number) => {
                    this.manualPortKey = this.ports[index - 1]?.key ?? '';
                    void this.syncTimeNow();
                  })
                  .width('100%')
              } else {
                Text(this.manualPortKey ? (this.portLabel(this.manualPort()) || this.text('手动端口已断开')) : this.text('自动匹配飞控'))
                  .fontSize(14).fontColor(INK).width('100%').padding(12)
                  .backgroundColor(CANVAS).borderRadius(9)
              }
              Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
                Button(this.text('同步飞控时间')).type(ButtonType.Normal).enabled(!this.busy)
                  .onClick(() => { void this.syncTimeNow(); }).margin({ right: 8, bottom: 4 })
                Button(this.showPorts ? this.text('收起连接设置') : this.text('连接设置')).type(ButtonType.Normal).enabled(!this.busy)
                  .onClick(() => {
                    this.showPorts = !this.showPorts;
                    if (this.showPorts) {
                      void this.refreshPorts();
                    }
                  }).margin({ right: 8, bottom: 4 })
                if (this.showPorts) {
                  Button(this.text('刷新端口')).type(ButtonType.Normal).enabled(!this.busy)
                    .onClick(() => { void this.refreshPorts(); }).margin({ right: 8, bottom: 4 })
                  if (this.manualPort() && !this.manualPort()?.usbDevice) {
                    Button(this.text('请求进入引导程序')).type(ButtonType.Normal).enabled(!this.busy)
                      .onClick(() => { void this.requestManualBootloader(); }).margin({ bottom: 4 })
                  }
                }
              }.width('100%')
              if (this.timeSyncStatus) {
                Text(this.timeSyncStatus).fontSize(13).fontColor(MUTED)
              }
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
        Text(this.text('序号')).fontSize(12).fontWeight(FontWeight.Medium).fontColor(MUTED).width(44)
        Text(this.text('记录时间')).fontSize(12).fontWeight(FontWeight.Medium).fontColor(MUTED).layoutWeight(1)
        Text(this.text('大小')).fontSize(12).fontWeight(FontWeight.Medium).fontColor(MUTED)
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
                Text(logStartTime(file.relativePath) ?? this.text('未知')).fontSize(14).fontColor(INK).layoutWeight(1)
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
          Text(this.busy ? this.text('正在读取日志列表…') : this.text('当前没有可下载的飞行日志'))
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
        Text(this.text(title)).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK).layoutWeight(1)
        Button(this.text('复制日志')).type(ButtonType.Normal).onClick(() => { void this.copyDiagnostics(); })
      }.width('100%')
      if (title !== '烧录日志' && this.downloadedLogUri) {
        Scroll() {
          Text(this.text('已保存：\n{0}', this.downloadedLogUri)).fontSize(13).fontColor(ACCENT)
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
          Text(this.text('SD 卡飞行日志')).fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK)
          if (this.logListPort) {
            Text(this.portLabel(this.logListPort)).fontSize(12).fontColor(MUTED)
          }
        }.alignItems(HorizontalAlign.Start).margin({ right: 12, bottom: 4 })
        Row({ space: 8 }) {
          Button(this.text('刷新列表')).type(ButtonType.Normal).enabled(!this.busy)
            .onClick(() => { void this.refreshLogs(); })
          Button(this.showLogDetails ? this.text('隐藏详情') : this.text('操作详情')).type(ButtonType.Normal)
            .enabled(this.logText.length > 0 || this.downloadedLogUri.length > 0)
            .onClick(() => { this.showLogDetails = !this.showLogDetails; })
        }.margin({ bottom: 4 })
      }.width('100%')
      this.flightLogTable()
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center }) {
        Row({ space: 8 }) {
          Text(this.text('已选 {0} / {1}', this.selectedLogPaths.length, this.px4Logs.length)).fontSize(13).fontColor(MUTED)
          Button(this.text('全选')).type(ButtonType.Normal).enabled(!this.busy && this.px4Logs.length > 0)
            .onClick(() => { this.selectAllLogs(); })
          Button(this.text('清空选择')).type(ButtonType.Normal).enabled(!this.busy && this.selectedLogPaths.length > 0)
            .onClick(() => { this.clearLogSelection(); })
        }.margin({ right: 8, bottom: 4 })
        Row({ space: 8 }) {
          Text(this.text('USB 接收')).fontSize(13).fontColor(MUTED)
          Select([
            { value: usbLogReadModeLabel(UsbLogReadMode.Bulk, this.uiLanguage) },
            { value: usbLogReadModeLabel(UsbLogReadMode.AsyncSingle, this.uiLanguage) },
            { value: usbLogReadModeLabel(UsbLogReadMode.AsyncQueued, this.uiLanguage) },
            { value: usbLogReadModeLabel(UsbLogReadMode.Native, this.uiLanguage) }
          ])
            .selected(this.usbLogReadMode)
            .value(usbLogReadModeLabel(this.usbLogReadMode, this.uiLanguage))
            .enabled(!this.busy)
            .onSelect((index: number) => { this.usbLogReadMode = index as UsbLogReadMode; })
        }.margin({ bottom: 4 })
      }.width('100%')
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center }) {
        Button(this.text('清空全部日志')).type(ButtonType.Normal).fontColor(DANGER)
          .enabled(!this.busy && this.logListPort !== undefined)
          .onClick(() => { void this.eraseAllLogs(); }).margin({ right: 8, bottom: 4 })
        if (this.downloadingLog) {
          Button(this.text('取消批量下载')).type(ButtonType.Normal)
            .onClick(() => { this.cancelLogDownload(); }).margin({ bottom: 4 })
        } else {
          Button(this.text('下载所选 ({0})', this.selectedLogPaths.length)).type(ButtonType.Normal)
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
        this.parameterGroupButton('', '')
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
    Button(group ? label : this.text('全部分组')).type(ButtonType.Normal).width('100%').constraintSize({ minHeight: 36 })
      .fontSize(13).fontColor(this.parameterGroupChoice === group && !this.parameterQuery.trim() ? ACCENT : INK)
      .backgroundColor(this.parameterGroupChoice === group && !this.parameterQuery.trim() ? SELECTED : SURFACE)
      .borderRadius(7).onClick(() => { this.chooseParameterGroup(group); })
  }

  @Builder
  parameterTable() {
    Column() {
      Row({ space: 12 }) {
        Text(this.text('参数')).layoutWeight(1).fontSize(12).fontColor(MUTED)
        Text(this.text('当前值')).fontSize(12).fontColor(MUTED)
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
                Text(this.parameterDisplayValue(parameter, parameter.value))
                  .textAlign(TextAlign.End).fontSize(14).fontColor(INK).maxLines(1)
                  .constraintSize({ maxWidth: 220 }).textOverflow({ overflow: TextOverflow.Ellipsis })
                Text('›').width(12).fontSize(20).fontColor(MUTED)
              }.width('100%').constraintSize({ minHeight: 49 }).padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .backgroundColor(SURFACE).focusable(true)
                .onClick(() => { void this.openParameterEditor(parameter); })
            }
          }, (parameter: Px4Parameter) => `${parameter.name}:${parameter.value}`)
        }.width('100%').layoutWeight(1).divider({ strokeWidth: 1, color: LINE, startMargin: 12, endMargin: 12 })
      } else {
        Column() {
          Text(this.parameterCount > 0 ? this.text('没有匹配的参数') : this.text('连接飞控后点击「读取参数」'))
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
          Text(this.text('飞控参数')).fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK)
          if (this.parameterDevice) {
            Text(this.portLabel(this.parameterDevice)).fontSize(12).fontColor(MUTED)
          }
        }.alignItems(HorizontalAlign.Start).margin({ right: 12, bottom: 4 })
        Row({ space: 8 }) {
          if (this.parameterMetadataReport) {
            Button(this.showParameterMetadataReport ? this.text('隐藏说明诊断') : this.text('说明诊断')).type(ButtonType.Normal)
              .onClick(() => { this.showParameterMetadataReport = !this.showParameterMetadataReport; })
          }
          Button(this.parameterCount > 0 ? this.text('刷新参数') : this.text('读取参数')).type(ButtonType.Normal)
            .backgroundColor(this.busy ? LINE : ACCENT).fontColor(this.busy ? MUTED : SURFACE)
            .enabled(!this.busy).onClick(() => { void this.refreshParameters(); })
        }.margin({ bottom: 4 })
        Row({ space: 8 }) {
          Button(this.text('导出全部参数')).type(ButtonType.Normal)
            .enabled(!this.busy && this.parameterPortKey.length > 0)
            .onClick(() => { void this.saveParameterFile(); })
          Button(this.text('从文件加载')).type(ButtonType.Normal)
            .enabled(!this.busy && this.parameterPortKey.length > 0)
            .onClick(() => { void this.loadParameterFile(); })
          if (this.parameterDevice) {
            Button(this.text('重启飞控')).type(ButtonType.Normal)
              .enabled(!this.busy && this.parameterPortKey.length > 0)
              .onClick(() => { void this.restartParameterTarget(); })
          }
        }.margin({ bottom: 4 })
      }.width('100%')
      if (this.parameterRestartPending) {
        Text(this.text('已写入的参数需要重启飞控后生效。')).fontSize(13).fontColor(DANGER)
          .width('100%').padding(8).backgroundColor(SURFACE).borderRadius(8)
      }
      if (this.showParameterMetadataReport && this.parameterMetadataReport) {
        Column({ space: 4 }) {
          Button(this.text('复制说明诊断')).type(ButtonType.Normal)
            .onClick(() => { void this.copyDiagnosticText(this.parameterMetadataReport); })
          Scroll() {
            Text(this.parameterMetadataReport).fontSize(12).fontColor(MUTED)
              .copyOption(CopyOptions.LocalDevice).width('100%')
          }.width('100%').constraintSize({ maxHeight: 96 }).align(Alignment.TopStart)
        }.width('100%').alignItems(HorizontalAlign.Start).padding(8).backgroundColor(SURFACE).borderRadius(8)
      }
      Row({ space: 12 }) {
        TextInput({ placeholder: this.text('搜索全部参数的名称或说明'), text: this.parameterQuery }).layoutWeight(1)
          .backgroundColor(SURFACE).fontColor(INK)
          .onChange((value: string) => {
            this.parameterQuery = value;
            this.updateParameterRows();
          })
        Text(this.text('{0} / {1} 项', this.visibleParameterCount, this.parameterCount)).fontSize(13).fontColor(MUTED)
      }.width('100%')
      if (this.parameterPageWidth < 680 && this.parameterGroups.length > 0 && !this.parameterQuery.trim()) {
        Select(this.parameterGroupOptions())
          .selected(this.parameterGroups.indexOf(this.parameterGroupChoice) + 1)
          .value(this.parameterGroupChoice || this.text('全部分组'))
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
  parameterImportDialog() {
    if (this.parameterImportPlan) {
      Column({ space: 10 }) {
        Text(this.text('导入参数')).fontSize(20).fontWeight(FontWeight.Bold).fontColor(INK)
        Text(this.parameterImportFileName).fontSize(13).fontColor(MUTED)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.text('目标 · {0} · ID {1}', this.portLabel(this.parameterDevice), this.parameterSystemId))
          .fontSize(13).fontColor(INK)
        if (this.parameterImportPlan.sourceSystemId !== this.parameterSystemId) {
          Text(this.text('文件来源飞控 ID {0}', this.parameterImportPlan.sourceSystemId)).fontSize(13).fontColor(MUTED)
        }
        Row({ space: 8 }) {
          Text(this.text('{0} 项待写入 · {1} 项相同 · {2} 项跳过',
            this.parameterImportPlan.changes.length, this.parameterImportPlan.unchanged, this.parameterImportPlan.skipped.length))
            .fontSize(13).fontColor(INK).layoutWeight(1)
          if (this.parameterImportPlan.skipped.length > 0) {
            Button(this.text('复制跳过项')).type(ButtonType.Normal).fontSize(12)
              .onClick(() => { void this.copySkippedParameters(); })
          }
        }.width('100%')
        if (this.parameterImportPlan.changes.length > 0) {
          Column() {
            Row({ space: 8 }) {
              Text(this.text('参数')).layoutWeight(1).fontSize(12).fontColor(MUTED)
              Text(this.text('当前值 → 文件值')).fontSize(12).fontColor(MUTED)
            }.width('100%').padding({ left: 8, right: 8, top: 8, bottom: 8 })
            List() {
              LazyForEach(this.parameterImportRows, (change: ParameterChange) => {
                ListItem() {
                  Row({ space: 8 }) {
                    Text(change.current.name).fontFamily('monospace').fontSize(13).fontColor(INK).layoutWeight(1)
                    Text(formatParameterValue(change.current.value, change.current.type)).fontSize(13).fontColor(MUTED)
                    Text('→').fontSize(13).fontColor(MUTED)
                    Text(formatParameterValue(change.value, change.current.type)).fontSize(13).fontColor(ACCENT)
                  }.width('100%').height(36).padding({ left: 8, right: 8 })
                }
              }, (change: ParameterChange) => change.current.name)
            }.width('100%').height(Math.min(216, this.parameterImportPlan.changes.length * 36))
              .scrollBar(BarState.Auto).divider({ strokeWidth: 1, color: LINE })
          }.width('100%').backgroundColor(CANVAS).borderRadius(8).clip(true)
        }
        if (this.importingParameters) {
          Text(this.status).fontSize(13).fontColor(INK)
          Progress({ value: this.progress, total: 100, type: ProgressType.Linear }).width('100%').color(ACCENT)
          Button(this.parameterImportStopRequested ? this.text('正在停止…') : this.text('完成当前项后停止')).type(ButtonType.Normal)
            .enabled(!this.parameterImportStopRequested)
            .onClick(() => { this.parameterImportStopRequested = true; })
        } else {
          Row({ space: 8 }) {
            Button(this.parameterImportPlan.changes.length === 0 ? this.text('关闭') : this.text('取消')).type(ButtonType.Normal)
              .backgroundColor(CANVAS).fontColor(INK).enabled(!this.busy)
              .onClick(() => { this.closeParameterImport(); })
            if (this.parameterImportPlan.changes.length > 0) {
              Button(this.text('写入 {0} 项', this.parameterImportPlan.changes.length)).type(ButtonType.Normal)
                .backgroundColor(ACCENT).fontColor(SURFACE).enabled(!this.busy && this.parameterPortKey.length > 0)
                .onClick(() => { void this.applyParameterImport(); })
            }
          }.width('100%').justifyContent(FlexAlign.End)
        }
      }.width('100%').alignItems(HorizontalAlign.Start).padding(18)
    }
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
              Text(this.text('暂无此参数的说明。')).fontSize(13).fontColor(MUTED)
            }
            if (this.selectedParameterInfo?.rebootRequired) {
              Text(this.text('此参数修改后需要重启飞控。')).fontSize(12).fontColor(MUTED)
            }
            if (this.selectedParameterInfo && this.parameterMetadataSource === 'PX4 官方参考库') {
              Text(this.text('说明来自 PX4 官方参考库')).fontSize(12).fontColor(MUTED)
            }
          }.width('100%').alignItems(HorizontalAlign.Start)
        }.width('100%').constraintSize({ maxHeight: 132 }).align(Alignment.TopStart).scrollBar(BarState.Auto)
        Divider().color(LINE)
        Row({ space: 8 }) {
          Text(this.text('当前值')).fontSize(13).fontColor(MUTED)
          Text(this.parameterDisplayValue(this.selectedParameter, this.selectedParameter.value))
            .fontSize(15).fontColor(INK).layoutWeight(1)
          Text(this.selectedParameterInfo?.units ?? '').fontSize(13).fontColor(MUTED)
          Text(this.selectedParameter.type === Px4ParameterType.Int32 ? 'INT32' : 'FLOAT32')
            .fontSize(12).fontColor(MUTED)
        }.width('100%')
        Text(this.text('新值')).fontSize(13).fontColor(MUTED)
        if (this.selectedParameter.type === Px4ParameterType.Int32 &&
          (this.selectedParameterInfo?.bitmask?.length ?? 0) > 0) {
          Scroll() {
            Column({ space: 4 }) {
              ForEach(this.selectedParameterInfo?.bitmask ?? [], (choice: Px4ParameterChoice) => {
                Row({ space: 6 }) {
                  Checkbox({ name: `${choice.value}`, group: 'parameter-bitmask' })
                    .select(parameterBitEnabled(this.draftParameterValue(), choice.value))
                    .enabled(!this.busy && this.parameterPortKey.length > 0 && Number.isInteger(this.draftParameterValue()))
                    .onChange((enabled: boolean) => { this.chooseParameterBit(choice.value, enabled); })
                  Text(this.text('位 {0} · {1}', choice.value, choice.description)).fontSize(13).fontColor(INK).layoutWeight(1)
                }.width('100%')
              }, (choice: Px4ParameterChoice) => choice.value.toString())
            }.width('100%')
          }.width('100%').constraintSize({ maxHeight: 156 }).align(Alignment.TopStart).scrollBar(BarState.Auto)
        } else if ((this.selectedParameterInfo?.values?.length ?? 0) > 0) {
          Select(this.parameterValueOptions())
            .selected(this.draftParameterChoice())
            .value(this.draftParameterChoice() < 0 ? this.text('选择参数含义') :
              this.parameterValueOptions()[this.draftParameterChoice()].value)
            .width('100%').enabled(!this.busy && this.parameterPortKey.length > 0)
            .onSelect((index: number) => { this.chooseParameterValue(index); })
        }
        TextInput({ text: this.parameterInput, placeholder: this.text('输入新值') }).width('100%')
          .backgroundColor(CANVAS).fontColor(INK)
          .enabled(!this.busy && this.parameterPortKey.length > 0)
          .onChange((value: string) => { this.parameterInput = value; this.parameterEditError = ''; })
        if (this.parameterEditError) {
          Text(this.parameterEditError).fontSize(13).fontColor(DANGER)
        }
        Row({ space: 8 }) {
          Button(this.text('取消')).type(ButtonType.Normal).backgroundColor(CANVAS).fontColor(INK)
            .enabled(!this.busy).onClick(() => { this.closeParameterEditor(); })
          Button(this.busy ? this.text('处理中…') : this.text('写入参数')).type(ButtonType.Normal)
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
  vehiclePage() {
    Column({ space: 12 }) {
      Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center, justifyContent: FlexAlign.SpaceBetween }) {
        Column({ space: 4 }) {
          Text(this.text('飞控状态')).fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK)
          Text(this.vehicleConnected && this.vehicleStatus ?
            this.text('{0} · 系统 ID {1}', this.portLabel(this.vehiclePort), this.vehicleStatus.systemId) :
            (this.vehicleConnectionStatus || this.text('连接飞控以查看实时状态。')))
            .fontSize(13).fontColor(this.vehicleConnected ? ACCENT : MUTED)
          if (this.vehicleStatus?.clock) {
            Text(this.text('飞控上次回报时间 · {0}', formatVehicleClock(this.vehicleStatus.clock, this.uiLanguage)))
              .fontSize(13).fontColor(INK)
              .copyOption(CopyOptions.LocalDevice)
          } else if (this.vehicleTimeStatus) {
            Text(this.text('{0} 飞控暂未回报 UTC。', this.vehicleTimeStatus)).fontSize(13).fontColor(MUTED)
          }
          if (this.vehicleStatus && !this.vehicleConnected) {
            Text(this.text('下方显示最后收到的数据。')).fontSize(12).fontColor(MUTED)
          }
        }.alignItems(HorizontalAlign.Start).margin({ right: 8, bottom: 4 })
        if (this.vehicleWatching) {
          Button(this.text('断开')).type(ButtonType.Normal).onClick(() => { this.vehicleCancellation.cancelled = true; })
        } else {
          Button(this.text('连接飞控')).type(ButtonType.Normal).enabled(!this.busy)
            .backgroundColor(this.busy ? LINE : ACCENT).fontColor(this.busy ? MUTED : SURFACE)
            .onClick(() => { this.startVehicleMonitor(); })
        }
      }.width('100%')
      GridRow({ columns: 12, gutter: { x: 10, y: 10 }, breakpoints: { value: ['640vp'] } }) {
        GridCol({ span: { xs: 6, sm: 3 } }) {
          VehicleMetric({
            label: this.text('固件版本'),
            value: this.vehicleStatus?.firmware ||
              (this.vehicleStatus?.firmwareReported ? this.text('报文未提供版本号') : this.text('未收到版本报文')),
          })
        }
        GridCol({ span: { xs: 6, sm: 3 } }) {
          VehicleMetric({
            label: this.text('飞行模式'),
            value: this.vehicleStatus ?
              `${this.vehicleStatus.mode} · ${this.vehicleStatus.armed ? this.text('已解锁') : this.text('未解锁')}` :
              (this.vehicleWatching ? this.text('等待心跳') : this.text('未连接')),
          })
        }
        GridCol({ span: { xs: 6, sm: 3 } }) {
          VehicleMetric({ label: this.text('电池'), value: this.vehicleStatus?.battery || this.text('未收到数据') })
        }
        GridCol({ span: { xs: 6, sm: 3 } }) {
          VehicleMetric({ label: 'GPS', value: this.vehicleStatus?.gps || this.text('未收到数据') })
        }
      }.width('100%')
      Column() {
        Row({ space: 10 }) {
          Text(this.text('飞控消息')).fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK).layoutWeight(1)
          Button(this.text('复制消息')).type(ButtonType.Normal).enabled((this.vehicleStatus?.messages.length ?? 0) > 0)
            .onClick(() => { void this.copyVehicleMessages(); })
        }.width('100%').padding(10)
        Divider().color(LINE)
        if ((this.vehicleStatus?.messages.length ?? 0) > 0) {
          List() {
            ForEach(this.vehicleStatus?.messages ?? [], (message: Px4StatusMessage) => {
              ListItem() {
                Row({ space: 10 }) {
                  Text(new Date(message.time).toLocaleTimeString()).fontSize(12).fontColor(MUTED)
                  Text(statusMessageLevel(message.severity, this.uiLanguage)).fontSize(12)
                    .fontColor(message.severity <= 4 ? DANGER : MUTED)
                  Text(message.text).fontSize(13).fontColor(INK).layoutWeight(1)
                    .copyOption(CopyOptions.LocalDevice)
                }.width('100%').padding(10)
              }
            }, (message: Px4StatusMessage) => message.id.toString())
          }.width('100%').layoutWeight(1).divider({ strokeWidth: 1, color: LINE }).scrollBar(BarState.Auto)
        } else {
          Text(this.text('暂无飞控消息')).fontSize(13).fontColor(MUTED).padding(12)
        }
      }.width('100%').layoutWeight(1).alignItems(HorizontalAlign.Start).backgroundColor(SURFACE)
        .border({ width: 1, color: LINE }).borderRadius(10).clip(true)
    }.width('100%').height('100%').alignItems(HorizontalAlign.Start).padding({ top: 14, bottom: 10 })
  }

  @Builder
  operationStatus() {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        Blank().width(8).height(8).borderRadius(4)
          .backgroundColor(this.error ? DANGER : this.busy || this.progress >= 100 ? ACCENT : '#8196A4')
        Text(this.status || this.text('选择项目目录或 .px4 文件。')).fontSize(13).fontColor(this.error ? DANGER : INK)
          .layoutWeight(1).copyOption(CopyOptions.LocalDevice)
        if (this.progress > 0) {
          Text(`${this.progress}%`).fontSize(13).fontWeight(FontWeight.Medium).fontColor(INK)
        }
      }.width('100%')
      if ((this.busy && !this.vehicleWatching) || this.progress > 0) {
        Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
          .width('100%').color(this.error ? DANGER : ACCENT).style({ strokeWidth: 4 })
      }
    }.width('100%').padding({ left: 14, right: 14, top: 11, bottom: 11 })
      .border({ width: 1, color: LINE }).borderRadius(12).backgroundColor(SURFACE)
  }

  @Builder
  settingsMenu() {
    Column({ space: 12 }) {
      Text(this.text('语言')).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
      Row({ space: 8 }) {
        Button('简体中文').type(ButtonType.Normal).fontSize(13).layoutWeight(1)
          .backgroundColor(this.uiLanguage === UiLanguage.Chinese ? ACCENT : CANVAS)
          .fontColor(this.uiLanguage === UiLanguage.Chinese ? SURFACE : INK)
          .onClick(() => { void this.chooseLanguage(UiLanguage.Chinese); })
        Button('English').type(ButtonType.Normal).fontSize(13).layoutWeight(1)
          .backgroundColor(this.uiLanguage === UiLanguage.English ? ACCENT : CANVAS)
          .fontColor(this.uiLanguage === UiLanguage.English ? SURFACE : INK)
          .onClick(() => { void this.chooseLanguage(UiLanguage.English); })
      }.width('100%')
    }.width(224).padding(14).alignItems(HorizontalAlign.Start)
  }

  @Builder
  aboutMenu() {
    Column({ space: 10 }) {
      Text(this.appVersion ? this.text('版本 {0}', this.appVersion) : this.text('版本读取中…'))
        .fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK)
      Column({ space: 4 }) {
        Text(this.text('项目仓库')).fontSize(12).fontColor(MUTED)
        Text(REPOSITORY_URL).fontSize(13).fontColor(INK).copyOption(CopyOptions.LocalDevice)
      }.width('100%').alignItems(HorizontalAlign.Start)
      Divider().color(LINE)
      Column({ space: 4 }) {
        Text(this.text('项目许可 · PolyForm Noncommercial 1.0.0')).fontSize(13).fontWeight(FontWeight.Medium).fontColor(INK)
        Text(this.text('非商业使用免费，无需另行申请授权。超出公开许可范围的商业使用需付费授权，可通过仓库 Issues 联系。'))
          .fontSize(13).fontColor(MUTED).lineHeight(19)
      }.width('100%').alignItems(HorizontalAlign.Start)
      Row({ space: 8 }) {
        Button(this.text('打开仓库')).type(ButtonType.Normal).fontSize(13)
          .onClick(() => { void this.openAboutLink(REPOSITORY_URL); })
        Button(this.text('许可证全文')).type(ButtonType.Normal).fontSize(13)
          .onClick(() => { void this.openAboutLink(LICENSE_URL); })
      }.width('100%')
    }.width(344).padding(16).alignItems(HorizontalAlign.Start)
  }

  build() {
    Column() {
      Column() {
        Row({ space: 9 }) {
          Image($r('app.media.app_icon')).width(28).height(28).borderRadius(7)
          Text(this.uiLanguage === UiLanguage.English ? 'Harmony PX4 Toolbox' : $r('app.string.entry_name'))
            .fontSize(20).fontWeight(FontWeight.Bold).fontColor(INK)
          Blank().layoutWeight(1)
          Button(this.text('设置')).type(ButtonType.Normal).fontSize(13).height(32)
            .backgroundColor(SURFACE).fontColor(INK).border({ width: 1, color: LINE }).borderRadius(8)
            .onClick(() => {
              this.aboutVisible = false;
              this.settingsVisible = !this.settingsVisible;
            })
            .bindPopup(this.settingsVisible, {
              builder: () => { this.settingsMenu(); },
              placement: Placement.BottomRight,
              popupColor: SURFACE,
              backgroundBlurStyle: BlurStyle.NONE,
              onStateChange: (event: PopupStateChangeParam): void => {
                if (!event.isVisible) {
                  this.settingsVisible = false;
                }
              },
            })
          Button(this.text('关于')).type(ButtonType.Normal).fontSize(13).height(32)
            .backgroundColor(SURFACE).fontColor(INK).border({ width: 1, color: LINE }).borderRadius(8)
            .onClick(() => { void this.toggleAbout(); })
            .bindPopup(this.aboutVisible, {
              builder: () => { this.aboutMenu(); },
              placement: Placement.BottomRight,
              popupColor: SURFACE,
              backgroundBlurStyle: BlurStyle.NONE,
              onStateChange: (event: PopupStateChangeParam): void => {
                if (!event.isVisible) {
                  this.aboutVisible = false;
                }
              },
            })
        }.width('100%').padding({ left: 4, top: 12, bottom: 10 })
        Tabs({ barPosition: BarPosition.Start }) {
          TabContent() {
            this.vehiclePage()
          }.tabBar(this.text('飞控状态'))
          TabContent() {
            this.flashPage()
          }.tabBar(this.text('固件烧录'))
          TabContent() {
            this.logsPage()
          }.tabBar(this.text('飞行日志'))
          TabContent() {
            this.parametersPage()
          }.tabBar(this.text('参数'))
        }
        .width('100%').layoutWeight(1).barMode(BarMode.Fixed).barBackgroundColor(SURFACE)
        .onChange((index: number) => { void this.switchTab(index); })
        if (this.activeTabIndex !== VEHICLE_TAB) {
          this.operationStatus()
        }
      }.width('100%').layoutWeight(1).constraintSize({ maxWidth: 1240 }).padding({ left: 16, right: 16, bottom: 12 })
    }.width('100%').height('100%').alignItems(HorizontalAlign.Center).backgroundColor(CANVAS)
  }
}
