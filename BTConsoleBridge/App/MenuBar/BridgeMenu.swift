import BridgeShared
import SwiftUI

enum PanelDestination {
    case discovery, editor(DeviceConfig, adding: Bool), diagnostics, historical(HardwareReport)
    case settings, softwareUpdate, probe(DeviceConfig), remove(DeviceConfig), stopService(andQuit: Bool), prepareUpdate, quitFailure(String)

    var title: String {
        switch self {
        case .discovery: return "扫描蓝牙设备"
        case .editor(_, let adding): return adding ? "添加设备" : "编辑设备配置"
        case .diagnostics: return "诊断日志"
        case .historical: return "历史验证报告"
        case .settings: return "设置"
        case .softwareUpdate: return "软件更新"
        case .probe: return "硬件验证"
        case .remove: return "移除设备配置"
        case .stopService(let andQuit): return andQuit ? "停止桥接服务并退出" : "停止桥接服务"
        case .prepareUpdate: return "准备更新并退出"
        case .quitFailure: return "未收到桥接服务的停止确认"
        }
    }

    /// Pages whose local state (scan filter, form draft, probe options) must survive another page on top.
    /// Other pages are rebuilt from the model, so they are unmounted while hidden.
    var keepsStateWhileHidden: Bool {
        switch self {
        case .discovery, .editor, .probe: return true
        default: return false
        }
    }
}

@MainActor
final class PanelNavigation: ObservableObject {
    struct Entry: Identifiable {
        let id = UUID()
        let destination: PanelDestination
    }

    @Published private(set) var entries = [Entry]() {
        didSet {
            // A notice belongs to the page that started the operation. Leaving that page clears it.
            if entries.last?.id != oldValue.last?.id { pageChanged?() }
        }
    }
    var pageChanged: (() -> Void)?
    @Published private(set) var unsavedEntries = Set<UUID>()
    @Published private(set) var discardPrompt: UUID?
    @Published private(set) var optionHeld = false
    func setOptionHeld(_ held: Bool) {
        if optionHeld != held { optionHeld = held }
    }

    @Published var available = CGSize(width: 452, height: 650)
    @Published private(set) var terminalApplications = TerminalApplications.snapshot()
    func refreshTerminalApplications() {
        let current = TerminalApplications.snapshot()
        if terminalApplications != current { terminalApplications = current }
    }

    var isDiscovery: Bool { if case .discovery = entries.last?.destination { return true }; return false }
    var isSettings: Bool { if case .settings = entries.last?.destination { return true }; return false }
    var isSoftwareUpdate: Bool { if case .softwareUpdate = entries.last?.destination { return true }; return false }
    func push(_ destination: PanelDestination) { entries.append(Entry(destination: destination)) }
    func back(from id: UUID) {
        guard entries.last?.id == id else { return }
        forget(id)
        entries.removeLast()
    }

    /// The back button and Esc on a page. An editor with changes asks before discarding them.
    func requestBack(from id: UUID) {
        guard entries.last?.id == id else { return }
        if unsavedEntries.contains(id) {
            discardPrompt = id
        } else {
            back(from: id)
        }
    }

    func keepEditing() { discardPrompt = nil }

    func setUnsavedChanges(_ unsaved: Bool, for id: UUID) {
        guard entries.contains(where: { $0.id == id }) else { return }
        if unsaved { unsavedEntries.insert(id) } else { unsavedEntries.remove(id) }
        if !unsaved, discardPrompt == id { discardPrompt = nil }
    }

    private func forget(_ id: UUID) {
        unsavedEntries.remove(id)
        if discardPrompt == id { discardPrompt = nil }
    }

    func finishEditing(from id: UUID, addedDevice: Bool) {
        guard entries.last?.id == id else { return }
        forget(id)
        entries.removeLast()
        if addedDevice, isDiscovery { entries.removeLast() }
    }

    func requestServiceStop(_ model: BridgeModel, andQuit: Bool) {
        guard !model.busy else { return }
        guard model.needsShutdown else {
            if andQuit { model.quit() }
            return
        }
        if model.needsStopConfirmation {
            showStopConfirmation(andQuit: andQuit)
        } else {
            performServiceStop(model, andQuit: andQuit, confirmedCount: 0)
        }
    }

    private func showStopConfirmation(andQuit: Bool) {
        if case .stopService(let current) = entries.last?.destination, current == andQuit { return }
        push(.stopService(andQuit: andQuit))
    }

    func performServiceStop(_ model: BridgeModel, andQuit: Bool, confirmedCount: Int, from id: UUID? = nil) {
        model.stopService(confirmedCount: confirmedCount, andQuit: andQuit) { result in
            switch result {
            case .success:
                if let id { self.back(from: id) }
            case .failure(let error):
                if model.isOnline && model.activeCount != confirmedCount {
                    self.showStopConfirmation(andQuit: andQuit)
                } else if andQuit && !model.isOnline {
                    self.push(.quitFailure(error.localizedDescription))
                } else if !model.isOnline, let id {
                    self.back(from: id)
                }
            }
        }
    }

