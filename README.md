# BTConsole Bridge

<img align="right" src="BTConsoleBridge/Resources/Artwork/BTConsoleBridge.png" width="72" alt="BTConsole Bridge 图标">

BTConsole Bridge 将蓝牙 Console 线映射为 Mac 上的固定串口路径或本机 TCP 端口。你可以用现有终端管理交换机、路由器和无线控制器。桥接服务独立运行，关闭终端标签后仍保持蓝牙连接。

支持 macOS 14 及以上版本、Apple Silicon 和 Intel Mac。线材需支持经典蓝牙串口协议（Bluetooth Classic SPP）。

[下载最新版本](https://github.com/mengxunlingxue/BTConsoleBridge/releases/latest) · [1.0.0 发行说明](https://github.com/mengxunlingxue/BTConsoleBridge/releases/tag/v1.0.0)

## 首次连接

1. 打开 DMG，将 **BTConsoleBridge.app** 拖入「应用程序」，从该目录打开。
2. 点击菜单栏的蓝牙终端图标，选择「启用桥接服务」。按 macOS 提示允许后台项目和蓝牙访问。
3. 点击「扫描设备」，选择线材，按提示配对，选好接入方式后保存。首页点击「连接设备」，待本地入口就绪后，点击设备卡上的终端按钮。

1.0.0 发行包采用 ad-hoc 签名，尚未经过 Apple 公证。若首次打开提示无法验证开发者，确认下载自本项目发行页后，可在「系统设置 → 隐私与安全性」选择「仍要打开」。[Apple 打开说明](https://support.apple.com/zh-cn/102445)

## 选择终端接入方式

每根线可独立选择一种接入方式。「设置 → 终端」可分别指定两种模式使用的终端，或跟随系统默认终端，例如 Ghostty、iTerm2 或 macOS 终端。

| 方式 | 终端中的连接方法 | 使用限制 |
| --- | --- | --- |
| 虚拟串口（PTY） | 在 electerm 等串口客户端选择 Serial，打开 `~/.btconsole/devices/<别名>`。支持从设备卡直接打开 electerm。 | 同一串口请只打开一个客户端，多个进程同时写入会混合输入。 |
| Raw TCP | 使用支持原始 TCP 字节流的客户端，连接 `127.0.0.1:<配置端口>`。设备的「更多」菜单也可复制连接命令。 | 仅允许本机接入，每根线一次接受一个 TCP 客户端。 |

## 桥接与恢复

- **查看状态**　首页底部显示菜单栏应用与桥接服务的连接状态。每张设备卡单独显示线材连接和本地入口状态。「连接详情」可查看 RFCOMM 通道、串口路径或端口，以及收发字节数。
- **断线重连**　在设备配置中开启自动重连并设置最大重试间隔。无线连接恢复后，在终端重新打开原串口路径或重连原端口，即可沿用已有书签。
- **登录恢复**　在「设置」启用「登录后自动恢复设备连接」，并在设备配置内允许恢复。下次登录时，服务会尝试恢复之前连接且获准恢复的设备。
- **退出与停止**　首页「更多 → 退出菜单栏应用，保持连接」可单独退出界面。「停止桥接服务」会断开设备并关闭本地入口。

## 诊断与更新

在首页按住 **Option（⌥）** 可显示「诊断日志」，查看和导出连接事件。日志只记录连接状态和错误等元数据。设备卡的「更多 → 硬件验证…」可测试 RFCOMM 重复连接，也可使用物理回环校验字节收发。验证会暂时占用所选线材。[验证方法](BTConsoleBridge/Docs/TESTING.md)

从首页右下角「更多 → 检查更新…」查看并安装新版。「设置 → 软件更新」可开启启动时自动检查和桥接空闲时自动安装。应用会验证更新清单的 Ed25519 签名及更新包的 SHA-256。

手动升级时，在已安装的应用中选择「更多 → 高级 → 准备更新并退出…」，再用 DMG 中的应用替换原件并重新打开。升级保留设备配置。

[开发与构建](BTConsoleBridge/README.md) · [桥接架构](BTConsoleBridge/Docs/ARCHITECTURE.md)
