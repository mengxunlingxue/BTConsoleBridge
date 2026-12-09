import AppKit
import BridgeShared
import SwiftUI

private struct DiagnosticActionsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var showsDiagnosticActions: Bool {
        get { self[DiagnosticActionsKey.self] }
        set { self[DiagnosticActionsKey.self] = newValue }
    }
}

struct PanelFooter: View {
    @ObservedObject var model: BridgeModel
    @ObservedObject var navigation: PanelNavigation
    @Environment(\.showsDiagnosticActions) private var showsDiagnosticActions

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Circle().fill(model.isOnline ? Color.green : .secondary).frame(width: 6, height: 6)
                Text(model.isOnline ? "桥接服务已连接" : "桥接服务未连接")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .help("管理端与 BTConsole Bridge Service 的连接状态。每根蓝牙 Console 线的连接状态显示在设备卡片上。")
            Spacer(minLength: 4)
            if showsDiagnosticActions, navigation.entries.isEmpty || navigation.isDiscovery {
                Button { navigation.push(.diagnostics) } label: {
                    Label("诊断日志", systemImage: "list.bullet.rectangle")
                }
                .disabled(model.state?.pairingAddress != nil)
            }
            if navigation.entries.isEmpty {
                Button { navigation.push(.settings) } label: {
                    Label("设置", systemImage: "gearshape")
                }
                ServiceActionsMenu(model: model, navigation: navigation)
                    .frame(width: 30, height: 18)
            }
            version
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var version: some View {
        let app = model.managementVersion
        let agent = model.state?.version
        if let visible = app ?? agent {
            let mismatch = app != nil && agent != nil && app != agent
            let details = "管理端 " + (app ?? "未知") + "，桥接服务 " + (agent ?? "未连接")
            HStack(spacing: 3) {
                if mismatch { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                Text(verbatim: "v" + visible)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(mismatch ? "版本不一致，" + details : "版本 " + visible)
            .accessibilityHint(details)
            .help(details)
        }
    }
}

// Keep the native menu tree intact while SwiftUI refreshes the surrounding device status.
// Rebuilding the menu while it is open would interrupt AppKit's hover tracking.
private struct ServiceActionsMenu: NSViewRepresentable {
    @ObservedObject var model: BridgeModel
    let navigation: PanelNavigation

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.controlSize = .small
        button.imagePosition = .imageOnly
        button.menu = context.coordinator.makeMenu()
        button.setAccessibilityLabel("更多操作")
        button.toolTip = "更多操作"
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.owner = self
        if let menu = button.menu { context.coordinator.refreshItems(in: menu) }
    }

    @MainActor final class Coordinator: NSObject, NSMenuDelegate {
        private enum Action: Int {
            case reconnect = 1, disconnect, stop, prepareUpdate, quitInterface, stopAndQuit, checkUpdates
            case diagnostics, exportDiagnostics
        }

        private static let stopAndQuitTitle = "断开所有设备并退出"

        var owner: ServiceActionsMenu
        init(_ owner: ServiceActionsMenu) { self.owner = owner }

        func makeMenu() -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.delegate = self
            // A pull-down uses its first item as the button face.
            let face = NSMenuItem()
            face.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)
            menu.addItem(face)
            add(.checkUpdates, "检查更新…", to: menu)
            menu.addItem(.separator())
            add(.reconnect, "重新连接全部设备", to: menu)
            add(.disconnect, "断开全部设备", to: menu)
            menu.addItem(.separator())
            add(.diagnostics, "诊断日志", to: menu)
            add(.exportDiagnostics, "导出诊断报告…", to: menu)
            menu.addItem(.separator())
            add(.stop, "停止桥接服务", to: menu)
            add(.prepareUpdate, "准备更新并退出…", to: menu)
            menu.addItem(.separator())
            let quit = add(.quitInterface, "退出（保持连接）", to: menu, key: "q")
            quit.toolTip = "关闭菜单栏应用，桥接服务和已连接的设备继续运行。"
            let stopAndQuit = add(.stopAndQuit, Self.stopAndQuitTitle, to: menu, key: "q")
            stopAndQuit.keyEquivalentModifierMask = [.command, .option]
            stopAndQuit.toolTip = "停止桥接服务，断开所有设备，然后退出 BTConsole Bridge。"
            return menu
        }

        @discardableResult
        private func add(_ action: Action, _ title: String, to menu: NSMenu, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: #selector(selectAction(_:)), keyEquivalent: key)
            item.target = self
            item.tag = action.rawValue
            return item
        }

        func menuNeedsUpdate(_ menu: NSMenu) { refreshItems(in: menu) }

        func refreshItems(in menu: NSMenu) {
            for item in menu.items {
                if let submenu = item.submenu { refreshItems(in: submenu) }
                guard let action = Action(rawValue: item.tag) else { continue }
                let enabled = canPerform(action)
                if item.isEnabled != enabled { item.isEnabled = enabled }
                if action == .stop || action == .stopAndQuit {
                    let title = action == .stop ? "停止桥接服务" : Self.stopAndQuitTitle
                    let current = title + (owner.model.needsStopConfirmation ? "…" : "")
                    if item.title != current { item.title = current }
                }
            }
        }

        private func canPerform(_ action: Action) -> Bool {
            let model = owner.model
            switch action {
            case .checkUpdates: return true
            case .diagnostics: return model.state?.pairingAddress == nil
            case _ where model.busy: return false
            case .exportDiagnostics: return model.isOnline
            case .reconnect: return model.state?.devices.isEmpty == false
            case .disconnect: return model.state?.devices.contains(where: \.desired) == true
            case .stop: return model.isOnline
            case .quitInterface: return model.canQuitKeepingService
            case .prepareUpdate, .stopAndQuit: return true
            }
        }

        @objc private func selectAction(_ sender: NSMenuItem) {
            guard let action = Action(rawValue: sender.tag), canPerform(action) else { return }
            let model = owner.model
            switch action {
            case .checkUpdates:
                owner.navigation.push(.softwareUpdate)
                BridgeUpdater.shared.check()
            case .reconnect: model.run(Command(.reconnectAll))
            case .disconnect: model.run(Command(.disconnectAll))
            case .stop: owner.navigation.requestServiceStop(model, andQuit: false)
            case .prepareUpdate: owner.navigation.push(.prepareUpdate)
            case .diagnostics: owner.navigation.push(.diagnostics)
            case .exportDiagnostics:
                model.notice = nil
                do { try DiagnosticExport.save(model) } catch { model.notice = error.localizedDescription }
            case .quitInterface: model.quitKeepingService()
            case .stopAndQuit: owner.navigation.requestServiceStop(model, andQuit: true)
            }
        }
    }
}
