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

    enum Field: Hashable { case name, port, alias, retry }

    /// True when the form differs from what was opened, including unsaved text in either mode.
    var hasChanges: Bool {
        config != initial || portText != String(initial.port) || retryText != String(initial.maxRetrySeconds)
    }

    /// Per-field problems for the active mode. Inactive-mode fields are never reported.
    func issues(existing: [DeviceConfig]) -> [Field: String] {
        var result = [Field: String]()
        let name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !(1...100).contains(name.count) { result[.name] = "请输入 1 至 100 字的设备名称。" }
        if config.autoReconnect, Int(retryText).map({ (1...3600).contains($0) }) != true {
            result[.retry] = "最大重连间隔须为 1 至 3600 秒。"
        }
        let others = existing.filter { $0.address != config.address && $0.mode == config.mode }
        switch config.mode {
        case .tcp:
            if let tcpPort {
                if others.contains(where: { $0.port == tcpPort }) { result[.port] = "此端口已分配给另一台设备。" }
            } else {
                result[.port] = "TCP 端口须为 1024 至 65535。"
            }
        case .pty:
            if !config.hasValidAlias {
                result[.alias] = "别名限 1 至 64 个字母、数字、下划线或短横线，并以字母或数字开头。"
            } else if others.contains(where: { $0.alias.caseInsensitiveCompare(config.alias) == .orderedSame }) {
                result[.alias] = "此别名已分配给另一台设备。"
            }
        }
        return result
    }

    func configurationForSave(existing: [DeviceConfig]) throws -> DeviceConfig {
        let problems = issues(existing: existing)
        for field in [Field.name, .retry, .port, .alias] {
            if let message = problems[field] { throw ServiceError(message) }
        }
        var output = config
        output.name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // With automatic reconnection off the interval is unused; keep the stored value instead of a half-typed one.
        output.maxRetrySeconds = config.autoReconnect ? (Int(retryText) ?? initial.maxRetrySeconds) : initial.maxRetrySeconds
        switch config.mode {
        case .tcp:
            output.port = tcpPort ?? initial.port
            output.alias = initial.alias
        case .pty:
            output.port = initial.port
        }
        return output
    }
}

struct DeviceEditor: View {
    @ViewState private var draft: DeviceEditDraft
    @ViewState private var touched = Set<DeviceEditDraft.Field>()
    private let adding: Bool
    @ObservedObject var model: BridgeModel
    let confirmingDiscard: Bool
    let onBack: () -> Void
    let onCancel: () -> Void
    let onDiscard: () -> Void
    let onKeepEditing: () -> Void
    let onChangesUpdated: (Bool) -> Void

    init(config: DeviceConfig, model: BridgeModel, adding: Bool = false, confirmingDiscard: Bool = false,
         onBack: @escaping () -> Void, onCancel: (() -> Void)? = nil, onDiscard: (() -> Void)? = nil,
         onKeepEditing: @escaping () -> Void = {}, onChangesUpdated: @escaping (Bool) -> Void = { _ in }) {
        _draft = State(initialValue: DeviceEditDraft(config: config))
        self.adding = adding
        self.model = model
        self.confirmingDiscard = confirmingDiscard
        self.onBack = onBack
        self.onCancel = onCancel ?? onBack
        self.onDiscard = onDiscard ?? onBack
        self.onKeepEditing = onKeepEditing
        self.onChangesUpdated = onChangesUpdated
    }

    var body: some View {
        let issues = draft.issues(existing: existingConfigs)
        VStack(alignment: .leading, spacing: 8) {
            Form {
                Section("设备") {
                    field(.name, issues) { TextField("设备名称", text: $draft.config.name) }
                    LabeledContent("蓝牙地址", value: draft.config.address)
                    Picker("接入方式", selection: $draft.config.mode) {
                        Text("虚拟串口 PTY").tag(AccessMode.pty)
                        Text("Raw TCP").tag(AccessMode.tcp)
                    }.pickerStyle(.segmented)
                }
                switch draft.config.mode {
                case .tcp:
                    Section("Raw TCP") {
                        field(.port, issues) { TextField("本机 TCP 端口", text: $draft.portText) }
                        endpoint("终端连接地址")
                    }
                case .pty:
                    Section("虚拟串口 PTY") {
                        field(.alias, issues) { TextField("固定路径别名", text: $draft.config.alias) }
                        endpoint("终端串口路径")
                        Text("请只打开一个串口客户端。多个进程写入同一个 PTY 时，macOS 会合并它们的输入。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("连接恢复") {
                    Toggle("断线后自动重连", isOn: $draft.config.autoReconnect)
                    field(.retry, issues) {
                        TextField("最大重连间隔（秒）", text: $draft.retryText)
                            .disabled(!draft.config.autoReconnect)
                    }
                    Toggle("允许登录后恢复此设备", isOn: $draft.config.restore)
                }
            }
            .formStyle(.grouped)
            // Show a field's problem only after the person has edited that field, or tried to save.
            .onChange(of: draft.config.name) { touched.insert(.name) }
            .onChange(of: draft.portText) { touched.insert(.port) }
            .onChange(of: draft.config.alias) { touched.insert(.alias) }
            .onChange(of: draft.retryText) { touched.insert(.retry) }
            .onChange(of: draft.hasChanges, initial: true) { _, changed in onChangesUpdated(changed) }
            if configurationChanged {
                Text("设备配置已更新，请返回后重新打开配置。").foregroundStyle(.orange).padding(.horizontal)
            } else if needsServiceCheck {
                Text("设备的配对或串口服务状态已变化，请返回设备列表重新检测。").foregroundStyle(.orange).padding(.horizontal)
            }
            if let notice = model.notice { Text(notice).foregroundStyle(.orange).padding(.horizontal).textSelection(.enabled) }
            Divider()
            if confirmingDiscard {
                HStack {
                    Text("放弃未保存的修改？").font(.callout)
                    Spacer()
                    Button("继续编辑", action: onKeepEditing).keyboardShortcut(.cancelAction)
                    Button("放弃修改", role: .destructive, action: onDiscard)
                }.padding(.horizontal, 12).padding(.bottom, 12)
            } else {
                HStack {
                    Spacer()
                    Button("取消", action: onCancel).keyboardShortcut(.cancelAction).disabled(model.busy)
                    Button("保存") { save() }.keyboardShortcut(.defaultAction)
                        .disabled(configurationChanged || needsServiceCheck || model.busy || !model.isOnline)
                }.padding(.horizontal, 12).padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder private func field<Content: View>(_ field: DeviceEditDraft.Field, _ issues: [DeviceEditDraft.Field: String],
                                                   @ViewBuilder content: () -> Content) -> some View {
        // Two rows in the grouped form: the control keeps its native label layout, the message sits right under it.
        content()
        if touched.contains(field), let message = issues[field] {
            Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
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
        guard !configurationChanged, !needsServiceCheck, !model.busy, model.isOnline else { return }
        guard let output = try? draft.configurationForSave(existing: existingConfigs) else {
            // Reveal every problem in the active mode at once, next to its field.
            touched = [.name, .port, .alias, .retry]
            return
        }
        model.run(Command(.save, device: output), success: onBack)
    }
}
