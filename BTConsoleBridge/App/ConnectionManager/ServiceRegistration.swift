import Foundation
import ServiceManagement

enum AgentInstallation {
    case ready, moveToApplications, incomplete

    static func inspect(_ application: URL, applicationDirectories: [URL], developmentBuild: Bool = false) -> Self {
        let app = application.resolvingSymlinksInPath().standardizedFileURL
        let directory = app.deletingLastPathComponent().path
        let installed = applicationDirectories.contains { $0.resolvingSymlinksInPath().standardizedFileURL.path == directory }
        let readOnly = (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
        guard (installed || developmentBuild), !readOnly, !app.pathComponents.contains("AppTranslocation"),
              app.lastPathComponent == "BTConsoleBridge.app" else { return .moveToApplications }

        let program = "Contents/Helpers/BTConsoleAgent"
        let helper = app.appendingPathComponent(program)
        let label = ServiceRegistration.machName
        let plist = app.appendingPathComponent("Contents/Library/LaunchAgents/\(label).plist")
        guard (try? helper.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              FileManager.default.isExecutableFile(atPath: helper.path),
              let data = try? Data(contentsOf: plist),
              let job = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              job["Label"] as? String == label, job["BundleProgram"] as? String == program,
              (job["MachServices"] as? [String: Bool])?[label] == true else { return .incomplete }
        return .ready
    }
}

@MainActor
protocol AgentRegistration {
    var status: SMAppService.Status { get }
    var installation: AgentInstallation { get }
    func register() throws
    func unregister() async throws
    func showApprovalSettings()
}

extension AgentRegistration {
    /// Used only when an upgrade has recorded that the previous agent was enabled.
    func restoreAfterUpdate(invalidateConnection: () -> Void, snapshot: () async throws -> Void) async throws {
        if status == .enabled {
            invalidateConnection()
            try await unregister()
        }
        guard try registerForUpdate() else { return }
        do {
            try await snapshot()
        } catch {
            // Do not replace a job disabled by the user while the XPC request was pending.
            guard status == .enabled else { return }
            invalidateConnection()
            try await unregister()
            guard try registerForUpdate() else { return }
            try await snapshot()
        }
    }

    private func registerForUpdate() throws -> Bool {
        guard status != .requiresApproval else { return false }
        do { try register() }
        catch { if status != .requiresApproval { throw error } }
        return status == .enabled
    }
}

@MainActor
final class ServiceRegistration: AgentRegistration {
    nonisolated static let machName = "com.btconsole.BTConsoleBridge.Agent"
    private let agent = SMAppService.agent(plistName: "com.btconsole.BTConsoleBridge.Agent.plist")
    let installation: AgentInstallation

    init() {
        #if DEBUG
        let developmentBuild = true
        #else
        let developmentBuild = false
        #endif
        installation = AgentInstallation.inspect(Bundle.main.bundleURL, applicationDirectories: [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ], developmentBuild: developmentBuild)
    }

    var status: SMAppService.Status { installation == .ready ? agent.status : .notFound }

    func register() throws {
        guard installation == .ready else { throw ServiceError("请先从安装位置打开完整的 BTConsoleBridge.app。") }
        if status == .notRegistered || status == .notFound {
            try agent.register()
        }
    }

    func unregister() async throws {
        if status == .enabled || status == .requiresApproval {
            try await agent.unregister()
        }
    }

    func showApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
