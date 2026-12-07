# BTConsole Bridge 开发

此目录是 Swift Package 根目录。`App/` 提供菜单栏界面，`Agent/` 运行桥接服务，`Packages/` 包含蓝牙、串口和会话管理等模块。

在此目录运行以下命令，可构建项目并执行本地回归测试。

```sh
swift build
./Tests/run-local.sh
```

[安装与使用](../README.md) · [架构](Docs/ARCHITECTURE.md) · [构建与打包](Docs/DEVELOPMENT.md) · [发布流程](Docs/RELEASE.md)
