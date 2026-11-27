# 鸿蒙 PX4 烧录工具

这是面向鸿蒙电脑的 ArkUI 原型。应用支持 USB Host 直连和系统串口，从文件选择器读取本地 `.px4`。当前可选 PX4 FMU v2、v3、v4、v4 Pro、v5、v5X、v6、v6C、v6X，支持引导协议 3–5 和单镜像未签名固件，并按 PX4 官方板号核对所选目标、固件和实际飞控。

## 构建和安装到本机

1. 在鸿蒙电脑的 **应用市场 → 我的 → 应用尝鲜** 安装 [鸿蒙电脑版 DevEco Studio](https://developer.huawei.com/consumer/cn/deveco-studio)。工程使用 HarmonyOS SDK 26.0.0。 [DevEco 版本信息](https://developer.huawei.com/consumer/cn/doc/harmonyos-releases/deveco-studio-hmos-new-features-2600/)
2. 在 DevEco Studio 打开 `harmony-px4-flasher` 目录，在 **File → Project Structure → Signing Configs** 配置调试签名。选择本机鸿蒙电脑作为调试设备并运行 `entry`。若设备列表未出现本机，检查 **设置 → 系统 → 开发者选项** 中的无线调试，再按 IDE 的连接提示操作。工程使用包名 `com.thrustalloc.px4flasher`。如果签名注册要求自己的包名，先修改 `AppScope/app.json5`。 [华为真机调试说明](https://developer.huawei.com/consumer/cn/doc/harmonyos-faqs/app-debugging-faq-0005/)
3. 已配置华为 [鸿蒙电脑命令行工具](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/ide-hmos-command-line-building-app/) 时，也可从工程目录构建。可安装的 HAP 需要使用有效的调试签名。

   ```sh
   ohpm install --all
   hvigorw --mode module -p module=entry@default -p product=default -p buildMode=debug assembleHap --no-daemon
   ```

## 烧录流程

1. 断开飞行电池，用 USB 数据线连接飞控并选择目标。板号对应关系为：v2/v3 = 9、v4 = 11、v4 Pro = 13、v5 = 50、v5X = 51、v6 = 52、v6C = 56、v6X = 53。默认目标仍为 **Pixhawk FMUv6X (v6x)**。
2. 选择 **项目目录** 或 **.px4 文件**。选择目录时，根据当前目标优先查找 `build/<构建目标>/<构建目标>.px4`，然后查找目录根部的同名包。例如 v6X 对应 `px4_fmu-v6x_default.px4`。直接选择 `.px4` 时，也会拒绝板号与当前目标不一致的固件。应用会在开始烧录前重新读取当前产物。
3. 点击 **开始烧录** 并确认。应用会在 5 秒重试窗口内持续寻找并连接匹配的 USB 飞控，不再因单次连接失败立即退出。如果飞控仍在运行 PX4，应用会在确认未解锁后请求进入引导程序，并在 USB 重新枚举后连接引导程序。请在鸿蒙弹出 USB 授权请求时允许访问。
4. 擦除前会核对板号、修订号和 Flash 容量。烧录日志包含端口、固件构建标识、板号、Flash 容量、擦除、写入字节数、CRC、重启和重新连接结果。校验和重启完成前保持 USB 连接，可以用 **复制日志** 导出完整结果。

如果连接了多块飞控，可以断开多余设备或在 **连接设置** 指定端口。使用旧版 USB 串口或系统串口时，可以先手动请求进入引导程序，刷新并选择重新出现的端口。目前只有 v6X 经过真机烧录验证，其余目标已通过模拟测试，首次用于其他板卡时应保留完整日志。

## 离线检查

离线测试使用模拟串口和虚拟时钟，覆盖分段读写、多板卡目标与 USB 匹配、板号和容量不符、非 v6X 完整模拟烧录、CRC 错误、MAVLink 解锁状态及 5 秒连接重试。传入本机固件路径时，也会校验这份固件的解压长度和 CRC。需要 Node.js 22 或以上，以及 TypeScript 5.9。

```sh
px4_test_build="$(mktemp -d)"
npx --yes --package typescript@5.9.3 tsc --strict --target ES2022 --module commonjs \
  --outDir "$px4_test_build" entry/src/main/ets/px4/Protocol.ts entry/src/main/ets/px4/Mavlink.ts \
  entry/src/main/ets/px4/Workflow.ts

PX4_TEST_BUILD="$px4_test_build" \
  PX4_FIRMWARE=/storage/Users/currentUser/IDEProjects/px4_fmu-v6x_default.px4 \
  node --test tests/protocol.test.cjs
```

[鸿蒙串口 API](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-references/js-apis-serialmanager/) · [PX4 官方烧录协议实现](https://github.com/PX4/PX4-Autopilot/blob/main/Tools/px4_uploader.py) · [PX4 官方板号表](https://github.com/PX4/PX4-Bootloader/blob/main/board_types.txt)
