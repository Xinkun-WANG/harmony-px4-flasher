# 鸿蒙 PX4 烧录工具交接

整理日期为 2026 年 11 月 26 日。项目根目录是 `/storage/Users/currentUser/Documents/harmony-px4-flasher`，与论文工程 `ThrustAlloc-HAAV` 并列。接手时在 Kimi 中打开这个目录。当前目录未初始化 Git。

## 当前状态

| 项目 | 实际状态 |
| --- | --- |
| 已完成的真机验证 | 上一版通过 **USB 直连** 烧录成功。飞控报告板号 53、修订 0、引导协议 5、Flash 1,966,080 字节。应用收到 CRC 校验通过及重启命令确认，主机随后重新识别到运行态 `PX4 FMU v6X.x`。 |
| 最新版 | 支持选择项目目录或直接选 `.px4`，目标包括 v2、v3、v4、v4 Pro、v5、v5X、v6、v6C、v6X，默认仍为 v6X。支持自动匹配飞控、进入引导程序、烧录和记录日志。开始烧录后的设备查找和连接会在 5 秒窗口内持续重试。保留手动端口选择、状态文字选中复制和一键复制日志。 |
| 最新版的验证范围 | DevEco 构建及签名成功，11 项协议、多板卡与重试测试通过。目录优先级、USB 重新枚举、自动烧录、取消、板号不符时阻止擦除以及板号 56 的完整模拟烧录均已验证。**新版的鸿蒙目录授权、自动重连、5 秒连接重试和 v6X 以外的新目标仍待真机测试。** |
| 安装包 | [entry-default-signed.hap](entry/build/default/outputs/default/entry-default-signed.hap)。可以在本机 DevEco Studio 选择本机设备并点击 **Run** 更新。 |

真机使用的固件是 `/storage/Users/currentUser/IDEProjects/px4_fmu-v6x_default.px4`。构建标识为 `v2.14.2-81-g654e03182a`，解压后是 1,873,496 字节。按 1,966,080 字节 Flash 长度补齐后，应用、离线测试和同目录下的 `px_uploader.py` 都得到 CRC `0x22e12e02`。代码支持 **9 个 FMU 目标、引导协议 3–5、单镜像未签名 PX4 固件**；真机成功验证范围仍仅为 **FMUv6X、板号 53**。

## 代码入口

- [Index.ets](entry/src/main/ets/pages/Index.ets) 处理选择器、自动匹配、确认、重连、进度和日志。自动优先选唯一匹配的 USB 直连设备，多个候选时由用户选定。
- [ProjectFirmware.ets](entry/src/main/ets/px4/ProjectFirmware.ets) 和 [Workflow.ts](entry/src/main/ets/px4/Workflow.ts) 决定目标板号、固件路径以及重连设备的匹配。目录路径优先读 `build/<构建目标>/<构建目标>.px4`，再读根目录的同名包。开始前重新读取文件，并核对固件板号与所选目标。已找到的构建产物读取或校验失败时，应用会报错并停止。
- [UsbCdc.ets](entry/src/main/ets/px4/UsbCdc.ets) 是已经在本机用过的 USB Host 通路。按常见 PX4 VID/PID（`26AC:0010`、`26AC:0011`、`26AC:0032`、`3185:0035`、`3162:004B`）及受支持厂商的 PX4 产品名匹配，申请授权、接管 CDC ACM 接口并通过 Bulk 端点传输。本机 v6X 的运行态和引导态共用 `3185:0035`，重启后 USB 地址可能变化。
- [Mavlink.ts](entry/src/main/ets/px4/Mavlink.ts) 验证 PX4 心跳和未解锁状态，再发送进入引导程序的命令。[Protocol.ts](entry/src/main/ets/px4/Protocol.ts) 负责引导程序握手、板卡兼容性检查、擦除、分块写入和 CRC。擦除前核对板号、修订号和容量，CRC 一致后才发送重启命令。
- [Harmony.ets](entry/src/main/ets/px4/Harmony.ets) 管理两种系统串口及固件读取、Base64 解码和 zlib 解压。本机旧版串口曾返回 `31400007 / SerialOpen failed`，新版系统串口曾枚举到 0 个设备。排查本机时先看 USB 直连通路。

## 构建和排查

本机使用 HarmonyOS SDK 26.0.0 和 Hvigor 7.26.11。工程已有 DevEco 调试签名，改动源码后沿用本机配置即可。签名材料由本机 DevEco 管理，交接文件只需包含源码和说明。命令行构建如下。

```sh
cd /storage/Users/currentUser/Documents/harmony-px4-flasher
px4_clt=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0
export PATH="$px4_clt/node/bin:$px4_clt/ohpm/bin:$px4_clt/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="$px4_clt/sdk"
hvigorw assembleHap --mode module -p module=entry@default -p product=default -p buildMode=debug --no-daemon
```

离线测试命令见 [README](README.md#离线检查)，入口为 [protocol.test.cjs](tests/protocol.test.cjs)。终端里的安装命令在本机未能完成安装，已走通的部署方式是用户通过 DevEco Studio 运行到本机。

接手后的优先验证是用最新版选择 `IDEProjects` 目录，看界面能否解析出工程根下的 v6x 固件。若报目录访问错误，可用同一个 `.px4` 直接选择来定位授权范围。自动烧录的真机验证安排在下一次确实需要烧录时，保留一份 **复制日志** 的结果，其中应能看到板号和 Flash 容量、`Erase`、`Program`、`Verify`、重启与重连。

## 可直接发给 Kimi 的提示

> 请接手 `/storage/Users/currentUser/Documents/harmony-px4-flasher`，先读 `HANDOFF.md` 和 `README.md`。上一版 USB 直连已在本机烧录 FMUv6X 成功，最新版已签名构建并通过离线验证。后续以我提供的真机日志为准，重点检查项目目录授权和自动进入引导程序后的 USB 重连。请沿用现有 DevEco 签名配置，在这个独立工程里继续开发。
