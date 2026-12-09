import AppKit
import BridgeShared
import SwiftUI

struct DeviceManagerView: View {
    @ObservedObject var model: BridgeModel
    let terminalApplications: TerminalApplications
    @Binding var homeContentHeight: CGFloat
    let navigate: (PanelDestination) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("BTConsole Bridge").font(.title3.weight(.semibold))
                Spacer()
                Button {
                    navigate(.discovery)
                    if model.state?.scanning == false { model.run(Command(.scan)) }
                } label: {
                    Label("扫描设备", systemImage: "antenna.radiowaves.left.and.right")
                }
                .disabled(!model.isOnline || model.busy)
                .help(scanUnavailableReason ?? "扫描附近的蓝牙 Console 线")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let state = model.state {
                        if !state.powered { bluetoothStatus(state.bluetoothAuthorization) }
                        if state.devices.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("尚未配置设备", systemImage: "cable.connector").font(.headline)
                                Text("点“扫描设备”，选择要接入的蓝牙 Console 线。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 8)
                        } else {
                            if state.devices.count > 1 {
                                Text("已连接 \(model.activeCount) / \(state.devices.count) 台设备")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(state.devices, id: \.config.address) { status in
                                DeviceRow(status: status, model: model, terminalApplications: terminalApplications, navigate: navigate)
                            }
                        }
                    } else {
                        ServiceSetupView(model: model).padding(.vertical, 6)
                    }
                    if let notice = model.notice {
                        HStack(alignment: .firstTextBaseline) {
                            Label(notice, systemImage: "exclamationmark.triangle")
                                .font(.caption).textSelection(.enabled)
                            Spacer(minLength: 4)
                            Button { model.notice = nil } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain).accessibilityLabel("关闭提示")
                        }.foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: {
                    homeContentHeight = $0
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .controlSize(.small)
    }

    private var scanUnavailableReason: String? {
        if !model.isOnline {
            return model.needsServiceAction ? "请先在下方“" + model.startServiceTitle + "”，再扫描设备。" : "正在连接桥接服务，连接后即可扫描。"
        }
        return model.busy ? "正在处理其他操作，请稍候。" : nil
    }

    private func bluetoothStatus(_ authorization: String) -> some View {
        let message: String
        switch authorization {
        case "notDetermined": message = "等待蓝牙授权，请在系统提示中允许访问。"
        case "denied", "restricted": message = "蓝牙访问" + bluetoothPermissionTitle(authorization) + "，请检查系统蓝牙隐私设置。"
        default: message = "蓝牙控制器尚未就绪，请确认蓝牙已开启。"
        }
        return Label(message, systemImage: "antenna.radiowaves.left.and.right.slash")
            .font(.caption).foregroundStyle(.secondary)
    }
}

private struct DeviceRow: View {
    let status: DeviceStatus
    @ObservedObject var model: BridgeModel
    let terminalApplications: TerminalApplications
    let navigate: (PanelDestination) -> Void

