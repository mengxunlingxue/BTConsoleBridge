import AppKit
import CoreBluetooth
import BluetoothCore
import BridgeCore
import BridgeShared
import ConfigurationCore
import DiagnosticsCore
import Security

protocol BluetoothDiscovery {
    func observeConnections(_ changed: @escaping () -> Void) -> Bool
    func stopObservingConnections()
    func scan(found: @escaping (ClassicDevice) -> Void, completion: @escaping (ClassicBluetoothError?) -> Void)
    func stopScan()
    func inspectSPP(address: String, onDiagnostics: ((String) -> Void)?,
                    completion: @escaping (Result<UInt8?, ClassicBluetoothError>) -> Void)
    func cancelSPPInspection()
}

extension ClassicBluetooth: BluetoothDiscovery {}

@MainActor public final class BridgeController {
    private let journal = EventJournal()
    private let store: ConfigurationStore
    private let bluetooth: ClassicBluetooth
    private let discoveryRadio: BluetoothDiscovery
    private let access: BluetoothAccess
    private let controllerPoweredOn: () -> Bool
    private let pairedDevices: () -> [ClassicDevice]
    private var settings = Settings()
    private var storageProblem: String?
    private var sessions: [String: DeviceSession] = [:]
    private var discovery = DiscoveryCatalog()
    private var powerOn = false
    private var asleep = false
    private var pairingAddress: String?
    private var challenge: PairChallenge?
    private var probe: ProbeRunner?
    private var lastProbe: ProbeReport?
    private var pollTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var shuttingDown = false
    private var lastPairRefresh = Date.distantPast
    private var watchingConnections = false
    private var powerChecks: [DispatchWorkItem] = []
    private var pairRefresh: DispatchWorkItem?
    private var pairRefreshPending = false
    /// Power and pairing changes arrive as system events. The timer only covers a missed event.
    static let fallbackPollInterval: TimeInterval = 60
    static let fallbackPairRefresh: TimeInterval = 300
    public var didRequestShutdown: (() -> Void)?

    public convenience init(store: ConfigurationStore = ConfigurationStore()) {
        let bluetooth = ClassicBluetooth()
        self.init(store: store, access: SystemBluetoothAccess(), controllerPoweredOn: { bluetooth.poweredOn },
                  pairedDevices: { bluetooth.pairedDevices() }, bluetooth: bluetooth)
    }

