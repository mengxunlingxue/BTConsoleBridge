import Foundation
import BridgeShared
import BridgeCore
import BluetoothCore
import DiagnosticsCore

struct RadioFailure: LocalizedError {
    var message: String
    var needsPairing = false
    /// A `ConnectionFailureKind` value when the cause is known.
    var kind: String?
    var errorDescription: String? { message }
}

@MainActor protocol RadioLink: AnyObject {
    func send(_ data: Data, completion: @escaping (RadioFailure?) -> Void)
    func close()
}

@MainActor protocol RadioDialer {
    func resetAdapter()
    func open(_ address: String, received: @escaping (Data) -> Void, closed: @escaping (RadioFailure?) -> Void,
              opened: @escaping (Result<UInt8, RadioFailure>) -> Void) -> RadioLink
}

@MainActor final class NativeDialer: RadioDialer {
    private var bluetooth: ClassicBluetooth
    init(_ bluetooth: ClassicBluetooth) { self.bluetooth = bluetooth }

    func resetAdapter() { bluetooth = ClassicBluetooth() }

    static func failure(_ error: ClassicBluetoothError) -> RadioFailure {
        RadioFailure(message: error.localizedDescription, needsPairing: error.kind == .authentication,
                     kind: error.kind == .channelTimeout ? ConnectionFailureKind.rfcommTimeout : nil)
    }

    func open(_ address: String, received: @escaping (Data) -> Void, closed: @escaping (RadioFailure?) -> Void,
              opened: @escaping (Result<UInt8, RadioFailure>) -> Void) -> RadioLink {
        let connection = bluetooth.connect(address: address, received: received, closed: { error in
            closed(error.map(Self.failure))
        }, completion: { result in
            switch result {
            case .success(let connection):
                if let channel = connection.channelID { opened(.success(channel)) }
                else { opened(.failure(RadioFailure(message: "RFCOMM 通道号不可用"))) }
            case .failure(let error): opened(.failure(Self.failure(error)))
            }
        })
        return NativeLink(connection)
    }
}

@MainActor private final class NativeLink: RadioLink {
    let connection: ClassicConnection
    init(_ connection: ClassicConnection) { self.connection = connection }
    func send(_ data: Data, completion: @escaping (RadioFailure?) -> Void) {
        connection.send(data) { error in completion(error.map(NativeDialer.failure)) }
    }
    func close() { connection.close() }
}

@MainActor protocol LocalPort: AnyObject {
    var issue: String? { get }
    var localReady: Bool { get }
    var tcpClientAttached: Bool? { get }
    func start() throws
    func stop()
    func setOnline(_ online: Bool)
    func setInputPaused(_ paused: Bool)
    func deliver(_ bytes: Data)
}
extension LocalBridge: LocalPort {}

typealias PortBuilder = @MainActor (DeviceConfig, @escaping (Data) -> Void, @escaping (String) -> Void) -> LocalPort

@MainActor final class DeviceSession {
    private(set) var status: DeviceStatus
    private let dialer: RadioDialer
    private let journal: EventJournal
    private let makePort: PortBuilder
    private var port: LocalPort?
    private var writePending = false
    private var startIssue: String?
    private var portGeneration: UInt64 = 0
    private var link: RadioLink?
    private var generation: UInt64 = 0
    private var retry: DispatchWorkItem?
    private var localRetry: DispatchWorkItem?
    private var failures = 0
    private var powerAvailable = true
    private var suspendedForProbe = false
    private var pendingAccess = false

    init(config: DeviceConfig, dialer: RadioDialer, journal: EventJournal, makePort: @escaping PortBuilder) {
        self.status = DeviceStatus(config: config)
        self.dialer = dialer
        self.journal = journal
        self.makePort = makePort
    }

    var currentStatus: DeviceStatus {
        var copy = status
        copy.localIssue = startIssue ?? port?.issue
        copy.localReady = port?.localReady ?? false
        copy.tcpClientAttached = status.config.mode == .tcp ? (port?.tcpClientAttached ?? false) : nil
        return copy
    }

    func configure(_ config: DeviceConfig) {
        let old = status.config
        status.config = config
        let endpointChanged = old.mode != config.mode || (config.mode == .tcp ? old.port != config.port : old.alias != config.alias)
        if port == nil || endpointChanged {
            rebuildPort()
        }
        if !config.autoReconnect, status.phase == "retrying" {
            retry?.cancel()
            retry = nil
            transition("error", status.lastConnectionError)
        }
    }

