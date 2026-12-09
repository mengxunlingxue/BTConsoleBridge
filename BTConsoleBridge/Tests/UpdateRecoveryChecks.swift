import BridgeShared
import Foundation
import ServiceManagement

private enum Failure: Error { case registration, snapshot }

@MainActor
private final class Fixture: AgentRegistration {
    typealias Status = SMAppService.Status
    var installation: AgentInstallation = .ready
    var status: Status
    var registrations: [Status]
    var failedSnapshots: [Status]
    var events: [String] = []

    init(_ status: Status = .notRegistered, registrations: [Status] = [.enabled], failedSnapshots: [Status] = []) {
        self.status = status
        self.registrations = registrations
        self.failedSnapshots = failedSnapshots
    }

    func register() throws {
        events.append("register")
        status = registrations.removeFirst()
        if status != .enabled { throw Failure.registration }
    }

    func unregister() async throws {
        events.append("unregister")
        status = .notRegistered
    }

    func showApprovalSettings() { events.append("settings") }

    func check(_ expected: [String], status expectedStatus: Status, failure: Failure? = nil) async throws {
        var caught: Failure?
        do {
            try await restoreAfterUpdate(invalidateConnection: {
                events.append("invalidate")
            }, snapshot: {
                events.append("snapshot")
                if !failedSnapshots.isEmpty {
                    status = failedSnapshots.removeFirst()
                    throw Failure.snapshot
                }
            })
        } catch let error as Failure { caught = error }
        precondition(events == expected && status == expectedStatus && caught == failure,
                     "Unexpected recovery steps \(events), status \(status.rawValue), failure \(String(describing: caught))")
    }
}

@MainActor
private final class DelayedClient: AgentClient {
    var disconnected: (() -> Void)?
    var hasConnection = false
    var requests: [Action] = []
    var pendingSnapshot: CheckedContinuation<Void, Never>?

    func perform(_ command: Command) async throws -> Reply {
        hasConnection = true
        requests.append(command.action)
        if command.action == .snapshot {
            if requests.count <= 2 { throw Failure.snapshot }
            if requests.count == 3 {
                await withCheckedContinuation { pendingSnapshot = $0 }
            }
        }
        return Reply(state: ServiceSnapshot())
    }

    func invalidate() { hasConnection = false }
}

@MainActor
private final class PollClock {
    var delays: [Duration] = []
    private var wake: AsyncStream<Void>.Continuation?

    func sleep(_ delay: Duration) async throws {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        wake = continuation
        delays.append(delay)
        for await _ in stream { break }
        try Task.checkCancellation()
    }

    func tick() { wake?.finish() }
}

@MainActor
private final class PollClient: AgentClient {
    var disconnected: (() -> Void)?
    var hasConnection = true
    var state = ServiceSnapshot()
    var snapshots = 0
    var commands: [Action] = []
    var holdSnapshot = false
    var pending: CheckedContinuation<Void, Never>?

    func perform(_ command: Command) async throws -> Reply {
        commands.append(command.action)
        if command.action == .shutdownIfIdle, !state.idleForUpdate {
            return Reply(state: state, error: "桥接服务正在使用")
        }
        let result = Reply(state: state)
        if command.action == .snapshot {
            snapshots += 1
            if holdSnapshot {
                holdSnapshot = false
                await withCheckedContinuation { pending = $0 }
            }
        }
        return result
    }

    func invalidate() {}
}