    func leaveDiagnosticPages() {
        entries.removeAll { entry in
            switch entry.destination {
            case .diagnostics, .historical: return true
            default: return false
            }
        }
    }
}

struct BridgeMenu: View {
    @ObservedObject var model: BridgeModel
    @ObservedObject var navigation: PanelNavigation
    let forceQuit: () -> Void
    @ViewState private var homeContentHeight: CGFloat = 132

    var body: some View {
        let visibleID = navigation.entries.last?.id
        VStack(spacing: 0) {
            ZStack {
                DeviceManagerView(model: model, terminalApplications: navigation.terminalApplications,
                                  homeContentHeight: $homeContentHeight, navigate: navigation.push)
                    .panelPageVisible(visibleID == nil)
                // Keep earlier pages mounted so returning to a scan preserves its filter and results.
                ForEach(navigation.entries) { entry in
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            Button { navigation.requestBack(from: entry.id) } label: {
                                Label("返回", systemImage: "chevron.left")
                            }
                            .buttonStyle(.borderless)
                            .disabled((model.busy && !navigation.isSoftwareUpdate) || (navigation.isDiscovery && model.state?.pairingAddress != nil))
                            Text(entry.destination.title).font(.headline)
                            Spacer()
                        }.padding(.horizontal, 14).padding(.vertical, 11)
                        Divider()
                        if entry.id == visibleID || entry.destination.keepsStateWhileHidden {
                            page(entry).frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Spacer()
                        }
                    }
                    .panelPageVisible(entry.id == visibleID)
                }
            }
            Divider()
            PanelFooter(model: model, navigation: navigation)
        }
        .environment(\.showsDiagnosticActions, navigation.optionHeld)
        .frame(width: min(452, max(280, navigation.available.width - 24)),
               height: min(preferredHeight, max(180, navigation.available.height - 40)))
    }

    private var preferredHeight: CGFloat {
        if navigation.isSoftwareUpdate { return 230 }
        if !navigation.entries.isEmpty { return 510 }
        return min(570, max(195, homeContentHeight + 92))
    }

    @ViewBuilder
    private func page(_ entry: PanelNavigation.Entry) -> some View {
        let back = { navigation.back(from: entry.id) }
        switch entry.destination {
        case .discovery:
            DiscoveryView(model: model, navigate: navigation.push)
        case .editor(let config, let adding):
            DeviceEditor(config: config, model: model, adding: adding,
                         confirmingDiscard: navigation.discardPrompt == entry.id,
                         onBack: { navigation.finishEditing(from: entry.id, addedDevice: adding) },
                         onCancel: { navigation.requestBack(from: entry.id) },
                         onDiscard: back,
                         onKeepEditing: navigation.keepEditing,
                         onChangesUpdated: { navigation.setUnsavedChanges($0, for: entry.id) })
        case .settings:
            BridgeSettingsView(model: model, terminalApplications: navigation.terminalApplications)
        case .softwareUpdate:
            Form { UpdateCheckControls(updater: .shared) }
                .formStyle(.grouped)
        case .diagnostics:
            DiagnosticsView(model: model, navigate: navigation.push)
        case .historical(let report):
            HistoricalProbeView(report: report)
        case .probe(let config):
            HardwareProbeView(config: config, model: model)
        case .remove(let config):
            confirmation("移除“" + config.name + "”后会停止桥接并删除固定访问路径，系统蓝牙配对会保留。",
                         actionTitle: "移除配置", cancel: back) {
                model.run(Command(.remove, address: config.address), success: back)
            }
        case .stopService(let andQuit):
            let count = model.activeCount
            let impact = !model.isOnline ? "暂时无法取得连接数。" :
                (count == 0 ? "当前没有已连接的设备。" : "将断开当前已连接的 \(count) 台设备。")
            let outcome = andQuit ? "菜单栏应用也会退出。" : "可在设备首页重新启动桥接服务。"
            confirmation(impact + outcome, actionTitle: andQuit ? "停止桥接服务并退出" : "停止桥接服务", cancel: back) {
                navigation.performServiceStop(model, andQuit: andQuit, confirmedCount: count, from: entry.id)
            }
        case .prepareUpdate:
            confirmation("更新准备会停止桥接、配对和硬件验证，保留设备配置与报告。下次打开应用时会恢复原先启用的桥接服务。",
                         actionTitle: "准备更新并退出", cancel: back, action: model.prepareForUpdate)
        case .quitFailure(let message):
            confirmation(message, actionTitle: "仅退出管理界面", cancel: back, action: forceQuit)
        }
    }

    private func confirmation(_ text: String, actionTitle: String, cancel: @escaping () -> Void,
                              action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(text).fixedSize(horizontal: false, vertical: true)
            if let notice = model.notice {
                Text(notice).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack {
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button(actionTitle, role: .destructive, action: action).keyboardShortcut(.defaultAction)
            }.disabled(model.busy)
            Spacer()
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension View {
    func panelPageVisible(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .disabled(!visible)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}
