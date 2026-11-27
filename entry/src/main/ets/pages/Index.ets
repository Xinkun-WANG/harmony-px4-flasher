import { common } from '@kit.AbilityKit';
import { BusinessError, pasteboard, serial, serialManager, usbManager } from '@kit.BasicServicesKit';
import { fileUri, picker } from '@kit.CoreFileKit';
import { HarmonySerial, SystemSerial } from '../px4/Harmony';
import type { HarmonyTransport } from '../px4/Harmony';
import { findPx4Devices, UsbCdc } from '../px4/UsbCdc';
import { requestBootloader } from '../px4/Mavlink';
import { FlashPhase, Px4Bootloader } from '../px4/Protocol';
import type { BoardInfo } from '../px4/Protocol';
import { readSelectedFirmware } from '../px4/ProjectFirmware';
import type { SelectedFirmware } from '../px4/ProjectFirmware';
import { FLASH_CONNECT_RETRY_MS, FIRMWARE_TARGETS, isSupportedPx4UsbId, isUsbBootloader, isUsbFirmware, reconnectedUsb, retryFor } from '../px4/Workflow';

interface PortOption {
  key: string;
  label: string;
  legacyId?: number;
  systemPort?: serial.SerialPort;
  usbDevice?: Readonly<usbManager.USBDevice>;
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

  private session?: HarmonyTransport;
  private portScanDetail: string = '';
  private bytesToWrite: number = 0;
  private lastProgramMark: number = -1;
  private disposed: boolean = false;
  private logScroller: Scroller = new Scroller();

  aboutToAppear(): void {
    this.disposed = false;
  }

  aboutToDisappear(): void {
    this.disposed = true;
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
    if (this.portScanDetail) {
      lines.push(this.portScanDetail);
    }
    if (this.logText) {
      lines.push(this.logText);
    }
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, lines.join('\n'));
      await pasteboard.getSystemPasteboard().setData(data);
      this.getUIContext().getPromptAction().showToast({ message: '已复制烧录信息' });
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

  private async openPort(port: PortOption): Promise<HarmonyTransport> {
    if (port.usbDevice) {
      return UsbCdc.connect(port.usbDevice);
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

  private async connectPort(port: PortOption): Promise<HarmonyTransport> {
    const session = await this.openPort(port);
    if (this.disposed) {
      await session.close();
      throw new Error('烧录窗口已关闭。');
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
          { text: '开始烧录', color: '#1D4ED8' },
        ],
      });
      if (result.index !== 1) {
        return;
      }

      const start = Date.now();
      this.progress = 0;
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

  private portOptions(): SelectOption[] {
    const automatic: SelectOption = { value: '自动匹配飞控' };
    const choices = this.ports.map((port): SelectOption => ({ value: port.label }));
    return [automatic].concat(choices);
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        Text('PX4 固件烧录').fontSize(30).fontWeight(FontWeight.Bold).fontColor('#0F172A')
        Column({ space: 12 }) {
          Row({ space: 12 }) {
            Text('目标板卡').fontColor('#0F172A')
            Select(FIRMWARE_TARGETS.map((target): SelectOption => ({ value: target.label })))
              .selected(this.targetIndex)
              .value(FIRMWARE_TARGETS[this.targetIndex].label)
              .enabled(!this.busy)
              .onSelect((index: number) => { void this.changeTarget(index); })
          }
          Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
            Button('选择项目目录').enabled(!this.busy)
              .onClick(() => { void this.pickSource(true); }).margin({ right: 10, bottom: 4 })
            Button('选择 .px4 文件').enabled(!this.busy)
              .onClick(() => { void this.pickSource(false); }).margin({ bottom: 4 })
          }.width('100%')
          if (this.sourceName) {
            Text(this.projectSource ? `项目目录 · ${this.sourceName}` : `固件文件 · ${this.sourceName}`)
              .fontColor('#0F172A').copyOption(CopyOptions.LocalDevice)
          }
          if (this.firmwarePath) {
            if (this.projectSource) {
              Text(this.firmwarePath).fontSize(14).fontColor('#334155').copyOption(CopyOptions.LocalDevice)
            }
            Text(this.firmwareDetail).fontSize(14).fontColor('#475569')
          }
        }.width('100%').alignItems(HorizontalAlign.Start).padding(18).borderRadius(14).backgroundColor('#FFFFFF')

        Column({ space: 10 }) {
          Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
            Button('开始烧录').enabled(!this.busy && this.sourceUri.length > 0)
              .onClick(() => { void this.flash(); }).margin({ right: 10, bottom: 4 })
            Button('连接设置').type(ButtonType.Normal).enabled(!this.busy)
              .onClick(() => {
                this.showPorts = !this.showPorts;
                if (this.showPorts) {
                  void this.refreshPorts();
                }
              }).margin({ bottom: 4 })
          }.width('100%')
          if (this.showPorts) {
            Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
              Select(this.portOptions())
                .selected(this.ports.findIndex(port => port.key === this.manualPortKey) + 1)
                .value(this.manualPortKey ? (this.manualPort()?.label ?? '手动端口已断开') : '自动匹配飞控')
                .enabled(!this.busy)
                .onSelect((index: number) => { this.manualPortKey = this.ports[index - 1]?.key ?? ''; })
                .margin({ right: 10, bottom: 4 })
              Button('刷新端口').type(ButtonType.Normal).enabled(!this.busy)
                .onClick(() => { void this.refreshPorts(); }).margin({ right: 10, bottom: 4 })
              if (this.manualPort() && !this.manualPort()?.usbDevice) {
                Button('请求进入引导程序').type(ButtonType.Normal).enabled(!this.busy)
                  .onClick(() => { void this.requestManualBootloader(); }).margin({ bottom: 4 })
              }
            }.width('100%')
          }
          Text(this.status)
            .fontSize(15).fontColor(this.error ? '#B91C1C' : '#334155')
            .copyOption(CopyOptions.LocalDevice).width('100%')
          Progress({ value: this.progress, total: 100, type: ProgressType.Linear }).width('100%')
        }.width('100%').alignItems(HorizontalAlign.Start).padding(18).borderRadius(14).backgroundColor('#FFFFFF')

        if (this.logText) {
          Column({ space: 10 }) {
            Row() {
              Text('烧录日志').fontSize(17).fontWeight(FontWeight.Medium).fontColor('#0F172A').layoutWeight(1)
              Button('复制日志').type(ButtonType.Normal).onClick(() => { void this.copyDiagnostics(); })
            }.width('100%')
            Scroll(this.logScroller) {
              Text(this.logText).fontFamily('monospace').fontSize(14).fontColor('#0F172A')
                .copyOption(CopyOptions.LocalDevice).width('100%').padding(12)
            }.height(210).width('100%').align(Alignment.TopStart).borderRadius(8).backgroundColor('#F1F5F9')
          }.width('100%').padding(18).borderRadius(14).backgroundColor('#FFFFFF')
        }
      }.padding(24).width('100%').constraintSize({ maxWidth: 920 }).alignItems(HorizontalAlign.Start)
    }.align(Alignment.Top).width('100%').height('100%').backgroundColor('#F1F5F9')
  }
}
