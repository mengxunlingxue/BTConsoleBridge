# 开发与分发

从包含 `Package.swift` 的源码目录运行。macOS Command Line Tools 提供 Swift 编译与原生工具，完整 Xcode 可打开 BTConsoleBridge.xcodeproj 中的共享 scheme。运行时仅依赖 macOS 提供的库和框架。

| 命令 | 结果 |
|---|---|
| `swift build` | 编译菜单栏应用 `BTConsoleBridge` 和桥接服务 `BTConsoleAgent`。运行桥接服务需要先打包应用。 |
| `./Tests/run-local.sh` | 在临时目录测试 PTY、回环 TCP、会话恢复、菜单栏刷新及配置编辑。终端测试在独立的控制终端验证原始字符、退出键和终端设置恢复。通过本地 IOBluetooth SDP 记录和模拟设备回调验证串口识别。 |
| `./Tests/run-installer.sh` | 在临时目录验证应用内更新使用的安装事务，包括应用替换和失败回滚。可依次传入旧版与新版的 `.app` 路径，用实际签名包验证替换。 |
| `./Tests/run-updates.sh` | 验证签名清单、版本比较及哈希。传入旧版与新版应用包路径可验证在线更新归档的解压、替换和回滚。 |
| `swift test` | 使用带 XCTest 的完整 Xcode 工具链运行相同核心测试。 |
| `./script/package.sh --local` | 在 `dist/local/` 生成 ad-hoc 签名的通用应用和 DMG。镜像内含 `BTConsoleBridge.app` 和「应用程序」快捷方式，供 Finder 拖放安装。 |
| `./script/build_and_run.sh` | 供具备测试条件的开发 Mac 构建并启动 App。 |
| `./script/package.sh --release` | 使用 Developer ID 签名并提交公证，staple 后输出正式 DMG 到 dist/release/。 |

正式分发前，在发布机器配置签名身份 BTCONSOLE_SIGN_IDENTITY 和 notarytool 钥匙串配置名 BTCONSOLE_NOTARY_PROFILE。脚本按内到外签名，检查 macOS 14 最低版本与两个 CPU 切片，同时验证应用和最终磁盘映像。真实 Intel、Apple Silicon、蓝牙权限和 Gatekeeper 验收由目标 Mac 完成。硬件结果单独见 TESTING.md。

主要目标为 BridgeShared、ConfigurationCore、DiagnosticsCore、BluetoothCore、BridgeCore、SessionCore，以及 BTConsoleAgent 与 BTConsoleBridge。IPC 数据协议位于 BridgeShared/Management.swift。修改协议时同时编译两个进程。

GitHub Release 的打包、更新签名与发布步骤见[发布指南](RELEASE.md)。
