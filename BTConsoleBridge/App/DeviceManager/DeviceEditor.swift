import BridgeShared
import SwiftUI

struct DeviceEditDraft {
    let initial: DeviceConfig
    var config: DeviceConfig
    var portText: String
    var retryText: String

    init(config: DeviceConfig) {
        initial = config
        self.config = config
        portText = String(config.port)
        retryText = String(config.maxRetrySeconds)
    }

    private var tcpPort: UInt16? { UInt16(portText).flatMap { $0 >= 1024 ? $0 : nil } }

    var terminalEndpoint: String? {
        switch config.mode {
        case .tcp: return tcpPort.map { "127.0.0.1:\($0)" }
        case .pty:
            guard config.hasValidAlias else { return nil }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".btconsole/devices", isDirectory: true)
                .appendingPathComponent(config.alias).path
        }
    }

    func configurationForSave(existing: [DeviceConfig]) throws -> DeviceConfig {
        var output = config
        output.name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(output.name.count) else { throw ServiceError("请输入 1 至 100 字的设备名称。") }
        guard let retry = Int(retryText), (1...3600).contains(retry) else {
            throw ServiceError("最大重连间隔须为 1 至 3600 秒。")
        }
        output.maxRetrySeconds = retry
        let others = existing.filter { $0.address != config.address && $0.mode == config.mode }
        switch config.mode {
        case .tcp:
            guard let tcpPort else { throw ServiceError("TCP 端口须为 1024 至 65535。") }
            guard !others.contains(where: { $0.port == tcpPort }) else { throw ServiceError("此端口已分配给另一台设备。") }
            output.port = tcpPort
            output.alias = initial.alias
        case .pty:
            guard config.hasValidAlias else {
                throw ServiceError("别名限 1 至 64 个字母、数字、下划线或短横线，并以字母或数字开头。")
            }
            guard !others.contains(where: { $0.alias.caseInsensitiveCompare(config.alias) == .orderedSame }) else {
                throw ServiceError("此别名已分配给另一台设备。")
            }
            output.port = initial.port
        }
        return output
    }
}

struct DeviceEditor: View {
    @ViewState private var draft: DeviceEditDraft
    private let adding: Bool
    @ObservedObject var model: BridgeModel
    let onBack: () -> Void

    init(config: DeviceConfig, model: BridgeModel, adding: Bool = false, onBack: @escaping () -> Void) {
        _draft = State(initialValue: DeviceEditDraft(config: config))
        self.adding = adding
        self.model = model
        self.onBack = onBack
    }

    var body: some View {
        let prepared = Result { try draft.configurationForSave(existing: existingConfigs) }
        VStack(alignment: .leading, spacing: 8) {
            Form {
                Section("设备") {
                    TextField("设备名称", text: $draft.config.name)
                    LabeledContent("蓝牙地址", value: draft.config.address)
                    Picker("接入方式", selection: $draft.config.mode) {
                        Text("Raw TCP").tag(AccessMode.tcp)
                        Text("虚拟串口 PTY").tag(AccessMode.pty)
                    }.pickerStyle(.segmented)
                }
                switch draft.config.mode {
                case .tcp:
                    Section("Raw TCP") {
                        TextField("本机 TCP 端口", text: $draft.portText)
                        endpoint("终端连接地址")
                    }
                case .pty:
                    Section("虚拟串口 PTY") {
                        TextField("固定路径别名", text: $draft.config.alias)
                        endpoint("终端串口路径")
                        Text("请只打开一个串口客户端。多个进程写入同一个 PTY 时，macOS 会合并它们的输入。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("连接恢复") {
                    Toggle("断线后自动重连", isOn: $draft.config.autoReconnect)
                    TextField("最大重连间隔（秒）", text: $draft.retryText)
                    Toggle("允许登录后恢复此设备", isOn: $draft.config.restore)
                }
            }
            .formStyle(.grouped)
            if configurationChanged {
                Text("设备配置已更新，请返回后重新打开配置。").foregroundStyle(.orange).padding(.horizontal)
            } else if needsServiceCheck {
                Text("设备的配对或串口服务状态已变化，请返回设备列表重新检测。").foregroundStyle(.orange).padding(.horizontal)
            } else if case .failure(let error) = prepared {
                Text(error.localizedDescription).foregroundStyle(.orange).padding(.horizontal)
            }
            if let notice = model.notice { Text(notice).foregroundStyle(.orange).padding(.horizontal).textSelection(.enabled) }
            Divider()
            HStack {
                Spacer()
                Button("保存") { save() }.keyboardShortcut(.defaultAction)
                    .disabled((try? prepared.get()) == nil || configurationChanged || needsServiceCheck || model.busy || !model.isOnline)
            }.padding(.horizontal, 12).padding(.bottom, 12)
        }
    }

    @ViewBuilder private func endpoint(_ label: String) -> some View {
        if let value = draft.terminalEndpoint {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: value).font(.callout.monospaced()).textSelection(.enabled)
            }
        }
    }

    private var existingConfigs: [DeviceConfig] { model.state?.devices.map(\.config) ?? [] }

    private var configurationChanged: Bool {
        guard let devices = model.state?.devices else { return false }
        return devices.first { $0.config.address == draft.initial.address }?.config != (adding ? nil : draft.initial)
    }

    private var needsServiceCheck: Bool {
        guard adding, let snapshot = model.state else { return false }
        guard let device = snapshot.nearby.first(where: { $0.address == draft.initial.address }) else { return true }
        return !device.paired || !device.isConsoleCandidate(configuredAddresses: [])
    }

    private func save() {
        guard !configurationChanged, !needsServiceCheck, !model.busy, model.isOnline,
              let output = try? draft.configurationForSave(existing: existingConfigs) else { return }
        model.run(Command(.save, device: output), success: onBack)
    }
}