    @AppStorage(TerminalPreference.defaultsKey) private var serialTerminal = TerminalPreference.defaultPTY
    @AppStorage(TerminalPreference.tcpDefaultsKey) private var tcpTerminal = TerminalPreference.defaultTCP
    @ViewState private var openingTerminal = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        identity.frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)
                        primaryAction.fixedSize().disabled(model.busy)
                        deviceMenu.disabled(model.busy)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack { identity; Spacer(); deviceMenu.disabled(model.busy) }
                        primaryAction.disabled(model.busy)
                    }
                }
                if let issue = status.localIssue {
                    Label("本地入口异常 · " + issue, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
                if let message = connectionMessage {
                    Text(message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    if rfcommTimedOut {
                        Text("请检查线材电源，并确认其他终端已释放连接。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                DisclosureGroup("连接详情") { connectionDetails }
                    .font(.callout)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: status.config.name)
                .font(.headline).lineLimit(2).help(status.config.name)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "circle.fill").font(.system(size: 6))
                    .foregroundStyle(phaseColor(status.phase))
                    .symbolEffect(.pulse, isActive: phaseInProgress(status.phase))
                    .accessibilityHidden(true)
                Text(phaseTitle(status.phase) + " · " + summary)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var modeTitle: String { status.config.mode == .pty ? "虚拟串口" : "Raw TCP" }

    private var summary: String {
        guard status.phase == "connected" else { return modeTitle }
        if status.config.mode == .pty { return status.localReady == true ? "串口已就绪" : modeTitle }
        return modeTitle + " " + endpointStatus
    }

    private var deviceMenu: some View {
        Menu {
            Button("复制连接命令", action: copyCommand)
            Button("编辑配置…") { navigate(.editor(status.config, adding: false)) }
            Button("硬件验证…") { navigate(.probe(status.config)) }
            if status.desired && !canCancelPendingConnection {
                Divider()
                Button("断开设备") { setConnection(false) }
            }
            Divider()
            Button("移除设备配置…", role: .destructive) { navigate(.remove(status.config)) }
        } label: {
            Label("更多设备操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("更多设备操作").help("更多设备操作")
    }

    private var canCancelPendingConnection: Bool {
        status.desired && (status.phase == "connecting" || status.phase == "waitingPower")
    }

    private func setConnection(_ desired: Bool) {
        model.run(Command(desired ? .connect : .disconnect, address: status.config.address))
    }

    @ViewBuilder private var primaryAction: some View {
        if status.phase == "connected" {
            let preference = status.config.mode == .pty ? serialTerminal : tcpTerminal
            let app = TerminalLauncher.applicationName(for: status.config, preference: preference,
                                                       applications: terminalApplications)
            Button {
                openingTerminal = true
                Task { @MainActor in
                    defer { openingTerminal = false }
                    do {
                        let current = try await model.configurationForTerminal(matching: status.config)
                        try await TerminalLauncher.open(current, preference: preference)
                    } catch { model.notice = error.localizedDescription }
                }
            } label: {
                Label(openingTerminal ? "正在打开…" : (app == "Terminal.app" ? "打开 macOS 终端" : "打开 " + app),
                      systemImage: "terminal")
            }
            .primaryDeviceButton()
            .disabled(openingTerminal || status.terminalUnavailableReason != nil)
            .help(status.terminalUnavailableReason ?? "打开新的终端会话")
        } else if status.phase == "testing" {
            Button("查看验证") { navigate(.probe(status.config)) }
        } else if status.phase == "needsPairing" {
            Button("重新配对…") {
                navigate(.discovery)
                model.run(Command(.pair, address: status.config.address))
            }.disabled(model.state?.pairingAddress != nil)
        } else if canCancelPendingConnection {
            Button("取消连接") { setConnection(false) }
        } else {
            Button(status.desired ? "立即重连" : "连接设备") { setConnection(true) }
                .primaryDeviceButton()
        }
    }

    private var connectionMessage: String? {
        if let attempt = status.retryAttempt, attempt > 0 {
            if status.phase == "retrying", let detail = status.detail {
                return "等待第 \(attempt) 次重试 · " + detail
            }
            if status.phase == "connecting", let lastError = status.lastConnectionError {
                return "第 \(attempt) 次重试 · 上次失败：" + lastError
            }
        }
        if let detail = status.detail, !detail.isEmpty, detail != status.localIssue {
            return detail
        }
        if status.desired, let lastError = status.lastConnectionError {
            return "上次失败：" + lastError
        }
        return nil
    }

    /// Older agents send no failure kind, so fall back to their message text.
    private var rfcommTimedOut: Bool {
        if let kind = status.lastConnectionErrorKind { return kind == ConnectionFailureKind.rfcommTimeout }
        return status.lastConnectionError?.contains("RFCOMM 连接超时") == true
    }

    private var endpointStatus: String {
        guard let ready = status.localReady else { return "入口状态未知" }
        if !ready { return status.localIssue == nil ? "正在准备" : "入口不可用" }
        if status.config.mode == .pty { return "串口已就绪" }
        if status.tcpClientAttached == true { return "终端已接入" }
        return status.phase == "connected" ? "等待终端接入" : "已监听 · 等待蓝牙连接"
    }

    private var connectionDetails: some View {
        let isPTY = status.config.mode == .pty
        let value = isPTY
            ? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".btconsole/devices", isDirectory: true)
                .appendingPathComponent(status.config.alias).path
            : "127.0.0.1:\(status.config.port)"
        return VStack(alignment: .leading, spacing: 7) {
            Divider()
            HStack {
                Text(modeTitle + " · " + endpointStatus)
                Spacer()
                Button(isPTY ? "复制路径" : "复制地址") { copy(value) }.buttonStyle(.link)
            }
            Text(verbatim: value)
                .font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            LabeledContent("蓝牙地址") { Text(verbatim: status.config.address).textSelection(.enabled) }
            if let channel = status.channel { LabeledContent("RFCOMM 通道", value: String(channel)) }
            LabeledContent("接收 / 发送", value: formatBytes(status.rx) + " / " + formatBytes(status.tx))
            LabeledContent("自动重连", value: status.config.autoReconnect ? "已开启" : "已关闭")
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
    }

    private func copyCommand() {
        do { copy(try TerminalLauncher.command(for: status.config)) }
        catch { model.notice = error.localizedDescription }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

func phaseTitle(_ phase: String) -> String {
    switch phase {
    case "idle": return "未连接"
    case "connecting": return "连接中"
    case "connected": return "蓝牙已连接"
    case "retrying": return "等待重连"
    case "waitingPower": return "等待蓝牙电源"
    case "needsPairing": return "需要配对"
    case "error": return "连接异常"
    case "testing": return "验证中"
    default: return phase
    }
}

func phaseColor(_ phase: String) -> Color {
    switch phase {
    case "connected": return .green
    // Working toward a connection: blue, and pulsing, so it never reads as the grey "not connected".
    case "connecting", "retrying", "waitingPower", "testing": return .blue
    case "needsPairing", "error": return .orange
    default: return .secondary
    }
}

func phaseInProgress(_ phase: String) -> Bool {
    ["connecting", "retrying", "waitingPower", "testing"].contains(phase)
}

private func formatBytes(_ count: UInt64) -> String {
    if count == 0 { return "0 B" }
    return ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
}


private extension View {
    @ViewBuilder func primaryDeviceButton() -> some View {
        if #available(macOS 26.0, *) { buttonStyle(.glassProminent) }
        else { buttonStyle(.borderedProminent) }
    }
}
