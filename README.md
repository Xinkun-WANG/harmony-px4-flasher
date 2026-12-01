# 鸿蒙px4工具箱

这是面向鸿蒙电脑的 ArkUI 原型。应用支持 USB Host 直连和系统串口，从文件选择器读取本地 `.px4`。当前可选 PX4 FMU v2、v3、v4、v4 Pro、v5、v5X、v6、v6C、v6X，支持引导协议 3–5 和单镜像未签名固件，并按 PX4 官方板号核对所选目标、固件和实际飞控。

## 许可证与商业授权

本项目自有代码采用 [PolyForm Noncommercial 1.0.0](LICENSE)。非商业使用免费，无需另行申请授权。再分发时附上许可证正文或官方链接。

超出公开许可范围的商业使用需要另行获得付费授权。企业内部使用可申请商业许可，随产品交付、贴牌或向客户分发需要另行约定分发权。可在本仓库的 Issues 联系维护者，简述使用场景。

PX4 参数元数据和 XZ Embedded 分别适用各自的许可证。 [PX4 参数元数据许可证](entry/src/main/resources/rawfile/px4-parameters.LICENSE.txt) · [XZ Embedded 许可证](entry/src/main/cpp/xz/COPYING)

## 构建和安装到本机

1. 在鸿蒙电脑的 **应用市场 → 我的 → 应用尝鲜** 安装 [鸿蒙电脑版 DevEco Studio](https://developer.huawei.com/consumer/cn/deveco-studio)。工程使用 HarmonyOS SDK 26.0.0。 [DevEco 版本信息](https://developer.huawei.com/consumer/cn/doc/harmonyos-releases/deveco-studio-hmos-new-features-2600/)
2. 首次打开工程前，将 `build-profile.example.json5` 复制为 `build-profile.json5`。已有本机配置时继续使用。在 DevEco Studio 的 **File → Project Structure → Signing Configs** 配置调试签名，签名设置保存在本机的 `build-profile.json5`。选择本机鸿蒙电脑作为调试设备并运行 `entry`。若设备列表未出现本机，检查 **设置 → 系统 → 开发者选项** 中的无线调试，再按 IDE 的连接提示操作。工程使用包名 `com.thrustalloc.px4flasher`。如果签名注册要求自己的包名，先修改 `AppScope/app.json5`。 [华为真机调试说明](https://developer.huawei.com/consumer/cn/doc/harmonyos-faqs/app-debugging-faq-0005/)
3. 已配置华为 [鸿蒙电脑命令行工具](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/ide-hmos-command-line-building-app/) 时，也可从工程目录构建。可安装的 HAP 需要使用有效的调试签名。

   ```sh
   test -e build-profile.json5 || cp build-profile.example.json5 build-profile.json5
   ohpm install --all
   hvigorw --mode module -p module=entry@default -p product=default -p buildMode=debug assembleHap --no-daemon
   ```

## 烧录流程

1. 断开飞行电池，用 USB 数据线连接飞控并选择目标。板号对应关系为：v2/v3 = 9、v4 = 11、v4 Pro = 13、v5 = 50、v5X = 51、v6 = 52、v6C = 56、v6X = 53。默认目标仍为 **Pixhawk FMUv6X (v6x)**。
2. 选择 **项目目录** 或 **.px4 文件**。选择目录时，根据当前目标优先查找 `build/<构建目标>/<构建目标>.px4`，然后查找目录根部的同名包。例如 v6X 对应 `px4_fmu-v6x_default.px4`。直接选择 `.px4` 时，也会拒绝板号与当前目标不一致的固件。应用会在开始烧录前重新读取当前产物。
3. 点击 **开始烧录** 并确认。应用会在 5 秒重试窗口内持续寻找并连接匹配的 USB 飞控，不再因单次连接失败立即退出。如果飞控仍在运行 PX4，应用会在确认未解锁后请求进入引导程序，并在 USB 重新枚举后连接引导程序。请在鸿蒙弹出 USB 授权请求时允许访问。
4. 擦除前会核对板号、修订号和 Flash 容量。烧录日志包含端口、固件构建标识、板号、Flash 容量、擦除、写入字节数、CRC、重启和重新连接结果。校验和重启完成前保持 USB 连接，可以用 **复制日志** 导出完整结果。

如果连接了多块飞控，可以断开多余设备或在 **连接设置** 指定端口。使用旧版 USB 串口或系统串口时，可以先手动请求进入引导程序，刷新并选择重新出现的端口。目前只有 v6X 经过真机烧录验证，其余目标已通过模拟测试，首次用于其他板卡时应保留完整日志。

## 飞控授时

应用在前台自动为唯一匹配的 USB 直连飞控尝试授时，包括启动应用时已插入的飞控，以及插入或烧录后重连的飞控。使用系统串口或连接多块飞控时，在 **连接设置** 选择端口即可尝试授时，也可以点击 **同步飞控时间** 重试。连接读取参数或操作日志时也会尝试授时。

应用收到未解锁的 PX4 心跳后，通过 MAVLink `SYSTEM_TIME` 发送鸿蒙设备的系统 UTC。应用无需联网，时间的准确性取决于鸿蒙设备的系统时钟。界面的「已发送」表示应用已写出消息。飞控是否更新时间取决于固件版本和配置，使用 `SYS_TIME_SRC` 的固件需允许 MAVLink 授时。 [PX4 MAVLink 授时实现](https://github.com/PX4/PX4-Autopilot/blob/main/src/modules/mavlink/mavlink_timesync.cpp)

## 日志下载

1. 保持飞控运行 PX4、处于未解锁状态，并安装存有日志的 SD 卡。日志下载不会进入引导程序。
2. 打开 **飞行日志** 页面。应用通过 MAVLink 2 FTP 读取 `/fs/microsd/log`，并在固件支持时回退到 `@MAV_LOG`，在可滚动列表中显示 `.ulg` 文件。点击整行任意位置即可勾选或取消，不必点击圆圈。
3. 勾选日志，或使用 **全选**、**清空选择**。点击 **下载所选 (数量)** 后选择保存位置。多个文件会复用同一次飞控连接依次下载。默认文件名使用列表序号和开始时间，例如 `log 3-2026-09-21_07_34_37.ulg`。时间未知时使用 `log 3-未知.ulg`。
4. 下载过程中显示当前文件路径、当前文件已接收字节数和批量总进度。页面每秒刷新批量平均速度，并据此估算完成全部所选日志还需多久。下载详情默认收起，可以点击 **取消批量下载**。
5. USB 直连下载 256 KiB 及以上的文件时，会核对 PX4 日志索引和文件样本，再用 `LOG_DATA` 试传约 64 KiB。已收到区间至少 95% 时，应用会给补包留至少 2 秒。试传成功后，后续区间可在短暂停顿后继续补读。
6. FTP Burst 下载按 FTP 序号识别结束包，按偏移写入乱序数据，并用 ReadFile 补齐缺块。飞控报告 FTP 会话失效时，应用最多重开 3 次，复核文件大小后从原位置继续。

列表从 `1` 开始编号，显示记录开始时间和文件大小。日志按文件名里的记录开始时间从旧到新排列。`sess…/log….ulg` 的时间显示为「未知」，按会话号和文件号升序排列。两种命名混排时用飞控返回的目录顺序作为相对位置的参考。

USB 直连下载默认使用 **原生批量**。接收线程在内核中排队 16 个 Bulk IN 请求，将数据合并成批次交给 ArkTS。收到心跳后，应用会等待第一条 MAVLink FTP 命令的应答，确认收发后才开始写日志。下载详情中的 `USB · 原生 Bulk IN` 显示内核接收次数和交付 ArkTS 的批次，`LOG_DATA 诊断` 记录首轮有效速度。

在下载按钮旁的 **USB 接收** 下拉框中也可手动选择 **原版单请求**、**异步 1 个** 或 **异步 4 个**。原生和异步模式每批使用一个新 Worker，结束时先释放 USB，再等 Worker 退出。启动或传输失败时结束下载并记录原因。原版单请求使用 16 KiB 后台预读，`LOG_DATA` 失败时保留已验证的数据并用 FTP 续传。原生模式异常退出后如 USB 未恢复，可重新插拔飞控。

点击 **清空全部日志** 后，确认要清空的飞控。应用通过 PX4 的 `LOG_ERASE` 命令删除该飞控 SD 卡里的全部飞行日志，并重新读取日志目录核对结果。此操作无法撤销。

请求 `LOG_ENTRY` 时，PX4 会刷新自己的日志索引。正在写入的日志应等其正常关闭后再下载。取消或失败时，已完成的文件保留，当前文件可能不完整。PX4 FTP 通常只有一个会话，避免其他地面站同时执行文件传输。下载后的 `.ulg` 可用于 PX4 Flight Review 或 `pyulog` 分析。

## 飞控参数

飞控处于 PX4 运行态时，打开 **参数** 页并点击 **读取参数**。应用通过 MAVLink 组件元数据协议查找固件的参数说明文件，再通过 MAVLink FTP 读取。列表使用 PX4 定义的分组，可搜索参数名或说明。飞控说明文件不可用时，应用使用随包分发的 PX4 官方参考库，并标明来源。缺少分组的参数显示在「未分类」。

点击参数行打开编辑弹窗，可以查看当前值、类型、说明、单位及重启要求。输入新值后点击 **写入参数**，核对飞控、参数名和新旧值。应用在飞控未解锁时核对旧值，写入后再请求一次当前值确认结果。

固件元数据中的枚举会显示为带数值和含义的下拉选项。位掩码会显示为复选项，勾选或取消时保留其他位。两种参数都可直接编辑数值。

读取参数后，点击 **导出全部参数** 可以将完整快照保存为 QGC 格式的 `.params` 文本文件，搜索和分组筛选不影响导出范围。点击 **从文件加载** 可以选择本应用或 QGC 保存的参数文件，预览目标飞控、旧值、新值和跳过项。确认后逐项写入并回读。中途停止或失败时，已确认的修改会保留。[QGC 参数文件格式](https://docs.qgroundcontrol.com/master/en/qgc-dev-guide/file_formats/parameters.html)

内置参考库是 [PX4 参数元数据官方构建产物](https://artifacts.px4.io/Firmware/_general/parameters.json.xz)的 2026-03-11 快照。JSON 原样解压，授权随包分发。

需要重启的参数在写入并回读后会亮起提醒，包括批量导入中已确认的项目。可在 **参数** 页点击 **重启飞控**。USB 直连通过重新枚举和心跳确认。系统串口通过重新收到的心跳及飞控运行时间确认。重启确认后，重新读取参数以获取当前配置。

## 飞控状态

打开应用会进入 **飞控状态** 首页，并尝试连接唯一匹配的 USB 飞控。也可点击 **连接飞控** 手动重试。收到心跳后，页面显示系统 ID、实际运行的 PX4 版本、飞行模式、解锁状态、电池和 GPS。只回报 Git 提交号的固件会显示提交号。飞控返回有效 UTC 时，页面会按鸿蒙设备的时区显示上次回报时间，并显示收到报文时与本机的时差。飞控发来的 MAVLink `STATUSTEXT` 文本按严重程度显示，可一次复制本次连接最近的 80 条。切换标签页会释放该连接。

## 待办

- 单项参数恢复默认值。确认当前固件及机型配置的默认值来源，展示当前值和默认值，并复用写入与回读流程。

## 离线检查

离线测试使用模拟串口、模拟 MAVLink FTP 服务和虚拟时钟，覆盖烧录协议、多板卡目标与 USB 匹配、5 秒连接重试、FTP 目录枚举、突发分块丢包与乱序补读、顺序读回退、命令重传及取消。传入本机固件路径时，也会校验这份固件的解压长度和 CRC；文件不存在时该可选测试会跳过。需要 Node.js 22 或以上，以及 TypeScript 5.9。

```sh
px4_test_build="$(mktemp -d)"
npx --yes --package typescript@5.9.3 tsc --strict --target ES2022 --module commonjs \
  --outDir "$px4_test_build" entry/src/main/ets/px4/Protocol.ts entry/src/main/ets/px4/Mavlink.ts \
  entry/src/main/ets/px4/Workflow.ts entry/src/main/ets/px4/MavlinkFtp.ts \
  entry/src/main/ets/px4/MavlinkParameters.ts entry/src/main/ets/px4/ParameterMetadata.ts \
  entry/src/main/ets/px4/ParameterFile.ts entry/src/main/ets/px4/MavlinkVehicle.ts

PX4_TEST_BUILD="$px4_test_build" \
  PX4_FIRMWARE=/storage/Users/currentUser/IDEProjects/px4_fmu-v6x_default.px4 \
  node --test tests/protocol.test.cjs tests/ftp.test.cjs tests/parameters.test.cjs
```

[鸿蒙串口 API](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-references/js-apis-serialmanager/) · [PX4 官方烧录协议实现](https://github.com/PX4/PX4-Autopilot/blob/main/Tools/px4_uploader.py) · [PX4 官方板号表](https://github.com/PX4/PX4-Bootloader/blob/main/board_types.txt) · [MAVLink FTP 协议](https://mavlink.io/en/services/ftp.html)
