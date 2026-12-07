import Foundation
import OSLog
import SessionCore
import BridgeShared

@main struct AgentMain {
    @MainActor static func main() {
        guard let binary = Bundle.main.executableURL else { exit(EXIT_FAILURE) }
        // The executable lives in App.app/Contents/Helpers/.
        let app = binary.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        do {
            let requirement = try LocalCodeIdentity.requirement(for: app)
            let controller = BridgeController()
            let handler = AgentListener(controller: controller, clientRequirement: requirement)
            let listener = NSXPCListener(machServiceName: "com.btconsole.BTConsoleBridge.Agent")
            listener.delegate = handler
            controller.didRequestShutdown = {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(EXIT_SUCCESS) }
            }
            let signals = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                source.setEventHandler {
                    controller.stop()
                    exit(EXIT_SUCCESS)
                }
                source.resume()
                return source
            }
            listener.resume()
            withExtendedLifetime((handler, listener, signals)) { RunLoop.main.run() }
        } catch {
            Logger(subsystem: "com.btconsole.BTConsoleBridge", category: "agent").error("无法验证管理应用签名：\(error.localizedDescription, privacy: .public)")
            exit(EXIT_FAILURE)
        }
    }
}
