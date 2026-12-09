import AppKit
import BridgeShared
import SwiftUI

@MainActor
final class MenuBarController: NSObject, NSPopoverDelegate {
    private let model: BridgeModel
    private let navigation = PanelNavigation()
    private let panel = NSPopover()
    private var modifierMonitor: Any?
    private var terminalRefresh: Task<Void, Never>?
    private var pendingPresentation: Task<Void, Never>?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    init(model: BridgeModel) { self.model = model }

    func install(forceQuit: @escaping () -> Void) {
        guard let button = item.button else { return }
        button.image = Self.statusImage()
        button.toolTip = "BTConsole Bridge"
        button.setAccessibilityLabel("BTConsole Bridge")
        button.target = self
        button.action = #selector(toggle)
        // Each page shows only the notices of operations started on it.
        navigation.pageChanged = { [weak model = self.model] in model?.notice = nil }
        let host = NSHostingController(rootView: BridgeMenu(model: model, navigation: navigation, forceQuit: forceQuit))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        panel.behavior = .transient
        panel.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(reportPanelDidClose(_:)),
                                               name: .bridgeReportPanelDidClose, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationBecameActive),
                                               name: NSApplication.didBecomeActiveNotification, object: NSApp)
        // A menu's tracking loop can consume a flagsChanged event before our local monitor sees it.
        NotificationCenter.default.addObserver(self, selector: #selector(refreshModifiers),
                                               name: NSMenu.didEndTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationResignedActive),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        installCommands()
    }

    private static func statusImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: true) { _ in
            let strokes = NSBezierPath()
            strokes.lineWidth = 1.6
            strokes.lineCapStyle = .round
            strokes.lineJoinStyle = .round

            // The Bluetooth rune and terminal prompt use separate strokes at menu-bar scale.
            strokes.move(to: NSPoint(x: 2, y: 5.5))
            strokes.line(to: NSPoint(x: 9, y: 12.5))
            strokes.line(to: NSPoint(x: 5.5, y: 16))
            strokes.line(to: NSPoint(x: 5.5, y: 2))
            strokes.line(to: NSPoint(x: 9, y: 5.5))
            strokes.line(to: NSPoint(x: 2, y: 12.5))
            strokes.move(to: NSPoint(x: 11.5, y: 6))
            strokes.line(to: NSPoint(x: 14.5, y: 9))
            strokes.line(to: NSPoint(x: 11.5, y: 12))
            strokes.move(to: NSPoint(x: 15.5, y: 12.5))
            strokes.line(to: NSPoint(x: 18.5, y: 12.5))
            NSColor.black.setStroke()
            strokes.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    func popoverWillShow(_ notification: Notification) {
        navigation.refreshTerminalApplications()
        // Launch Services associations can change while the settings page is visible.
        terminalRefresh?.cancel()
        terminalRefresh = Task { [weak navigation] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2), tolerance: .milliseconds(250)) }
                catch { return }
                guard !Task.isCancelled, let navigation else { return }
                navigation.refreshTerminalApplications()
            }
        }
        navigation.setOptionHeld(NSEvent.modifierFlags.contains(.option))
        if modifierMonitor == nil {
            modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                self?.navigation.setOptionHeld(event.modifierFlags.contains(.option))
                return event
            }
        }
        model.setPanelVisible(true)
    }

    func popoverDidClose(_ notification: Notification) {
        terminalRefresh?.cancel()
        terminalRefresh = nil
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
        modifierMonitor = nil
        navigation.setOptionHeld(false)
        model.setPanelVisible(false)
    }

    @objc private func applicationBecameActive() {
        guard panel.isShown else { return }
        refreshModifiers()
        navigation.refreshTerminalApplications()
    }

    @objc private func refreshModifiers() {
        if panel.isShown { navigation.setOptionHeld(NSApp.isActive && NSEvent.modifierFlags.contains(.option)) }
    }

    @objc private func applicationResignedActive() {
        navigation.setOptionHeld(false)
        if panel.isShown { panel.performClose(nil) }
    }

    @objc private func toggle() {
        if let pendingPresentation {
            pendingPresentation.cancel()
            self.pendingPresentation = nil
        } else if panel.isShown {
            panel.performClose(nil)
        } else {
            showPanel()
        }
    }

    @objc private func reportPanelDidClose(_ notification: Notification) { showPanel(returningFromFilePanel: true) }

    private func showPanel(returningFromFilePanel: Bool = false) {
        guard pendingPresentation == nil else { return }
        if NSApp.isActive {
            presentPanel(returningFromFilePanel: returningFromFilePanel)
            return
        }
        // A status-item click can leave a different app in front. Finish bringing
        // this running bundle forward before a control starts native menu tracking.
        pendingPresentation = Task { @MainActor [weak self] in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.addsToRecentItems = false
            configuration.allowsRunningApplicationSubstitution = false
            configuration.promptsUserIfNeeded = false
            do {
                _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
            } catch {
                guard !Task.isCancelled else { return }
                NSApp.activate()
            }
            guard !Task.isCancelled, let self else { return }
            self.pendingPresentation = nil
            self.presentPanel(returningFromFilePanel: returningFromFilePanel)
        }
    }

    private func presentPanel(returningFromFilePanel: Bool) {
        guard let button = item.button else { return }
        if let screen = button.window?.screen {
            navigation.available = screen.visibleFrame.size
        }
        if !panel.isShown {
            if !returningFromFilePanel && !NSEvent.modifierFlags.contains(.option) { navigation.leaveDiagnosticPages() }
            panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        panel.contentViewController?.view.window?.makeKey()
    }

    func showTerminationError(_ message: String) {
        navigation.push(.quitFailure(message))
        showPanel()
    }

    func showFirstInstall() { showPanel() }

    @objc private func settings() {
        if !navigation.isSettings && model.state?.pairingAddress == nil { navigation.push(.settings) }
        showPanel()
    }

    @objc private func scan() {
        guard model.isOnline, !model.busy else { return }
        if !navigation.isDiscovery && model.state?.pairingAddress == nil { navigation.push(.discovery) }
        showPanel()
        if model.state?.pairingAddress == nil, model.state?.scanning == false { model.run(Command(.scan)) }
    }

    @objc private func quitKeepingService() {
        guard model.canQuitKeepingService else {
            model.quitKeepingService()  // Explains a pending pairing in the panel.
            showPanel()
            return
        }
        model.quitKeepingService()
    }

    @objc private func stopAndQuit() {
        if model.needsShutdown { showPanel() }
        navigation.requestServiceStop(model, andQuit: true)
    }

    private func installCommands() {
        let menu = NSMenu()
        let appMenu = NSMenu()
        menu.addItem(withTitle: "BTConsole Bridge", action: nil, keyEquivalent: "").submenu = appMenu
        appMenu.addItem(withTitle: "设置…", action: #selector(settings), keyEquivalent: ",").target = self
        let scanItem = appMenu.addItem(withTitle: "扫描蓝牙设备…", action: #selector(scan), keyEquivalent: "r")
        scanItem.target = self
        scanItem.keyEquivalentModifierMask = [.command, .shift]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出（保持连接）", action: #selector(quitKeepingService), keyEquivalent: "q").target = self
        let stopItem = appMenu.addItem(withTitle: "断开所有设备并退出", action: #selector(stopAndQuit), keyEquivalent: "q")
        stopItem.target = self
        stopItem.keyEquivalentModifierMask = [.command, .option]
        let edit = NSMenu(title: "编辑")
        menu.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        for (name, action, key) in [("撤销", "undo:", "z"), ("重做", "redo:", "Z"), ("剪切", "cut:", "x"),
                                    ("拷贝", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        NSApp.mainMenu = menu
    }
}
