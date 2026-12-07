# 发布 BTConsole Bridge

客户端通过公开仓库 `mengxunlingxue/BTConsoleBridge` 的 `releases/latest/download/update.json` 匿名检查更新。通过内置公钥验证 Ed25519 签名后，客户端使用清单中的版本和文件名，从 `releases/download/v<版本>/BTConsoleBridge-<版本>.zip` 下载对应更新包，并校验 SHA-256。

## 制作和发布

从包含 `Package.swift` 的目录执行。先递增管理端、Agent 的营销版本和构建号，更新服务快照中的版本，在 `Docs/ReleaseNotes/<版本>.md` 写入发行说明。将源代码与发布说明提交到准备打标签的 Git 提交，并将提交推送到远程主分支。

首次建立发布身份时运行 `swift script/update-signing.swift generate-key`。工具将 Ed25519 私钥保存到登录钥匙串，输出公钥。将公钥写入 `Resources/AppInfo.plist` 的 `BTConsoleUpdatePublicKey` 后提交。下次用同一登录钥匙串发布即可。保留这把密钥的受保护备份，已安装版本会使用其内置公钥验证下一次更新。

```sh
./Tests/run-local.sh
./Tests/run-installer.sh
./script/release.sh prepare --local
./script/release.sh verify
./script/release.sh publish origin
```

`prepare --local` 制作双架构 ad-hoc 测试版，适合开发测试。在已设置 Developer ID 签名身份 `BTCONSOLE_SIGN_IDENTITY` 和公证配置 `BTCONSOLE_NOTARY_PROFILE` 的发布 Mac 上改用 `prepare --release`，即会按项目打包流程签名、公证并装订票据。两种分发方式都会另外为在线更新清单签名。制作结果在 `dist/publish/v<版本>/`。

`publish origin` 使用现有 Git 推送权限，把源提交的 `v<版本>` 标签及临时资产分支 `release-assets/v<版本>` 原子推送到同一仓库。主分支只保存源码。GitHub Actions 从标签对应的源代码运行，使用签名公钥核对资产及源提交，从临时分支只读取以下三个文件。

| 资产 | 用途 |
| --- | --- |
| `BTConsoleBridge-<版本>.dmg` | 供 Finder 拖放安装或替换的磁盘映像，含主应用和「应用程序」快捷方式 |
| `BTConsoleBridge-<版本>.zip` | 含签名应用包的在线更新 |
| `update.json` | Ed25519 签名清单，含版本、构建号、源码提交及下载文件哈希 |

工作流先上传草稿并回下载验证，再发布，随后通过 GitHub Release 资产 API 下载并复核签名和 SHA-256。运行成功后清理临时分支。发布中断时可在 Actions 重跑原标签的失败作业，草稿允许补传，已经公开给仓库读者的 Release 只做核验。经确认存在错误的正式版本应递增版本和构建号重新发布。

## 可选的 CI 构建

有本机签名产物时 GitHub 无需保存更新私钥。也可在仓库的 Actions secrets 配置与应用公钥匹配的 `BTCONSOLE_UPDATE_PRIVATE_KEY`（32 字节原始种子的 Base64）。此时对已提交源码直接推送 `v<版本>` 标签，工作流会运行回归、构建 ad-hoc 通用包、签名并发布。Developer ID 分发采用前面的发布 Mac 流程。

GitHub Actions 需要本仓库的 Contents 写入权限。工作流运行在 GitHub 托管的 Apple Silicon `xcode-27` 机器，使用其中的 Swift、CryptoKit、Security、Git 与 GitHub CLI。[GitHub Xcode 27 运行器说明](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md)
