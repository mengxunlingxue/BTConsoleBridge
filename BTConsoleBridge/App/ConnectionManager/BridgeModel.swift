import AppKit
import BridgeShared
import ServiceManagement
import SwiftUI

@MainActor
final class BridgeModel: ObservableObject {
    @Published private(set) var state: ServiceSnapshot?
    @Published private(set) var registration: SMAppService.Status = .notRegistered
    @Published private(set) var serviceDetail: String?
    @Published private(set) var busy = false
    @Published private(set) var preparingUpdate = false
    @Published var notice: String?

    let service: AgentRegistration
    let managementVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    private let client: AgentClient
    private(set) var skipAgentShutdownOnExit = false
    static let firstInstallArgument = "--first-install"
    private static let restoreKey = "restoreRegisteredAgentAfterUpdate"
    private let preferences: UserDefaults
    private var suspended = false
    private(set) var completedReports: [String: ProbeReport] = [:]
    private var sequence: UInt64 = 0
    private var appliedSequence: UInt64 = 0
    private var operation: Task<Void, Never>?
    private let pollSleep: @MainActor (Duration) async throws -> Void
    private var scheduledPoll: (delay: Duration, task: Task<Void, Never>)?
    private var pollingStarted = false
    private var refreshing = false
    private var panelVisible = false

    var isOnline: Bool { state != nil }
    var serviceTitle: String {
        switch service.installation {
        case .moveToApplications: return "请先安装 BTConsole Bridge"
        case .incomplete: return "桥接服务组件不完整"
        case .ready: break
        }
        if preparingUpdate { return "正在停止桥接服务以准备更新" }
        if isOnline { return "桥接服务运行正常" }
        switch registration {
        case .requiresApproval: return "桥接服务等待系统批准"
        case .notRegistered, .notFound: return serviceDetail == nil ? "启用 BTConsole Bridge Service" : "桥接服务尚未启用"
        case .enabled:
            if suspended { return serviceDetail == nil ? "桥接服务已停止" : "桥接服务需要处理" }
            return serviceDetail == nil ? "正在联系桥接服务" : "暂时无法联系桥接服务"
        @unknown default: return "桥接服务状态未知"
        }
    }
    var setupInstructions: String? {
        switch service.installation {
        case .moveToApplications:
            return "在 Finder 中将 BTConsoleBridge.app 拷贝到「应用程序」或 ~/Applications。退出当前副本，再从安装位置打开。"
        case .incomplete:
            return "桥接服务程序或其启动配置缺失或损坏。请从 GitHub Releases 下载完整镜像，重新安装后打开。"
        case .ready: break
        }
        switch registration {
        case .notRegistered, .notFound:
            if serviceDetail != nil { return "可点「启用桥接服务」重试。" }
            return "启用后，即可扫描并连接附近的蓝牙 Console 线。"
        case .requiresApproval:
            return "请在「系统设置 → 通用 → 登录项」的后台项目中允许 BTConsole Bridge。批准后回到这里，应用会自动连接。"
        default: return nil
        }
    }
    /// The configured name for an address, else the name seen in a scan. Nil when neither is known.
    func deviceName(for address: String) -> String? {
        let configured = state?.devices.first { $0.config.address.caseInsensitiveCompare(address) == .orderedSame }?.config.name
        if let configured, !configured.isEmpty { return configured }
        let found = state?.nearby.first { $0.address.caseInsensitiveCompare(address) == .orderedSame }?.name
        return found?.isEmpty == false ? found : nil
    }
    var activeCount: Int { state?.devices.filter { $0.phase == "connected" }.count ?? 0 }
    var needsServiceAction: Bool {
        !isOnline && !preparingUpdate && (registration != .enabled || suspended || serviceDetail != nil)
    }
    private var needsServiceRepair: Bool { !isOnline && registration == .enabled && serviceDetail != nil }
    var startServiceTitle: String {
        if registration == .requiresApproval { return "打开系统设置" }
        if registration == .notRegistered || registration == .notFound { return "启用桥接服务" }
        return needsServiceRepair ? "重新注册并重启桥接服务" : "启动桥接服务"
    }

    convenience init(preferences: UserDefaults = .standard) {
        self.init(preferences: preferences, service: ServiceRegistration(), client: BridgeXPCClient(),
                  firstInstall: CommandLine.arguments.contains(Self.firstInstallArgument))
    }

