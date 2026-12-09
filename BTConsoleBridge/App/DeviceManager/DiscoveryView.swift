import BridgeShared
import SwiftUI

struct DiscoveryView: View {
    @ObservedObject var model: BridgeModel
    let navigate: (PanelDestination) -> Void
    @ViewState private var showAll = false
    @ViewState private var query = ""
    @ViewState private var fallbackPairAddress: String?
    @ViewState private var confirmRestart = false
    @ViewState private var pin = ""
    @ViewState private var openedAt = Date()
    @ViewState private var inspectedAddress: String?

    private var lacksInspection: Bool {
        guard let version = model.state?.version else { return false }
        return version.compare("0.1.1", options: .numeric) == .orderedAscending
    }

    private var agentNeedsUpdate: Bool {
        guard let version = model.state?.version, let managementVersion = model.managementVersion else { return false }
        return version.compare(managementVersion, options: .numeric) == .orderedAscending
    }
    private var checking: Bool { model.state?.nearby.contains { $0.sppStatus == .checking } == true }
    private var actionsUnavailable: Bool {
        !model.isOnline || checking || model.state?.pairingAddress != nil || model.busy
    }

    var body: some View {
        let inventory = DiscoveryInventory(model.state)
        let visible = showAll ? inventory.all.filter { $0.matches(query) } : inventory.consoles
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("设备范围", selection: $showAll) {
                    Text("Console 设备（\(inventory.consoles.count)）").tag(false)
                    Text("全部设备（\(inventory.all.count)）").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                if model.state?.scanning == true {
                    ProgressView().controlSize(.small)
                    Button("停止扫描") { model.run(Command(.stopScan)) }
                } else {
                    Button("重新扫描") { model.run(Command(.scan)) }.disabled(actionsUnavailable)
                }
            }
            if showAll {
                TextField("搜索设备名称或蓝牙地址", text: $query).textFieldStyle(.roundedBorder)
            }
            pairingControls
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if agentNeedsUpdate { updateControls }
                    feedback(inventory)
                    if visible.isEmpty {
                        emptyResults.frame(maxWidth: .infinity)
                    } else if showAll {
                        ForEach(visible, content: discoveryRow)
                    } else {
                        let known = visible.filter(\.isConsole)
                        if !known.isEmpty {
                            Text("已识别或已配置").font(.subheadline.weight(.semibold))
                            ForEach(known, content: discoveryRow)
                        }
                        let pending = visible.filter(\.isNameHint)
                        if !pending.isEmpty {
                            Text("待检测 · 名称含 SPP").font(.subheadline.weight(.semibold))
                            ForEach(pending, content: discoveryRow)
                        }
                    }
                }
            }
        }
        .padding(12)
        .disabled(model.busy)
        .onChange(of: model.state?.pairingAddress) { pin = "" }
        .onDisappear {
            pin = ""
            if model.state?.scanning == true { model.run(Command(.stopScan)) }
        }
    }

    @ViewBuilder private func feedback(_ inventory: DiscoveryInventory) -> some View {
        if let notice = model.notice {
            Text(notice).foregroundStyle(.orange).textSelection(.enabled)
        } else if !showAll, let inspectedAddress,
                  let item = inventory.all.first(where: { $0.id == inspectedAddress }),
                  !item.isConsole, item.found?.sppStatus == .unsupported {
            Text("“" + item.name + "”的检测结果：" + (item.found?.sppDetail ?? serviceText(item)))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        } else if let latest = model.state?.logs.last, latest.date >= openedAt,
                  latest.address == model.state?.pairingAddress || latest.message.contains("配对") {
            Text(latest.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private var updateControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(lacksInspection ? "更新桥接服务后即可检测串口服务。"
                 : "桥接服务有待更新，可重新注册以使用新版串口检测。").font(.caption)
            if confirmRestart {
                Text("重新注册并重启桥接服务后，使用中的终端需要重新接入。").font(.caption)
                HStack {
                    Button("重新注册并重启") {
                        confirmRestart = false
                        model.startService(repair: true)
                    }.disabled(actionsUnavailable)
                    Button("取消") { confirmRestart = false }
                }
            } else {
                Button("更新桥接服务…") {
                    fallbackPairAddress = nil
                    confirmRestart = true
                }.disabled(actionsUnavailable)
            }
        }
    }

    private func discoveryRow(_ entry: DiscoveryEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.name).font(.headline).lineLimit(2)
                Spacer(minLength: 4)
                rowActions(entry)
            }
            Text(entry.id + " · " + sourceText(entry)).font(.caption).foregroundStyle(.secondary)
            Text(serviceText(entry)).font(.caption).foregroundStyle(entry.channel == nil ? Color.secondary : .green)
            if let detail = entry.found?.sppDetail, !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if showAll, fallbackPairAddress == entry.id, let item = entry.found,
               item.sppStatus == .unknown, !item.paired, item.sppDetail != nil {
                Text("尚未确认“\(item.name)”的串口服务。确认这是你的 Console 线后，可以先配对再检测。")
                    .font(.caption)
                HStack {
                    Button("配对并检测") {
                        fallbackPairAddress = nil
                        pairIfStillUnknown(item.address)
                    }.disabled(actionsUnavailable || lacksInspection)
                    Button("取消") { fallbackPairAddress = nil }
                }
            }
            Divider().padding(.top, 4)
        }
    }

    @ViewBuilder private var emptyResults: some View {
        if !model.isOnline {
            ContentUnavailableView("桥接服务未连接", systemImage: "cable.connector")
        } else if !showAll {
            ContentUnavailableView {
                Label("暂无已识别的 Console 设备", systemImage: "cable.connector")
            } description: {
                Text("让 Console 线进入可发现模式。也可以在全部设备中按名称或地址找到它，再检测串口服务。")
            } actions: {
                Button("查看全部设备") { showAll = true }
            }
        } else if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView("没有匹配的设备", systemImage: "magnifyingglass", description: Text("试试设备名称或蓝牙地址的一部分。"))
        } else {
            ContentUnavailableView(model.state?.scanning == true ? "正在查找设备" : "尚未发现设备",
                                   systemImage: "antenna.radiowaves.left.and.right",
                                   description: Text("打开 Console 线电源，并按设备说明进入可发现模式。"))
        }
    }

    private func sourceText(_ entry: DiscoveryEntry) -> String {
        var parts: [String] = []
        if let item = entry.found {
            if entry.seenInScan { parts.append("本轮发现") }
            else if item.paired { parts.append("系统配对记录") }
            if entry.seenInScan || !item.paired { parts.append(item.paired ? "已配对" : "未配对") }
        } else {
            parts.append("无发现记录")
        }
        if entry.config != nil { parts.append("已配置") }
        return parts.joined(separator: " · ")
    }

    private func serviceText(_ entry: DiscoveryEntry) -> String {
        if let channel = entry.channel { return "已识别 SPP · RFCOMM Channel " + String(channel) }
        switch entry.found?.sppStatus {
        case .checking: return "正在检测串口服务…"
        case .unsupported: return "未找到标准 SPP 串口服务"
        default: return entry.isNameHint ? "名称提示 SPP，串口服务尚待检测" : "串口服务待确认"
        }
    }

    @ViewBuilder private func rowActions(_ entry: DiscoveryEntry) -> some View {
        if let item = entry.found {
            if entry.channel != nil {
                if !item.paired {
                    Button("配对") { model.run(Command(.pair, address: item.address)) }
                        .disabled(actionsUnavailable)
                } else if entry.config == nil {
                    Button("配置…") { configure(item) }.disabled(actionsUnavailable)
                }
            } else if item.sppStatus == .checking {
                ProgressView().controlSize(.small).accessibilityLabel("正在检测串口服务")
            } else if item.sppStatus != .unsupported || showAll {
                VStack(alignment: .trailing, spacing: 5) {
                    Button(item.sppStatus == .unsupported ? "重新检测" : "检测串口服务") {
                        inspectedAddress = item.address
                        model.run(Command(.checkSPP, address: item.address))
                    }.disabled(lacksInspection || actionsUnavailable)
                    if showAll, fallbackPairAddress != item.address, item.sppStatus == .unknown, !item.paired, item.sppDetail != nil {
                        Button("先配对再检测…") {
                            confirmRestart = false
                            fallbackPairAddress = item.address
                        }.buttonStyle(.link).font(.caption).disabled(lacksInspection || actionsUnavailable)
                    }
                }
            }
        }
    }

    private func pairIfStillUnknown(_ address: String) {
        guard !actionsUnavailable, let item = model.state?.nearby.first(where: { $0.address == address }),
              item.sppStatus == .unknown, !item.paired, item.sppDetail != nil else { return }
        model.run(Command(.pair, address: address, value: "inspectAfterPair"))
    }

    @ViewBuilder private var pairingControls: some View {
        if let challenge = model.state?.challenge {
            VStack(alignment: .leading, spacing: 8) {
                Label("蓝牙配对 · " + deviceLabel(challenge.address), systemImage: "lock.open")
                    .font(.headline)
                if model.deviceName(for: challenge.address) != nil {
                    Text(verbatim: challenge.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                switch challenge.kind {
                case "pin":
                    SecureField("输入 Console 线的配对 PIN", text: $pin)
                        .onSubmit { sendPIN(challenge.address) }
                    HStack {
                        Button("提交 PIN") { sendPIN(challenge.address) }.disabled(!(1...16).contains(pin.utf8.count))
                        Button("取消配对") { cancelPair(challenge.address) }.keyboardShortcut(.cancelAction)
                    }
                case "confirm":
                    Text("请核对设备显示的验证码 " + formattedNumber(challenge.number))
                    HStack {
                        Button("一致，确认配对") { model.run(Command(.answerConfirmation, address: challenge.address, value: "true")) }
                            .keyboardShortcut(.defaultAction)
                        Button("不一致，拒绝") { model.run(Command(.answerConfirmation, address: challenge.address, value: "false")) }
                            .keyboardShortcut(.cancelAction)
                    }
                case "display":
                    Text("请在设备上输入 " + formattedNumber(challenge.number)).font(.body.monospacedDigit())
                    Button("取消配对") { cancelPair(challenge.address) }.keyboardShortcut(.cancelAction)
                default:
                    Text("正在等待设备完成配对")
                    Button("取消配对") { cancelPair(challenge.address) }.keyboardShortcut(.cancelAction)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
        if let pending = model.state?.pairingAddress, model.state?.challenge == nil {
            HStack {
                ProgressView().controlSize(.small)
                Text("正在配对 · " + deviceLabel(pending)).help(pending)
                Spacer()
                Button("取消配对") { cancelPair(pending) }.keyboardShortcut(.cancelAction)
            }
        }
    }

    private func sendPIN(_ address: String) {
        guard (1...16).contains(pin.utf8.count) else { return }
        model.run(Command(.answerPIN, address: address, value: pin))
        pin = ""
    }

    private func cancelPair(_ address: String) {
        pin = ""
        model.run(Command(.cancelPair, address: address))
    }

    private func deviceLabel(_ address: String) -> String {
        model.deviceName(for: address) ?? address
    }

    private func formattedNumber(_ value: UInt32?) -> String {
        value.map { String(format: "%06u", $0) } ?? "—"
    }

    private func configure(_ item: FoundDevice) {
        guard let existing = model.state?.devices.map(\.config) else { return }
        navigate(.editor(NewDeviceDefaults.configuration(for: item, existing: existing), adding: true))
    }
}
