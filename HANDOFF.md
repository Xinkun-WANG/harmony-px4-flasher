# 鸿蒙 PX4 烧录工具交接

整理日期为 2026 年 11 月 26 日。项目根目录是 `/storage/Users/currentUser/Documents/harmony-px4-flasher`，与论文工程 `ThrustAlloc-HAAV` 并列。接手时在 Kimi 中打开这个目录。当前目录未初始化 Git。

## 当前状态

| 项目 | 实际状态 |
| --- | --- |
| 已完成的真机验证 | 上一版通过 **USB 直连** 烧录成功。飞控报告板号 53、修订 0、引导协议 5、Flash 1,966,080 字节。应用收到 CRC 校验通过及重启命令确认，主机随后重新识别到运行态 `PX4 FMU v6X.x`。 |
| 最新版 | 下载核心改用 QGC 的缺块列表和 `bytesWritten`：乱序数据立即按偏移写入，迟到块认领缺块区间，重复块忽略，进度按唯一已接收字节持续增长。鸿蒙文件层使用 `RandomAccessFile` 稀疏写入，连续段保留 1 MiB 缓冲；移除大文件 4 MiB 乱序暂存上限及触发的旧位置重读。USB 后台预读队列保留。 |
| 最新版的验证范围 | DevEco 构建及签名成功；19 项测试中 18 项通过、1 项可选真实固件 CRC 测试跳过。8 项 FTP 测试全部通过，新增乱序时进度仍单调增长的断言。预读版真机初始达到 42.5 KiB/s，但 10.6 MiB 文件出现进度卡住和多次重传；本轮针对缺块列表、随机写入和大文件重读修复。**新版大日志稳定性、进度和最终速度仍需真机验证。** |
| 安装包 | [entry-default-signed.hap](entry/build/default/outputs/default/entry-default-signed.hap)。可以在本机 DevEco Studio 选择本机设备并点击 **Run** 更新。 |

真机使用的固件原为 `/storage/Users/currentUser/IDEProjects/px4_fmu-v6x_default.px4`。构建标识为 `v2.14.2-81-g654e03182a`，解压后是 1,873,496 字节。按 1,966,080 字节 Flash 长度补齐后，应用、离线测试和同目录下的 `px_uploader.py` 都曾得到 CRC `0x22e12e02`；该文件本次验证时已不在原路径。代码支持 **9 个 FMU 目标、引导协议 3–5、单镜像未签名 PX4 固件**；真机成功验证范围仍仅为 **FMUv6X、板号 53**。

## 代码入口

- [Index.ets](entry/src/main/ets/pages/Index.ets) 处理固件和端口选择、烧录、日志浏览与下载界面、取消、进度及诊断信息。自动优先选唯一匹配的 USB 直连设备，多个候选时由用户选定。
- [ProjectFirmware.ets](entry/src/main/ets/px4/ProjectFirmware.ets) 和 [Workflow.ts](entry/src/main/ets/px4/Workflow.ts) 决定目标板号、固件路径以及重连设备的匹配。目录路径优先读 `build/<构建目标>/<构建目标>.px4`，再读根目录的同名包。开始前重新读取文件，并核对固件板号与所选目标。
- [MavlinkFtp.ts](entry/src/main/ets/px4/MavlinkFtp.ts) 实现 MAVLink 2 帧、PX4 心跳检查、FTP 目录递归、只读打开、突发下载、乱序整理、缺块补读、顺序读回退和重传。[LogFile.ets](entry/src/main/ets/px4/LogFile.ets) 将连续分块写入用户选择的文件并检查最终尺寸。
- [UsbCdc.ets](entry/src/main/ets/px4/UsbCdc.ets) 是已经在本机用过的 USB Host 通路。按常见 PX4 VID/PID（`26AC:0010`、`26AC:0011`、`26AC:0032`、`3185:0035`、`3162:004B`）及受支持厂商的 PX4 产品名匹配，申请授权、接管 CDC ACM 接口并通过 Bulk 端点传输。本机 v6X 的运行态和引导态共用 `3185:0035`，重启后 USB 地址可能变化。
- [Mavlink.ts](entry/src/main/ets/px4/Mavlink.ts) 验证 PX4 心跳和未解锁状态，再发送进入引导程序的命令。[Protocol.ts](entry/src/main/ets/px4/Protocol.ts) 负责引导程序握手、板卡兼容性检查、擦除、分块写入和 CRC。擦除前核对板号、修订号和容量，CRC 一致后才发送重启命令。
- [Harmony.ets](entry/src/main/ets/px4/Harmony.ets) 管理两种系统串口及固件读取、Base64 解码和 zlib 解压。系统串口接收缓冲已扩大到 4 MiB 以容纳 FTP 突发数据。本机旧版串口曾返回 `31400007 / SerialOpen failed`，新版系统串口曾枚举到 0 个设备。排查本机时先看 USB 直连通路。

## 构建和排查

本机使用 HarmonyOS SDK 26.0.0 和 Hvigor 7.26.11。初次检出工程时，将 `build-profile.example.json5` 复制为 `build-profile.json5`，再用 DevEco 配置本机的调试签名。Git 提交无签名模板，DevEco 配置和签名材料保存在本机。命令行构建如下。

```sh
cd /storage/Users/currentUser/Documents/harmony-px4-flasher
px4_clt=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0
export PATH="$px4_clt/node/bin:$px4_clt/ohpm/bin:$px4_clt/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="$px4_clt/sdk"
test -e build-profile.json5 || cp build-profile.example.json5 build-profile.json5
hvigorw assembleHap --mode module -p module=entry@default -p product=default -p buildMode=debug --no-daemon
```

离线测试命令见 [README](README.md#离线检查)，入口为 [protocol.test.cjs](tests/protocol.test.cjs) 和 [ftp.test.cjs](tests/ftp.test.cjs)。终端里的安装命令在本机未能完成安装，已走通的部署方式是用户通过 DevEco Studio 运行到本机。

接手后的优先验证包括：用最新版选择 `IDEProjects` 目录解析 v6x 固件；在 PX4 运行态打开 **日志下载**，确认能列出 SD 卡中的 `.ulg`，先下载一个较小日志并核对尺寸及 Flight Review 可读性，再测试大日志和取消。若目录授权报错，可用同一个文件直接选择来定位授权范围。自动烧录的真机验证安排在下一次确实需要烧录时，保留一份 **复制日志** 的结果，其中应能看到板号和 Flash 容量、`Erase`、`Program`、`Verify`、重启与重连。

## 可直接发给 Kimi 的提示

> 请接手 `/storage/Users/currentUser/Documents/harmony-px4-flasher`，先读 `HANDOFF.md` 和 `README.md`。上一版 USB 直连已在本机烧录 FMUv6X 成功，最新版已签名构建并通过离线验证。后续以我提供的真机日志为准，重点检查项目目录授权和自动进入引导程序后的 USB 重连。请沿用现有 DevEco 签名配置，在这个独立工程里继续开发。
