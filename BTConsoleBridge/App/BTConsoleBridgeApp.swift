import AppKit
import SwiftUI

typealias ViewState<Value> = SwiftUI.State<Value>

@main @MainActor
enum BTConsoleBridgeApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = BridgeModel()
    private lazy var menu = MenuBarController(model: model)
    private var quitAfterFailure = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.install { [weak self] in
            self?.quitAfterFailure = true
            NSApp.terminate(nil)
        }
        BridgeUpdater.shared.start(bridge: model)
        if CommandLine.arguments.contains(BridgeModel.firstInstallArgument) {
            DispatchQueue.main.async { self.menu.showFirstInstall() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.skipAgentShutdownOnExit || quitAfterFailure { return .terminateNow }
        if model.preparingUpdate { return .terminateCancel }
        guard model.needsShutdown || model.busy else { return .terminateNow }
        Task {
            do {
                try await model.stopForTermination()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                sender.reply(toApplicationShouldTerminate: false)
                menu.showTerminationError(error.localizedDescription)
            }
        }
        return .terminateLater
    }
}