@main
private struct UpdateRecoveryChecks {
    static func checkBundleInspection() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let app = root.appendingPathComponent("BTConsoleBridge.app")
        let helper = app.appendingPathComponent("Contents/Helpers/BTConsoleAgent")
        let label = ServiceRegistration.machName
        let plist = app.appendingPathComponent("Contents/Library/LaunchAgents/\(label).plist")
        try files.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        func inspect() -> AgentInstallation { .inspect(app, applicationDirectories: [root]) }
        precondition(inspect() == .incomplete)
        try Data().write(to: helper)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        var job: [String: Any] = ["Label": label, "MachServices": [label: true], "BundleProgram": "wrong"]
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist)
        precondition(inspect() == .incomplete)
        job["BundleProgram"] = "Contents/Helpers/BTConsoleAgent"
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist)
        precondition(inspect() == .ready)
        precondition(AgentInstallation.inspect(app, applicationDirectories: []) == .moveToApplications)
    }

    @MainActor static func checkFirstInstall() async throws {
        func model(_ service: Fixture, firstInstall: Bool) -> (BridgeModel, PollClient) {
            let prefs = UserDefaults(suiteName: UUID().uuidString)!
            prefs.set(false, forKey: "restoreRegisteredAgentAfterUpdate")
            let client = PollClient()
            return (BridgeModel(preferences: prefs, service: service, client: client, firstInstall: firstInstall), client)
        }
        for status: SMAppService.Status in [.notRegistered, .notFound] {
            let service = Fixture(status)
            let (manual, client) = model(service, firstInstall: false)
            await manual.refresh()
            precondition(manual.serviceTitle == "启用 BTConsole Bridge Service")
            precondition(manual.setupInstructions == "启用后，即可扫描并连接附近的蓝牙 Console 线。")
            precondition(manual.startServiceTitle == "启用桥接服务")
            precondition(service.events.isEmpty && client.commands.isEmpty)
            manual.startService()
            try await wait { manual.isOnline && !manual.busy }
            precondition(manual.serviceTitle == "桥接服务运行正常")
            precondition(service.events == ["register"])
        }
        let service = Fixture(.notFound, registrations: [.requiresApproval])
        let (first, client) = model(service, firstInstall: true)
        try await wait { !first.busy && first.registration == .requiresApproval }
        precondition(first.startServiceTitle == "打开系统设置" && first.serviceDetail == nil && first.notice == nil)
        precondition(service.events == ["register"] && client.commands.isEmpty)
        first.startService()
        try await wait { !first.busy }
        precondition(service.events == ["register", "settings"])
        service.status = .enabled
        await first.refresh()
        precondition(first.isOnline && service.events == ["register", "settings"])

        let failure = Fixture(.notFound, registrations: [.notRegistered, .enabled])
        let (retry, _) = model(failure, firstInstall: true)
        try await wait { !retry.busy && retry.serviceDetail != nil }
        await retry.refresh()
        precondition(retry.needsServiceAction && failure.events == ["register"])
        precondition(retry.serviceTitle == "桥接服务尚未启用" && retry.serviceDetail != nil)
        precondition(retry.startServiceTitle == "启用桥接服务" && retry.setupInstructions == "可点「启用桥接服务」重试。")
        retry.startService()
        try await wait { !retry.busy && retry.isOnline }
        precondition(failure.events == ["register", "register"])

        for issue: AgentInstallation in [.moveToApplications, .incomplete] {
            let blocked = Fixture(.notFound)
            blocked.installation = issue
            let (ui, client) = model(blocked, firstInstall: true)
            ui.startService()
            await ui.refresh()
            precondition(blocked.events.isEmpty && client.commands.isEmpty && ui.setupInstructions != nil)
        }
    }

    @MainActor static func wait(for condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !condition() {
            precondition(ProcessInfo.processInfo.systemUptime < deadline, "Timed out waiting for model state")
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    @MainActor static func checkPolling() async throws {
        let clock = PollClock()
        let client = PollClient()
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let service = Fixture(.enabled)
        let model = BridgeModel(preferences: prefs, service: service, client: client, pollSleep: clock.sleep)
        let idle = Duration.seconds(30), active = Duration.seconds(1)
        try await wait { clock.delays == [idle] }
        precondition(client.snapshots == 1)
        model.setPanelVisible(true)
        try await wait { clock.delays.last == active }
        precondition(client.snapshots == 2)
        clock.tick()
        try await wait { client.snapshots == 3 && clock.delays.count == 3 }
        model.setPanelVisible(false)
        try await wait { clock.delays.last == idle }
        precondition(client.snapshots == 3)

        // Reopening while a snapshot is in flight must not send a second poll.
        client.holdSnapshot = true
        clock.tick()
        try await wait { client.pending != nil }
        model.setPanelVisible(true)
        model.setPanelVisible(false)
        model.setPanelVisible(true)
        client.state.version = "from-newer-command"
        model.run(Command(.setLoginRestore, value: "true"))
        try await wait { !model.busy }
        client.pending?.resume()
        client.pending = nil
        try await wait { clock.delays.last == active }
        precondition(client.snapshots == 4 && model.state?.version == "from-newer-command")

        model.setPanelVisible(false)
        try await wait { clock.delays.last == idle }
        var pairing = ServiceSnapshot()
        pairing.pairingAddress = "00:11:22:33:44:55"
        var probe = ServiceSnapshot()
        probe.probe = ProbeReport(address: pairing.pairingAddress!, mode: "link", target: 1)
        var scanning = ServiceSnapshot()
        scanning.scanning = true
        var inspection = ServiceSnapshot()
        let address = "00:11:22:33:44:55"
        inspection.nearby = [FoundDevice(address: address, name: "SPP", paired: true, sppStatus: .checking)]
        var reconnecting = ServiceSnapshot()
        var device = DeviceStatus(config: DeviceConfig(address: address, name: "SPP", alias: "spp", port: 7001))
        device.phase = "retrying"
        reconnecting.devices = [device]
        for state in [pairing, probe, scanning, inspection, reconnecting] {
            client.state = state
            await model.refresh()
            try await wait { clock.delays.last == active }
            client.state = ServiceSnapshot()
            await model.refresh()
            try await wait { clock.delays.last == idle }
        }
        client.disconnected?()
        try await wait { clock.delays.last == active }
        precondition(!model.isOnline)
        clock.tick()
        try await wait { model.isOnline && clock.delays.last == idle }
        let beforeApproval = client.snapshots
        service.status = .requiresApproval
        await model.refresh()
        try await wait { clock.delays.last == active }
        precondition(!model.isOnline && client.snapshots == beforeApproval)
        service.status = .notRegistered
        clock.tick()
        try await wait { clock.delays.last == idle }
        precondition(client.snapshots == beforeApproval)
        precondition(service.events.isEmpty)
    }

    @MainActor static func checkQuitDuringPairing() async throws {
        let client = PollClient()
        let model = BridgeModel(preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                service: Fixture(.enabled), client: client)
        try await wait { model.isOnline }

        let address = "00:11:22:33:44:55"
        client.state.pairingAddress = address
        client.state.challenge = PairChallenge(address: address, kind: "pin")
        // Pairing started since the last snapshot. After an XPC interruption even that snapshot is lost.
        for interrupted in [false, true] {
            if interrupted { client.disconnected?() }
            let previous = client.snapshots
            model.quitKeepingService()
            try await wait { !model.busy }
            precondition(client.snapshots == previous + 1 && model.state?.challenge?.kind == "pin")
            precondition(!model.skipAgentShutdownOnExit && model.notice?.contains("蓝牙配对") == true)
        }
    }

    @MainActor static func checkTerminalPreflight() async throws {
        let client = PollClient()
        let config = DeviceConfig(address: "00:11:22:33:44:55", name: "SPP", alias: "spp", port: 7001)
        var ready = DeviceStatus(config: config)
        ready.phase = "connected"
        ready.localReady = true
        client.state.devices = [ready]
        let model = BridgeModel(preferences: UserDefaults(suiteName: UUID().uuidString)!,
                                service: Fixture(.enabled), client: client)
        try await wait { model.isOnline }

        func denied(_ device: DeviceStatus?, because reason: String) async throws {
            client.state.devices = device.map { [$0] } ?? []
            let previous = client.snapshots
            do {
                _ = try await model.configurationForTerminal(matching: config)
                preconditionFailure("Opened a stale terminal endpoint")
            } catch {
                precondition(error.localizedDescription.contains(reason), error.localizedDescription)
            }
            precondition(client.snapshots == previous + 1)
        }
        var changed = ready
        changed.config.mode = .pty
        try await denied(changed, because: "配置已更新")
        changed = ready
        changed.config.port = 7002
        try await denied(changed, because: "配置已更新")
        changed = ready
        changed.phase = "idle"
        try await denied(changed, because: "蓝牙尚未连接")
        changed = ready
        changed.localReady = false
        try await denied(changed, because: "入口尚未就绪")
        changed = ready
        changed.tcpClientAttached = true
        try await denied(changed, because: "已有终端")
        try await denied(nil, because: "设备已移除")

        // Older agents omit both readiness fields; retain their existing connected/issue behavior.
        var legacy = ready
        legacy.localReady = nil
        legacy.tcpClientAttached = nil
        client.state.devices = [legacy]
        let verified = try await model.configurationForTerminal(matching: config)
        precondition(verified == config)
        legacy.localIssue = "TCP listener unavailable"
        try await denied(legacy, because: "TCP listener unavailable")

        // A newer disconnect completes while the requested preflight reply is still on its way.
        client.state.devices = [ready]
        client.holdSnapshot = true
        let launch = Task { try await model.configurationForTerminal(matching: config) }
        try await wait { client.pending != nil }
        var offline = ready
        offline.phase = "idle"
        client.state.devices = [offline]
        model.run(Command(.disconnect, address: config.address))
        try await wait { !model.busy }
        client.pending?.resume()
        client.pending = nil
        switch await launch.result {
        case .failure(let error): precondition(error.localizedDescription.contains("蓝牙尚未连接"))
        case .success: preconditionFailure("Older snapshot overrode a completed disconnect")
        }
    }

    @MainActor static func checkDelayedLaunch() async throws {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.register(defaults: ["restoreRegisteredAgentAfterUpdate": true])
        let service = Fixture(registrations: [.enabled, .enabled])
        let client = DelayedClient()
        let model = BridgeModel(preferences: prefs, service: service, client: client)
        try await wait { client.pendingSnapshot != nil }
        precondition(!model.isOnline && model.serviceDetail != nil && model.notice == nil)
        precondition(model.startServiceTitle == "重新注册并重启桥接服务")
        client.pendingSnapshot?.resume()
        client.pendingSnapshot = nil
        try await wait { model.isOnline }
        precondition(model.serviceDetail == nil && model.notice == nil)
        precondition(client.requests == [.snapshot, .snapshot, .snapshot])
        precondition(service.events == ["register", "unregister", "register"])

        model.stopService()
        try await wait { !model.busy }
        await model.refresh()
        precondition(!model.isOnline && client.requests == [.snapshot, .snapshot, .snapshot, .shutdown])
        precondition(service.events == ["register", "unregister", "register"])
    }

    @MainActor static func checkManagedInstall() async throws {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.set(false, forKey: "restoreRegisteredAgentAfterUpdate")
        let service = Fixture(.enabled)
        let client = PollClient()
        let model = BridgeModel(preferences: prefs, service: service, client: client)
        try await wait { model.isOnline }
        precondition(model.idleForAutomaticUpdate)
        model.setPanelVisible(true)
        precondition(!model.idleForAutomaticUpdate)
        model.setPanelVisible(false)

        // A pairing started after the most recent management snapshot. The Agent refuses
        // the conditional stop and the installation must never unregister the service.
        client.state.pairingAddress = "00:11:22:33:44:55"
        do {
            try await model.applyManagedUpdate(onlyWhenIdle: true) { _ in preconditionFailure("Interrupted pairing") }
            preconditionFailure("Unexpected successful installation")
        } catch { precondition(!client.state.idleForUpdate && service.events.isEmpty) }
        precondition(client.commands.last == .shutdownIfIdle)

        // A confirmed interactive installation may stop a busy session, but failed
        // replacement restores the old service registration and a live status snapshot.
        do {
            try await model.applyManagedUpdate(onlyWhenIdle: false) { restore in
                precondition(restore && model.preparingUpdate)
                throw Failure.snapshot
            }
            preconditionFailure("Lost replacement failure")
        } catch Failure.snapshot {}
        precondition(client.commands.contains(.shutdown) && service.events == ["unregister", "register"])
        precondition(model.isOnline && !model.busy && !model.preparingUpdate && !model.skipAgentShutdownOnExit)

        let disabled = Fixture(.notRegistered)
        let disabledPrefs = UserDefaults(suiteName: UUID().uuidString)!
        disabledPrefs.set(false, forKey: "restoreRegisteredAgentAfterUpdate")
        let stopped = BridgeModel(preferences: disabledPrefs, service: disabled, client: PollClient())
        try await stopped.applyManagedUpdate(onlyWhenIdle: true) { restore in precondition(!restore) }
        precondition(disabled.events.isEmpty && stopped.skipAgentShutdownOnExit)
    }

    @MainActor static func main() async throws {
        try checkBundleInspection()
        try await checkFirstInstall()
        print("PASS: fresh installed bundle, Finder/manual enable, first-install approval, registration retry, misplaced or incomplete bundle")
        let first = ["register", "snapshot"]
        let retry = first + ["invalidate", "unregister", "register"]
        try await Fixture().check(first, status: .enabled)
        try await Fixture(.enabled).check(["invalidate", "unregister"] + first, status: .enabled)
        try await Fixture(registrations: [.enabled, .enabled], failedSnapshots: [.enabled])
            .check(retry + ["snapshot"], status: .enabled)
        try await Fixture(registrations: [.enabled, .enabled], failedSnapshots: [.enabled, .enabled])
            .check(retry + ["snapshot"], status: .enabled, failure: .snapshot)
        try await Fixture(registrations: [.notRegistered]).check(["register"], status: .notRegistered, failure: .registration)
        try await Fixture(registrations: [.enabled, .notRegistered], failedSnapshots: [.enabled])
            .check(retry, status: .notRegistered, failure: .registration)
        try await Fixture(.requiresApproval).check([], status: .requiresApproval)
        try await Fixture(registrations: [.requiresApproval]).check(["register"], status: .requiresApproval)
        try await Fixture(registrations: [.enabled, .requiresApproval], failedSnapshots: [.enabled])
            .check(retry, status: .requiresApproval)
        for status: SMAppService.Status in [.requiresApproval, .notRegistered, .notFound] {
            try await Fixture(failedSnapshots: [status]).check(first, status: status)
        }
        try await checkPolling()
        try await checkQuitDuringPairing()
        print("PASS: quitting rechecks pairing after stale snapshots and XPC interruptions")
        try await checkTerminalPreflight()
        try await checkDelayedLaunch()
        try await checkManagedInstall()
        print("PASS: automatic installation idle gate, last-moment pairing, manual update rollback, disabled service")
        print("PASS: terminal launch revalidates the current endpoint, configuration, connection and client occupancy")
        print("PASS: hidden and visible refresh intervals, immediate reopening, coalesced polls, active operations and late XPC replies")
        print("PASS: upgrade verifies live XPC, repairs once, observes approval, recovers late snapshot and respects manual stop")
    }
}