    init(store: ConfigurationStore, access: BluetoothAccess, controllerPoweredOn: @escaping () -> Bool,
         pairedDevices: @escaping () -> [ClassicDevice], bluetooth: ClassicBluetooth = ClassicBluetooth(),
         discoveryRadio: BluetoothDiscovery? = nil) {
        self.bluetooth = bluetooth
        self.discoveryRadio = discoveryRadio ?? bluetooth
        self.access = access
        self.controllerPoweredOn = controllerPoweredOn
        self.pairedDevices = pairedDevices
        self.store = store
        do {
            settings = try store.load()
            let login = Self.loginID()
            if login != settings.loginSession {
                var next = settings
                next.loginSession = login
                let allowed = settings.loginRestore ? settings.devices.filter(\.restore).map(\.address) : []
                next.desired.formIntersection(allowed)
                try store.save(next)
                settings = next
            }
        } catch {
            storageProblem = "无法读取或保存配置：\(error.localizedDescription)"
            journal.record(storageProblem!)
        }
        if let data = try? Data(contentsOf: reportURL) {
            lastProbe = try? JSONDecoder().decode(ProbeReport.self, from: data)
        }
        for config in settings.devices {
            let session = makeSession(config)
            if settings.desired.contains(config.address), storageProblem == nil {
                session.setDesired(true, waitForAccess: true)
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sleepChanged(true) }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sleepChanged(false) }
            }
        ]
        let timer = Timer(timeInterval: Self.fallbackPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fallbackPoll() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        // CoreBluetooth reports authorization and radio power changes. IOBluetooth may publish the
        // controller state a moment after CoreBluetooth, so look once more shortly afterwards.
        access.observe { [weak self] in
            self?.updatePower()
            self?.schedulePowerChecks(after: [1.5])
        }
        journal.record("桥接服务已启动")
    }

    private static func loginID() -> String {
        var session = SecuritySessionId()
        var attrs = SessionAttributeBits()
        _ = SessionGetInfo(callerSecuritySession, &session, &attrs)
        var size = 0
        var boot = "unknown"
        if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 { boot = String(cString: buffer) }
        }
        return "\(boot)/\(session)"
    }

    private var reportURL: URL { store.file.deletingLastPathComponent().appendingPathComponent("latest-probe.json") }

    private func reloadPaired() {
        guard !shuttingDown, powerOn, access.authorization == .allowedAlways else { return }
        pairRefreshPending = false
        discovery.refreshPaired(pairedDevices().map(Self.discoveryRow))
        lastPairRefresh = Date()
    }

    private static func discoveryRow(_ item: ClassicDevice) -> FoundDevice {
        FoundDevice(address: item.address, name: item.name, paired: item.paired,
                    sppStatus: item.cachedSPPChannel == nil ? .unknown : .supported,
                    rfcommChannel: item.cachedSPPChannel)
    }

    private func sleepChanged(_ sleeping: Bool) {
        asleep = sleeping
        updatePower()
        // The controller can take several seconds to return after wake.
        if !sleeping { schedulePowerChecks(after: [2, 6, 15]) }
    }

    private func schedulePowerChecks(after delays: [TimeInterval]) {
        guard !shuttingDown else { return }
        // Keep earlier wake rechecks; only forget items old enough to have run.
        powerChecks = Array(powerChecks.suffix(6)) + delays.map { delay in
            let check = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.updatePower() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: check)
            return check
        }
    }

    func fallbackPoll() {
        updatePower(retryConnectionWatch: true)
        if powerOn, Date().timeIntervalSince(lastPairRefresh) > Self.fallbackPairRefresh { requestPairedRefresh() }
    }

    /// A device connecting or disconnecting often means pairing changed; coalesce bursts into one read.
    private func connectionsChanged() {
        guard !shuttingDown else { return }
        pairRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pairRefresh = nil
                self?.requestPairedRefresh()
            }
        }
        pairRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func requestPairedRefresh() {
        pairRefreshPending = true
        refreshPairedWhenIdle()
    }

    private func refreshPairedWhenIdle() {
        guard pairRefreshPending, pairRefresh == nil, discovery.activeScan == nil, discovery.inspectingAddress == nil else { return }
        reloadPaired()
    }

    private func updatePower(retryConnectionWatch: Bool = false) {
        guard !shuttingDown else { return }
        let next = !asleep && access.authorization == .allowedAlways && controllerPoweredOn()
        let becameAvailable = next && !powerOn
        if next != powerOn {
            powerOn = next
            for session in sessions.values { session.setPower(next) }
            if !next {
                if watchingConnections {
                    discoveryRadio.stopObservingConnections()
                    watchingConnections = false
                }
                probe?.stop(reason: "睡眠或蓝牙已关闭，测试中止")
                discoveryRadio.cancelSPPInspection()
                discoveryRadio.stopScan()
                bluetooth.cancelPairing()
            } else {
                reloadPaired()
            }
            journal.record(next ? "蓝牙控制器可用" : "等待唤醒或蓝牙开启")
        }
        if next, !watchingConnections, becameAvailable || retryConnectionWatch {
            watchingConnections = discoveryRadio.observeConnections { [weak self] in
                MainActor.assumeIsolated { self?.connectionsChanged() }
            }
        }
    }

    private func requireBluetooth() throws {
        switch access.authorization {
        case .allowedAlways:
            guard powerOn else { throw BridgeError("蓝牙控制器尚未就绪，请确认蓝牙已开启") }
        case .notDetermined: throw BridgeError("正在等待蓝牙授权，请在系统提示中允许访问")
        case .restricted, .denied: throw BridgeError("没有蓝牙访问权限，请检查系统设置")
        @unknown default: throw BridgeError("无法确认蓝牙授权状态")
        }
    }

    @discardableResult private func makeSession(_ config: DeviceConfig) -> DeviceSession {
        let session = DeviceSession(config: config, dialer: NativeDialer(ClassicBluetooth()), journal: journal) { config, input, error in
            LocalBridge(alias: config.alias, port: config.port, writer: config.mode == .tcp ? .tcp : .pty,
                        onInput: input, onError: error)
        }
        sessions[config.address] = session
        session.setPower(powerOn)
        session.configure(config)
        return session
    }

    private func mutate(_ body: (inout Settings) throws -> Void) throws {
        if let storageProblem { throw BridgeError(storageProblem) }
        var next = settings
        try body(&next)
        try store.save(next)
        settings = next
    }

    public func snapshot() -> ServiceSnapshot {
        var snap = ServiceSnapshot()
        snap.devices = settings.devices.compactMap { sessions[$0.address]?.currentStatus }
        snap.nearby = discovery.devices
        snap.pairedCount = discovery.pairedCount
        switch access.authorization {
        case .allowedAlways: snap.bluetoothAuthorization = "allowed"
        case .denied: snap.bluetoothAuthorization = "denied"
        case .restricted: snap.bluetoothAuthorization = "restricted"
        case .notDetermined: snap.bluetoothAuthorization = "notDetermined"
        @unknown default: snap.bluetoothAuthorization = "unknown"
        }
        snap.powered = powerOn && access.authorization == .allowedAlways
        snap.scanning = discovery.activeScan != nil
        snap.pairingAddress = pairingAddress
        snap.challenge = challenge
        snap.loginRestore = settings.loginRestore
        snap.logs = journal.entries
        snap.probe = probe?.report ?? lastProbe
        return snap
    }

    public func perform(_ command: Command) throws {
        guard !shuttingDown || command.action == .snapshot else { throw BridgeError("桥接服务正在停止") }
        switch command.action {
        case .snapshot: break
        case .scan:
            try requireBluetooth()
            guard discovery.activeScan == nil, discovery.inspectingAddress == nil, pairingAddress == nil else {
                throw BridgeError("请等待当前扫描、服务检测或配对完成")
            }
            let scan = discovery.beginScan()
            reloadPaired()
            discoveryRadio.scan(found: { [weak self] item in
                self?.discovery.recordInquiry(Self.discoveryRow(item), scan: scan)
            }, completion: { [weak self] error in
                self?.discovery.endScan(scan)
                self?.refreshPairedWhenIdle()
                if let error, error.kind != .cancelled { self?.journal.record(error.localizedDescription) }
            })
        case .stopScan:
            if discovery.activeScan != nil { discoveryRadio.stopScan() }
        case .checkSPP: try inspectService(command)
        case .pair:
            try requireBluetooth()
            let id = try address(command)
            guard pairingAddress == nil, discovery.inspectingAddress == nil else { throw BridgeError("已有设备正在配对或检测服务") }
            guard probe?.report.address != id else { throw BridgeError("请先停止该设备的验证") }
            discoveryRadio.stopScan()
            pairingAddress = id
            bluetooth.pair(address: id, challenge: { [weak self] question in
                switch question {
                case .pin: self?.challenge = PairChallenge(address: id, kind: "pin")
                case .confirm(let value): self?.challenge = PairChallenge(address: id, kind: "confirm", number: value)
                case .display(let value): self?.challenge = PairChallenge(address: id, kind: "display", number: value)
                }
            }, completion: { [weak self] error in
                guard let self else { return }
                self.challenge = nil
                self.pairingAddress = nil
                self.reloadPaired()
                self.journal.record(error?.localizedDescription ?? "配对成功", address: id)
                if error == nil, command.value == "inspectAfterPair", !self.shuttingDown {
                    do { try self.inspectService(Command(.checkSPP, address: id)) }
                    catch { self.journal.record(error.localizedDescription, address: id) }
                }
                if error == nil, let session = self.sessions[id], session.status.desired, session.status.phase == "needsPairing" {
                    session.setDesired(true)
                }
            })
        case .answerPIN, .answerConfirmation:
            try requireBluetooth()
            guard let challenge, command.address == nil || challenge.address == command.address else { throw BridgeError("配对请求已失效") }
            if command.action == .answerPIN, challenge.kind == "pin", let pin = command.value, (1...16).contains(pin.utf8.count) {
                self.challenge = nil
                bluetooth.answerPIN(pin)
            } else if command.action == .answerConfirmation, challenge.kind == "confirm", let answer = Bool(command.value ?? "") {
                self.challenge = nil
                bluetooth.answerConfirmation(answer)
            } else { throw BridgeError("配对答复无效") }
        case .cancelPair:
            if pairingAddress != nil { bluetooth.cancelPairing() }
        case .save:
            guard let candidate = command.device else { throw BridgeError("缺少设备配置") }
            let config = try ConfigurationStore.validated(candidate, others: settings.devices)
            if sessions[config.address] == nil {
                guard let row = discovery.device(at: config.address), row.paired, row.sppStatus == .supported,
                      let channel = row.rfcommChannel, (1...30).contains(channel) else {
                    throw BridgeError("添加前请先确认串口服务，并完成设备配对")
                }
            }
            try mutate { next in
                if let i = next.devices.firstIndex(where: { $0.address == config.address }) { next.devices[i] = config }
                else { next.devices.append(config) }
            }
            if let existing = sessions[config.address] { existing.configure(config) } else { makeSession(config) }
        case .remove:
            let session = try selected(command)
            let id = session.status.config.address
            if probe?.report.address == id { throw BridgeError("请先停止该设备的验证") }
            try mutate { $0.devices.removeAll { $0.address == id }; $0.desired.remove(id) }
            session.stop()
            sessions.removeValue(forKey: id)
        case .connect, .disconnect, .reconnectAll, .disconnectAll:
            let all = command.action == .reconnectAll || command.action == .disconnectAll
            let devices = try all ? Array(sessions.values) : [selected(command)]
            let wanted = command.action == .reconnectAll || command.action == .connect
            try mutate { next in
                for session in devices {
                    let id = session.status.config.address
                    if wanted { next.desired.insert(id) } else { next.desired.remove(id) }
                }
            }
            let waitingForAccess = access.authorization != .allowedAlways
            if waitingForAccess, powerOn { updatePower() }
            for session in devices { session.setDesired(wanted, waitForAccess: waitingForAccess) }
            if !wanted, let probe, devices.contains(where: { $0.status.config.address == probe.report.address }) {
                probe.stop(reason: "用户断开设备，验证已停止")
            }
        case .setLoginRestore:
            guard let enabled = Bool(command.value ?? "") else { throw BridgeError("登录恢复参数无效") }
            try mutate { $0.loginRestore = enabled }
        case .startProbe: try startProbe(command)
        case .stopProbe: probe?.stop(reason: "用户停止验证")
        case .shutdown, .shutdownIfIdle:
            // Manual menu actions carry the count shown to the user. A device may have
            // connected since that snapshot; check before closing any channels.
            if command.action == .shutdown, let expected = command.value,
               Int(expected) != sessions.values.filter({ $0.status.phase == "connected" }).count {
                throw BridgeError("已连接的设备数已变化，请重新确认。")
            }
            if command.action == .shutdownIfIdle, !snapshot().idleForUpdate {
                throw BridgeError("桥接服务正在使用，已推迟自动安装。")
            }
            stop()
            didRequestShutdown?()
        }
    }

    private func inspectService(_ command: Command) throws {
        try requireBluetooth()
        let address = try address(command)
        guard pairingAddress == nil, probe?.report.address != address else { throw BridgeError("此时无法检测服务，请在配对或硬件验证结束后重试") }
        if let session = sessions[address], session.status.phase == "connecting" {
            throw BridgeError("设备正在建立连接，请稍后重试")
        }
        guard let id = discovery.beginInspection(address) else { throw BridgeError("请等待当前检测完成，或重新扫描设备") }
        if let channel = sessions[address]?.currentStatus.channel {
            finishInspection(address, id: id, status: .supported, channel: channel)
            return
        }
        // The Bluetooth layer waits for inquiry completion before starting an SDP query.
        discoveryRadio.inspectSPP(address: address, onDiagnostics: { [weak self] message in
            guard let self, self.discovery.isInspecting(address, id: id) else { return }
            self.journal.record(message, address: address)
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let channel):
                if let channel {
                    self.finishInspection(address, id: id, status: .supported, channel: channel)
                } else if self.discovery.device(at: address)?.paired == false {
                    self.finishInspection(address, id: id, status: .unknown,
                        detail: "配对前可见的服务中没有串口。若已核对线材地址，可先配对再检测。")
                } else {
                    self.finishInspection(address, id: id, status: .unsupported,
                        detail: "设备已响应 SDP 查询，返回的服务中未找到标准串口服务（UUID 0x1101）。")
                }
            case .failure(let error):
                self.finishInspection(address, id: id, status: .unknown, detail: error.localizedDescription)
            }
        }
    }

    private func finishInspection(_ address: String, id: UUID, status: SPPStatus,
                                  channel: UInt8? = nil, detail: String? = nil) {
        guard let row = discovery.finishInspection(address, id: id, status: status, channel: channel, detail: detail) else { return }
        refreshPairedWhenIdle()
        let result = row.rfcommChannel.map { "已确认 RFCOMM Channel \($0)" }
            ?? row.sppDetail ?? "尚未确认可用的 RFCOMM 通道"
        journal.record("串口服务检测 · " + result, address: address)
    }

    private func address(_ command: Command) throws -> String {
        try ConfigurationStore.address(command.address ?? "")
    }

    private func selected(_ command: Command) throws -> DeviceSession {
        let id = try address(command)
        guard let session = sessions[id] else { throw BridgeError("请先添加设备配置") }
        return session
    }

    private func startProbe(_ command: Command) throws {
        try requireBluetooth()
        let session = try selected(command)
        guard probe == nil, pairingAddress == nil, discovery.inspectingAddress == nil else { throw BridgeError("配对、服务检测或验证正在进行") }
        let id = session.status.config.address
        reloadPaired()
        guard discovery.device(at: id)?.paired == true else { throw BridgeError("请先配对再验证") }
        guard let count = command.count, (1...100).contains(count), let mode = command.value,
              ["link", "loopback"].contains(mode) else { throw BridgeError("验证参数无效") }
        session.setTesting(true)
        let runner = ProbeRunner(address: id, mode: mode, target: count, dialer: NativeDialer(ClassicBluetooth())) { [weak self] report in
            guard let self else { return }
            self.lastProbe = report
            self.probe = nil
            do {
                let archive = self.reportURL.deletingLastPathComponent().appendingPathComponent("Reports", isDirectory: true)
                try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let file = "probe-\(Int(report.started.timeIntervalSince1970))-\(UUID().uuidString).json"
                let data = try JSONEncoder().encode(report)
                try data.write(to: archive.appendingPathComponent(file), options: .atomic)
                try data.write(to: self.reportURL, options: .atomic)
            }
            catch { self.journal.record("测试记录保存失败：\(error.localizedDescription)", address: id) }
            if !self.shuttingDown { self.sessions[id]?.setTesting(false) }
            self.journal.record("验证结束：通道 \(report.opened)/\(report.attempts)，回环 \(report.verified)", address: id)
        }
        probe = runner
        runner.start()
    }

    public func stop() {
        guard !shuttingDown else { return }
        shuttingDown = true
        pollTimer?.invalidate()
        for check in powerChecks { check.cancel() }
        powerChecks.removeAll()
        pairRefresh?.cancel()
        pairRefresh = nil
        if watchingConnections { discoveryRadio.stopObservingConnections() }
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        probe?.stop(reason: "桥接服务已停止")
        discoveryRadio.cancelSPPInspection()
        discoveryRadio.stopScan()
        bluetooth.cancelPairing()
        for session in sessions.values { session.stop() }
    }
}