    private func rebuildPort() {
        localRetry?.cancel()
        portGeneration &+= 1
        let id = portGeneration
        port?.stop()
        let candidate = makePort(status.config, { [weak self] data in
            guard let self, self.portGeneration == id else { return }
            self.input(data)
        }, { [weak self] message in
            guard let self, self.portGeneration == id else { return }
            self.journal.record(message, address: self.status.config.address)
        })
        port = candidate
        do {
            try candidate.start()
            startIssue = nil
            candidate.setOnline(status.phase == "connected")
            candidate.setInputPaused(writePending)
        } catch {
            startIssue = error.localizedDescription
            journal.record("本地接入口启动失败：\(error.localizedDescription)", address: status.config.address)
            let retry = DispatchWorkItem { [weak self] in self?.rebuildPort() }
            localRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: retry)
        }
    }

    func setDesired(_ wanted: Bool, waitForAccess: Bool = false) {
        pendingAccess = wanted && waitForAccess && !powerAvailable
        status.desired = wanted
        if !wanted { clearFailureHistory() }
        if suspendedForProbe { return }
        if wanted { begin() }
        else { releaseRadio(); transition("idle") }
    }

    func setPower(_ available: Bool) {
        guard powerAvailable != available else { return }
        powerAvailable = available
        guard status.desired, !suspendedForProbe, status.phase != "needsPairing" else { return }
        if !available {
            releaseRadio()
            transition("waitingPower")
        } else if status.phase == "waitingPower" {
            if pendingAccess || status.config.autoReconnect { begin() }
            else { transition("idle") }
        }
    }

    func setTesting(_ enabled: Bool) {
        suspendedForProbe = enabled
        releaseRadio()
        if enabled { transition("testing") }
        else if status.desired { begin() }
        else { transition("idle") }
    }

    func stop() {
        status.desired = false
        clearFailureHistory()
        releaseRadio()
        portGeneration &+= 1
        localRetry?.cancel()
        port?.stop()
        port = nil
        transition("idle")
    }

    private func transition(_ phase: String, _ detail: String? = nil) {
        if status.phase != phase || status.detail != detail {
            journal.record([phase, detail].compactMap { $0 }.joined(separator: " · "), address: status.config.address)
        }
        status.phase = phase
        status.detail = detail
    }

    private func clearFailureHistory() {
        failures = 0
        status.lastConnectionError = nil
        status.lastConnectionErrorKind = nil
        status.retryAttempt = nil
    }

    private func releaseRadio() {
        generation &+= 1
        retry?.cancel()
        retry = nil
        writePending = false
        port?.setOnline(false)
        port?.setInputPaused(false)
        let old = link
        link = nil
        status.channel = nil
        old?.close()
    }

    private func begin() {
        releaseRadio()
        guard powerAvailable else { transition("waitingPower"); return }
        pendingAccess = false
        let id = generation
        transition("connecting")
        link = dialer.open(status.config.address, received: { [weak self] bytes in
            guard let self, self.generation == id else { return }
            self.status.rx &+= UInt64(bytes.count)
            self.port?.deliver(bytes)
        }, closed: { [weak self] error in
            guard let self, self.generation == id else { return }
            self.failure(error ?? RadioFailure(message: "RFCOMM 已关闭"))
        }, opened: { [weak self] result in
            guard let self, self.generation == id else { return }
            switch result {
            case .success(let channel):
                self.status.channel = channel
                self.clearFailureHistory()
                self.transition("connected")
                self.port?.setOnline(true)
            case .failure(let error): self.failure(error)
            }
        })
    }

    static func retryDelay(failures: Int, maximum: Int) -> Int {
        min(maximum, 1 << max(0, min(failures - 1, 12)))
    }

    private func failure(_ error: RadioFailure) {
        releaseRadio()
        status.lastConnectionError = error.message
        status.lastConnectionErrorKind = error.kind
        if error.needsPairing { transition("needsPairing", error.message); return }
        guard status.desired, status.config.autoReconnect else { transition("error", error.message); return }
        failures += 1
        status.retryAttempt = failures
        if failures.isMultiple(of: 3) {
            dialer.resetAdapter()
            journal.record("已重建该设备的蓝牙连接管理对象", address: status.config.address)
        }
        let seconds = Self.retryDelay(failures: failures, maximum: status.config.maxRetrySeconds)
        transition("retrying", "\(error.message) · \(seconds) 秒后重试")
        let id = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == id, self.status.desired else { return }
            self.begin()
        }
        retry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: item)
    }

    private func input(_ data: Data) {
        guard !data.isEmpty, status.phase == "connected", let link else { return }
        let id = generation
        writePending = true
        port?.setInputPaused(true)
        link.send(data) { [weak self] error in
            guard let self, self.generation == id else { return }
            if let error { self.failure(error) }
            else {
                self.status.tx &+= UInt64(data.count)
                self.writePending = false
                self.port?.setInputPaused(false)
            }
        }
    }
}