    init(preferences: UserDefaults, service: AgentRegistration, client: AgentClient, firstInstall: Bool = false,
         pollSleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.preferences = preferences
        self.service = service
        self.client = client
        self.pollSleep = pollSleep
        registration = service.status
        client.disconnected = { [weak self] in
            guard let self, !self.suspended else { return }
            self.invalidateSnapshot()
            self.serviceDetail = "与桥接服务的连接已中断，正在重新连接。"
            self.schedulePoll(after: self.pollInterval)
        }
        let shouldRestore = CommandLine.arguments.dropFirst().contains("--restore-agent-after-update")
            || preferences.bool(forKey: Self.restoreKey)
        if service.installation == .ready && shouldRestore {
            execute { try await self.restoreAfterUpdate() }
        } else if service.installation == .ready && firstInstall && (registration == .notRegistered || registration == .notFound) {
            execute { try await self.enableService(repair: false, openApproval: false) }
        }
        let startup = operation
        Task { [weak self] in
            await startup?.value
            guard let self else { return }
            self.pollingStarted = true
            await self.refresh()
        }
    }

    deinit { scheduledPoll?.task.cancel() }

    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        schedulePoll(after: visible ? .zero : pollInterval)
    }

    private var pollInterval: Duration {
        if panelVisible { return .seconds(1) }
        if !suspended {
            if registration == .requiresApproval || (registration == .enabled && state == nil) { return .seconds(1) }
            if let state, state.scanning || state.pairingAddress != nil || state.challenge != nil
                || state.probe.map({ $0.finished == nil }) == true
                || state.nearby.contains(where: { $0.sppStatus == .checking })
                || state.devices.contains(where: { ["connecting", "retrying", "waitingPower", "testing"].contains($0.phase) }) {
                return .seconds(1)
            }
        }
        return .seconds(30)
    }

    private func schedulePoll(after delay: Duration) {
        guard pollingStarted, !refreshing, scheduledPoll?.delay != delay else { return }
        scheduledPoll?.task.cancel()
        let sleep = pollSleep
        let task = Task { [weak self] in
            if delay > .zero {
                do { try await sleep(delay) }
                catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.scheduledPoll = nil
            await self.refresh()
        }
        scheduledPoll = (delay, task)
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer {
            refreshing = false
            schedulePoll(after: pollInterval)
        }
        guard !preparingUpdate else { return }
        let observed = service.status
        if registration != observed {
            registration = observed
            if observed != .enabled {
                client.invalidate()
                invalidateSnapshot()
                serviceDetail = nil
            }
        }
        guard !suspended, !busy, registration == .enabled else { return }
        do { _ = try await exchange(Command(.snapshot)) }
        catch { /* exchange publishes the connection status */ }
    }

    private func invalidateSnapshot() {
        sequence &+= 1
        appliedSequence = sequence
        state = nil
    }

    private func exchange(_ command: Command) async throws -> Reply {
        defer { schedulePoll(after: pollInterval) }
        sequence &+= 1
        let current = sequence
        let reply: Reply
        do {
            reply = try await client.perform(command)
        } catch {
            if current >= appliedSequence {
                appliedSequence = current
                state = nil
                serviceDetail = error.localizedDescription
            }
            throw error
        }
        if current >= appliedSequence {
            appliedSequence = current
            if let report = reply.state.probe, report.finished != nil {
                completedReports[report.address] = report
            }
            state = reply.state
            serviceDetail = nil
        }
        if let message = reply.error { throw ServiceError(message) }
        return reply
    }

    func run(_ command: Command, success: (() -> Void)? = nil) {
        execute {
            _ = try await self.exchange(command)
            success?()
        }
    }

    func configurationForTerminal(matching expected: DeviceConfig) async throws -> DeviceConfig {
        try checkTerminalService()
        _ = try await exchange(Command(.snapshot))
        try checkTerminalService()
        // A newer command may already have replaced this reply or invalidated the snapshot.
        guard let state else { throw ServiceError("与桥接服务的连接已中断，请稍后重新打开终端。") }
        guard let device = state.devices.first(where: { $0.config.address == expected.address }) else {
            throw ServiceError("设备已移除，请重新选择设备。")
        }
        guard device.config == expected else {
            throw ServiceError("设备配置已更新，请确认当前入口后重新打开终端。")
        }
        if let reason = device.terminalUnavailableReason { throw ServiceError(reason) }
        return device.config
    }

    private func checkTerminalService() throws {
        guard !busy, !preparingUpdate else { throw ServiceError("桥接服务正在处理其他操作，请稍后重试。") }
        guard !suspended, service.status == .enabled else { throw ServiceError("请先启用桥接服务。") }
    }

    private func execute(_ body: @escaping () async throws -> Void) {
        guard !busy else { return }
        notice = nil
        busy = true
        operation = Task {
            defer {
                busy = false
                operation = nil
            }
            do { try await body() }
            catch { notice = error.localizedDescription }
        }
    }

    func startService(repair: Bool = false) {
        guard service.installation == .ready else { return }
        execute { try await self.enableService(repair: repair, openApproval: true) }
    }

    private func enableService(repair: Bool, openApproval: Bool) async throws {
        suspended = false
        if (repair || needsServiceRepair), service.status == .enabled {
            client.invalidate()
            invalidateSnapshot()
            try await service.unregister()
        }
        serviceDetail = nil
        registration = service.status
        if registration == .notRegistered || registration == .notFound {
            do { try service.register() }
            catch {
                registration = service.status
                // Registration can request user approval even when register() returns an error.
                if registration != .requiresApproval && registration != .enabled {
                    serviceDetail = error.localizedDescription
                    return
                }
            }
        }
        registration = service.status
        switch registration {
        case .enabled: _ = try await exchange(Command(.snapshot))
        case .requiresApproval:
            if openApproval { service.showApprovalSettings() }
        default:
            serviceDetail = "macOS 尚未登记桥接服务。请从安装位置重新打开应用，再试一次。"
        }
    }

    func prepareForUpdate() {
        guard !busy, !preparingUpdate else { return }
        preparingUpdate = true
        execute {
            defer { self.preparingUpdate = false }
            do {
                try await self.retireForUpdate()
            } catch {
                self.serviceDetail = error.localizedDescription
                throw error
            }
            self.skipAgentShutdownOnExit = true
            NSApp.terminate(nil)
        }
    }

    var idleForAutomaticUpdate: Bool {
        guard !panelVisible, !busy, !preparingUpdate else { return false }
        switch service.status {
        case .notRegistered, .notFound: return true
        case .enabled: return !suspended && state?.idleForUpdate == true
        default: return false
        }
    }

    /// Holds the UI operation lock until replacement has succeeded or the original service is restored.
    func applyManagedUpdate(onlyWhenIdle: Bool, replace: (_ restoreAgent: Bool) async throws -> Void) async throws {
        guard !busy, !preparingUpdate, !onlyWhenIdle || idleForAutomaticUpdate else {
            throw ServiceError("桥接服务或管理面板正在使用，已推迟安装。")
        }
        let wasEnabled = service.status == .enabled
        busy = true
        preparingUpdate = true
        defer { busy = false; preparingUpdate = false }
        // A new terminal, scan or connection may have started after the UI snapshot.
        // The Agent tests its own state and stops in one serialized command.
        if wasEnabled && onlyWhenIdle {
            _ = try await exchange(Command(.shutdownIfIdle))
        }
        do {
            if wasEnabled { try await retireForUpdate(alreadyStopped: onlyWhenIdle) }
            try await replace(wasEnabled)
        } catch {
            if wasEnabled { try await restoreAfterUpdate() }
            throw error
        }
        skipAgentShutdownOnExit = true
    }

    private func retireForUpdate(alreadyStopped: Bool = false) async throws {
        let priorStatus = service.status
        let shouldRequestShutdown = !alreadyStopped && !suspended && client.hasConnection
        suspended = true
        invalidateSnapshot()
        if priorStatus == .enabled {
            preferences.set(true, forKey: Self.restoreKey)
        } else {
            preferences.removeObject(forKey: Self.restoreKey)
        }

        // Reuse only an existing XPC connection. A new Mach lookup could start an idle agent.
        var stopError: Error?
        if shouldRequestShutdown {
            do {
                let reply = try await client.perform(Command(.shutdown))
                if let message = reply.error { throw ServiceError(message) }
            } catch { stopError = error }
        }
        client.invalidate()
        invalidateSnapshot()

        // Async unregister waits for launchd to stop a registered helper even if XPC was interrupted.
        var unregisterError: Error?
        do { try await service.unregister() }
        catch { unregisterError = error }
        registration = service.status
        guard registration == .notRegistered || registration == .notFound else {
            preferences.removeObject(forKey: Self.restoreKey)
            throw unregisterError ?? ServiceError("桥接服务仍已注册，请重试更新准备。")
        }
        if let stopError, priorStatus != .enabled && priorStatus != .requiresApproval {
            throw stopError
        }
        serviceDetail = nil
    }

    private func restoreAfterUpdate() async throws {
        // Consume the one-shot intent even on failure. A later user decision to disable the job must win.
        preferences.removeObject(forKey: Self.restoreKey)
        suspended = true
        var recoveryError: Error?
        do {
            try await service.restoreAfterUpdate(invalidateConnection: {
                client.invalidate()
                invalidateSnapshot()
            }, snapshot: {
                _ = try await exchange(Command(.snapshot))
            })
        } catch { recoveryError = error }

        registration = service.status
        if registration == .enabled, recoveryError == nil, isOnline {
            suspended = false
            return
        }
        client.invalidate()
        invalidateSnapshot()
        if registration == .requiresApproval {
            serviceDetail = "可在“系统设置 → 登录项”中允许 BTConsole Bridge 后台项目。"
            suspended = false
            return
        }
        if registration == .enabled {
            // Registration repair is exhausted. Ordinary snapshot polling can still observe a late launch.
            serviceDetail = recoveryError?.localizedDescription ?? "正在等待桥接服务响应。"
            suspended = false
            return
        }
        let message = "恢复桥接服务失败：" + (recoveryError?.localizedDescription ?? "更新后的桥接服务未启用。")
        serviceDetail = message
        throw ServiceError(message)
    }

    var needsShutdown: Bool { !suspended && (isOnline || service.status == .enabled) }
    var needsStopConfirmation: Bool { needsShutdown && (!isOnline || activeCount > 0) }

    func stopService(confirmedCount: Int? = nil, andQuit: Bool = false,
                     completion: ((Result<Void, Error>) -> Void)? = nil) {
        execute {
            do { try await self.stopAgent(confirmedCount: confirmedCount) }
            catch {
                completion?(.failure(error))
                throw error
            }
            completion?(.success(()))
            if andQuit {
                self.skipAgentShutdownOnExit = true
                self.quit()
            }
        }
    }

    /// "Quit (keep connections)" and Command-Q: close the menu bar app and leave the bridge service running.
    var canQuitKeepingService: Bool {
        !busy && !preparingUpdate && state?.pairingAddress == nil && state?.challenge == nil
    }

    func quitKeepingService() {
        guard canQuitKeepingService else {
            if state?.pairingAddress != nil || state?.challenge != nil { notice = "请先完成或取消蓝牙配对，再退出。" }
            return
        }
        execute {
            // An interrupted XPC connection clears the cached snapshot while the agent may still be pairing.
            if self.needsShutdown {
                _ = try await self.exchange(Command(.snapshot))
                guard let current = self.state else { throw ServiceError("与桥接服务的连接已中断，请稍后重试。") }
                guard current.pairingAddress == nil, current.challenge == nil else {
                    throw ServiceError("请先完成或取消蓝牙配对，再退出。")
                }
            }
            self.skipAgentShutdownOnExit = true
            NSApp.terminate(nil)
        }
    }

    func quit() { NSApp.terminate(nil) }

    func stopForTermination() async throws {
        await operation?.value
        guard needsShutdown else { return }
        busy = true
        defer { busy = false }
        try await stopAgent()
    }

    private func stopAgent(confirmedCount: Int? = nil) async throws {
        suspended = true
        do {
            _ = try await exchange(Command(.shutdown, value: confirmedCount.map(String.init)))
            client.invalidate()
            state = nil
        } catch {
            suspended = false
            throw error
        }
    }

}

extension DeviceStatus {
    var terminalUnavailableReason: String? {
        guard phase == "connected" else { return "蓝牙尚未连接，请在设备连接后重新打开终端。" }
        // Older agents have no endpoint readiness flag. Their local issue is the available signal.
        guard localReady ?? (localIssue == nil) else { return localIssue ?? "本地入口尚未就绪，请稍后重试。" }
        if config.mode == .tcp, tcpClientAttached == true { return "已有终端接入此 TCP 端口，请先关闭该终端。" }
        return nil
    }
}
