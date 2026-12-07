import BridgeShared
import SwiftUI

struct BridgeSettingsView: View {
    @ObservedObject var model: BridgeModel
    let terminalApplications: TerminalApplications
    @AppStorage(TerminalPreference.defaultsKey) private var serialTerminal = TerminalPreference.defaultPTY
    @AppStorage(TerminalPreference.tcpDefaultsKey) private var tcpTerminal = TerminalPreference.defaultTCP

    var body: some View {
        Form {
            if model.needsServiceAction {
                Section("桥接服务") {
                    ServiceSetupView(model: model)
                }
            }
            if let guidance = bluetoothPermissionGuidance(model.state?.bluetoothAuthorization) {
                Section("蓝牙权限") {
                    Text(guidance)
                }
            }
            Section("终端") {
                let systemDefault = "跟随系统默认（" + TerminalLauncher.systemDefaultLabel(for: terminalApplications) + "）"
                Picker("虚拟串口", selection: $serialTerminal) {
                    Text("自动（优先 electerm）").tag(TerminalPreference.automatic)
                    Text(systemDefault).tag(TerminalPreference.systemDefault)
                    Text("electerm").tag(TerminalPreference.electerm)
                    Text("macOS 终端").tag(TerminalPreference.terminal)
                }
                Picker("Raw TCP", selection: $tcpTerminal) {
                    Text(systemDefault).tag(TerminalPreference.systemDefault)
                    Text("macOS 终端").tag(TerminalPreference.terminal)
                }
            }
            UpdateSettings(updater: .shared)
            Section("登录恢复") {
                Toggle("登录后自动恢复设备连接", isOn: Binding(get: { model.state?.loginRestore == true }, set: {
                    model.run(Command(.setLoginRestore, value: String($0)))
                })).disabled(!model.isOnline || model.busy)
                Text("恢复之前处于连接状态、且已允许登录恢复的设备。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let notice = model.notice { Text(notice).foregroundStyle(.orange).textSelection(.enabled) }
        }
        .formStyle(.grouped)
    }
}

struct ServiceSetupView: View {
    @ObservedObject var model: BridgeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.serviceTitle).font(.headline)
            if let instructions = model.setupInstructions {
                Text(instructions).fixedSize(horizontal: false, vertical: true)
            }
            if let detail = model.serviceDetail, detail != model.notice {
                Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            switch model.service.installation {
            case .moveToApplications:
                Button("打开应用程序文件夹") { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications")) }
            case .incomplete:
                Link("打开 GitHub 下载页", destination: URL(string: "https://github.com/mengxunlingxue/BTConsoleBridge/releases/latest")!)
            case .ready:
                if model.needsServiceAction {
                    Button(model.startServiceTitle) { model.startService() }.disabled(model.busy)
                } else if !model.isOnline {
                    ProgressView().controlSize(.small).accessibilityLabel("正在连接桥接服务")
                }
            }
        }
    }
}

private func bluetoothPermissionGuidance(_ authorization: String?) -> String? {
    switch authorization {
    case "notDetermined": return "请在系统的蓝牙授权提示中点「允许」。"
    case "denied": return "蓝牙访问已被拒绝。请在「系统设置 → 隐私与安全性 → 蓝牙」中允许 BTConsole Bridge 访问蓝牙。"
    case "restricted": return "系统已限制蓝牙访问。请联系此 Mac 的管理员检查限制。"
    default: return nil
    }
}

func bluetoothPermissionTitle(_ code: String) -> String {
    switch code {
    case "allowed": return "已允许"
    case "denied": return "已拒绝"
    case "restricted": return "受限制"
    case "notDetermined": return "尚未决定"
    default: return "未知"
    }
}
