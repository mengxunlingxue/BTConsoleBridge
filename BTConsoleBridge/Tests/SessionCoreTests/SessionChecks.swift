import Darwin
import Foundation
import CoreBluetooth
import BluetoothCore
import BridgeCore
import BridgeShared
import ConfigurationCore
import DiagnosticsCore
@testable import SessionCore
#if !SESSION_STANDALONE
import XCTest
#endif

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = reason }
}

@MainActor private final class FakeAccess: BluetoothAccess {
    var authorization: CBManagerAuthorization
    private var changed: (() -> Void)?

    init(_ authorization: CBManagerAuthorization) { self.authorization = authorization }
    func observe(_ changed: @escaping () -> Void) { self.changed = changed }
    func set(_ authorization: CBManagerAuthorization) {
        self.authorization = authorization
        changed?()
    }
}

private final class FakeDiscovery: BluetoothDiscovery {
    var failNextRegistration = false
    private(set) var registrationAttempts = 0
    private(set) var connectionEvent: (() -> Void)?
    private var scanCompletion: ((ClassicBluetoothError?) -> Void)?
    private var inspectionCompletion: ((Result<UInt8?, ClassicBluetoothError>) -> Void)?

    func observeConnections(_ changed: @escaping () -> Void) -> Bool {
        registrationAttempts += 1
        if failNextRegistration {
            failNextRegistration = false
            return false
        }
        connectionEvent = changed
        return true
    }

    func stopObservingConnections() { connectionEvent = nil }

    func scan(found: @escaping (ClassicDevice) -> Void, completion: @escaping (ClassicBluetoothError?) -> Void) {
        scanCompletion = completion
    }

    func stopScan() {
        let completion = scanCompletion
        scanCompletion = nil
        completion?(nil)
    }

    func inspectSPP(address: String, onDiagnostics: ((String) -> Void)?,
                    completion: @escaping (Result<UInt8?, ClassicBluetoothError>) -> Void) {
        inspectionCompletion = completion
    }

    func cancelSPPInspection() { completeInspection(channel: nil) }

    func completeInspection(channel: UInt8?) {
        let completion = inspectionCompletion
        inspectionCompletion = nil
        completion?(.success(channel))
    }
}

@MainActor private final class FakeLink: RadioLink {
    let received: (Data) -> Void
    let closed: (RadioFailure?) -> Void
    let opened: (Result<UInt8, RadioFailure>) -> Void
    var closedByBridge = false
    var confirmsImmediately = false
    var sent: [Data] = []
    var done: ((RadioFailure?) -> Void)?
    init(_ received: @escaping (Data) -> Void, _ closed: @escaping (RadioFailure?) -> Void,
         _ opened: @escaping (Result<UInt8, RadioFailure>) -> Void) {
        self.received = received
        self.closed = closed
        self.opened = opened
    }
    func send(_ data: Data, completion: @escaping (RadioFailure?) -> Void) {
        sent.append(data)
        done = completion
        if confirmsImmediately { completion(nil) }
    }
    func close() { closedByBridge = true }
}

@MainActor private final class FakeRadio: RadioDialer {
    var links: [FakeLink] = []
    func resetAdapter() {}
    func open(_ address: String, received: @escaping (Data) -> Void, closed: @escaping (RadioFailure?) -> Void,
              opened: @escaping (Result<UInt8, RadioFailure>) -> Void) -> RadioLink {
        let link = FakeLink(received, closed, opened)
        links.append(link)
        return link
    }
}

@MainActor private final class FakePort: LocalPort {
    var issue: String?
    var localReady = false
    var tcpClientAttached: Bool? = false
    var online = false
    var paused = false
    var bytes = Data()
    let input: (Data) -> Void
    init(_ input: @escaping (Data) -> Void) { self.input = input }
    func start() throws { localReady = true }
    func stop() { online = false; localReady = false }
    func setOnline(_ online: Bool) { self.online = online }
    func setInputPaused(_ paused: Bool) { self.paused = paused }
    func deliver(_ bytes: Data) { self.bytes.append(bytes) }
}

private final class LoopbackClient {
    let fd: Int32

    init(port: UInt16) throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw CheckFailure("open test socket") }
        var addr = sockaddr_in()
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        addr.sin_len = UInt8(length)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let status = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socketFD, $0, length) }
        }
        var enabled: Int32 = 1
        guard status == 0, fcntl(socketFD, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else {
            close(socketFD)
            throw CheckFailure("connect local TCP terminal")
        }
        fd = socketFD
    }

    func write(_ payload: Data) throws {
        // Test markers fit in an empty loopback socket's send buffer.
        let written = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == payload.count else { throw CheckFailure("short terminal write") }
    }

    func read(into output: inout Data) throws -> Bool {
        var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let length = Darwin.read(fd, &bytes, bytes.count)
            if length > 0 { output.append(contentsOf: bytes.prefix(length)); continue }
            if length == 0 || errno == ECONNRESET { return true }
            if errno == EINTR { continue }
            if errno == EAGAIN { return false }
            throw CheckFailure("terminal read failed")
        }
    }

    deinit { close(fd) }
}

@MainActor private enum SessionChecks {
    static func check(_ truth: @autoclosure () -> Bool, _ description: String) throws {
        if !truth() { throw CheckFailure(description) }
    }
    static func config() -> DeviceConfig {
        DeviceConfig(address: "01:23:45:67:89:AB", name: "Test", alias: "test", port: 7001)
    }

    static func runSession() throws {
        let radio = FakeRadio()
        var ports: [FakePort] = []
        let config = config()
        let session = DeviceSession(config: config, dialer: radio, journal: EventJournal()) { _, input, _ in
            let port = FakePort(input)
            ports.append(port)
            return port
        }
        session.configure(config)
        session.setDesired(true)
        let first = radio.links[0]
        first.opened(.success(7))
        let payload = Data(0...255)
        first.received(payload)
        ports[0].input(payload)
        try check(ports[0].bytes == payload && first.sent == [payload] && ports[0].paused, "raw duplex and backpressure")
        var switched = config
        switched.alias = "unused"
        session.configure(switched)
        try check(ports.count == 1 && ports[0].online && ports[0].paused, "inactive alias update interrupted TCP")
        switched.mode = .pty
        session.configure(switched)
        try check(radio.links.count == 1 && !first.closedByBridge && ports[1].paused, "port change while radio write is in flight")
        switched.port += 1
        session.configure(switched)
        try check(ports.count == 2 && ports[1].online && session.currentStatus.tcpClientAttached == nil,
                  "inactive port update interrupted PTY")
        first.done?(nil)
        try check(!ports[1].paused && session.status.tx == 256 && session.status.rx == 256, "complete outstanding write after handover")
        ports[1].input(payload)
        let oldWrite = first.done
        first.closed(RadioFailure(message: "断电"))
        try check(session.status.phase == "retrying" && !ports[1].online, "fault releases local clients")
        try check(session.currentStatus.retryAttempt == 1 && session.currentStatus.lastConnectionError == "断电", "first retry history")
        session.setPower(false)
        session.setPower(true)
        try check(session.status.phase == "connecting" && session.currentStatus.retryAttempt == 1 &&
                  session.currentStatus.lastConnectionError == "断电", "retry history during reconnect")
        radio.links[1].opened(.failure(RadioFailure(message: "超时")))
        try check(session.status.phase == "retrying" && session.currentStatus.retryAttempt == 2 &&
                  session.currentStatus.lastConnectionError == "超时", "second failure did not update retry history")
        session.setDesired(true)
        let second = radio.links[2]
        try check(session.currentStatus.retryAttempt == 2, "manual retry erased its history")
        second.opened(.success(9))
        try check(session.currentStatus.lastConnectionError == nil && session.currentStatus.retryAttempt == nil,
                  "successful recovery retained prior error")
        oldWrite?(nil)
        first.opened(.success(3))
        first.received(payload)
        first.closed(nil)
        try check(session.status.channel == 9 && session.status.tx == 256 && session.status.rx == 256 && second.sent.isEmpty, "no stale callbacks or replay")
        second.closed(RadioFailure(message: "认证失败", needsPairing: true))
        try check(session.status.phase == "needsPairing", "authentication requires explicit pairing")
        session.setPower(false)
        session.setPower(true)
        try check(radio.links.count == 3 && session.currentStatus.lastConnectionError == "认证失败",
                  "wake must preserve authentication failures without retrying")
        session.setDesired(false)
        try check(session.status.phase == "idle" && !session.status.desired &&
                  session.currentStatus.lastConnectionError == nil && session.currentStatus.retryAttempt == nil, "manual disconnect")
        try check([1, 2, 3, 4, 5, 6, 50].map { DeviceSession.retryDelay(failures: $0, maximum: 30) } == [1, 2, 4, 8, 16, 30, 30], "bounded backoff")
        session.stop()
    }

    static func runCancelRetry() async throws {
        let radio = FakeRadio()
        var device = config()
        let session = DeviceSession(config: device, dialer: radio, journal: EventJournal()) { _, input, _ in
            FakePort(input)
        }
        defer { session.stop() }
        session.configure(device)
        session.setDesired(true)
        radio.links[0].opened(.failure(RadioFailure(message: "连接超时", kind: ConnectionFailureKind.rfcommTimeout)))
        try check(session.status.phase == "retrying" && session.status.detail?.contains("1 秒后重试") == true, "retry not scheduled")
        try check(session.currentStatus.lastConnectionErrorKind == ConnectionFailureKind.rfcommTimeout,
                  "failure kind not reported with the status")
        device.autoReconnect = false
        session.configure(device)
        try check(session.status.phase == "error" && session.status.detail == "连接超时" &&
                  session.currentStatus.lastConnectionError == "连接超时", "cancelled retry left a pending delay in the error")
        try await Task.sleep(nanoseconds: 1_100_000_000)
        try check(radio.links.count == 1 && session.status.phase == "error", "disabled retry still opened a connection")
    }

    static func wait(_ message: String, until predicate: () throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while try !predicate() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CheckFailure(message) }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    static func runDeviceIsolation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var endpoints: [String: LocalBridge] = [:]
        func start(_ config: DeviceConfig, radio: FakeRadio) -> DeviceSession {
            let session = DeviceSession(config: config, dialer: radio, journal: EventJournal()) { config, input, error in
                let bridge = LocalBridge(alias: config.alias, port: 0, writer: config.mode == .tcp ? .tcp : .pty,
                                         directory: directory, onInput: input, onError: error)
                endpoints[config.alias] = bridge
                return bridge
            }
            session.configure(config)
            session.setDesired(true)
            return session
        }
        let radioA = FakeRadio(), radioB = FakeRadio()
        let configA = DeviceConfig(address: "01:23:45:67:89:AB", name: "A", alias: "a", port: 0)
        let configB = DeviceConfig(address: "01:23:45:67:89:CD", name: "B", alias: "b", port: 0)
        let sessionA = start(configA, radio: radioA), sessionB = start(configB, radio: radioB)
        defer { sessionA.stop(); sessionB.stop() }
        let a = radioA.links[0], b = radioB.links[0]
        a.opened(.success(3))
        b.opened(.success(7))
        a.confirmsImmediately = true
        b.confirmsImmediately = true
        try await wait("two loopback listeners did not start") { endpoints["a"]?.listeningPort != nil && endpoints["b"]?.listeningPort != nil }
        try check(sessionA.currentStatus.localReady == true && sessionA.currentStatus.tcpClientAttached == false,
                  "session reported incorrect status before accepting client")
        let clientA = try LoopbackClient(port: endpoints["a"]!.listeningPort!)
        let clientB = try LoopbackClient(port: endpoints["b"]!.listeningPort!)
        let upA = Data(0...255), upB = Data((0...255).reversed())
        try clientA.write(upA)
        try clientB.write(upB)
        try await wait("local streams crossed or failed to reach their radios") {
            Data(a.sent.joined()) == upA && Data(b.sent.joined()) == upB
        }
        try check(sessionA.currentStatus.tcpClientAttached == true && sessionB.currentStatus.tcpClientAttached == true,
                  "active terminal missing from snapshot")
        let downA = Data([0xff, 3, 13, 0]), downB = Data([0, 0x1b, 13, 10])
        a.received(downA)
        b.received(downB)
        var rxA = Data(), rxB = Data()
        try await wait("radio streams crossed or failed to reach their terminals") {
            _ = try clientA.read(into: &rxA)
            _ = try clientB.read(into: &rxB)
            return rxA == downA && rxB == downB
        }

        a.confirmsImmediately = false
        try clientA.write(Data([42]))
        try await wait("write did not reach failing radio") { Data(a.sent.joined()) == upA + Data([42]) }
        a.closed(RadioFailure(message: "fixture lost power"))
        a.received(Data([0xde, 0xad]))
        a.done?(nil)
        try await wait("disconnected radio retained its TCP client") { try clientA.read(into: &rxA) }
        try check(sessionA.currentStatus.localReady == true && sessionA.currentStatus.tcpClientAttached == false &&
                  sessionB.currentStatus.tcpClientAttached == true, "terminal status leaked between sessions")
        let nextUp = Data([0, 0xff, 1, 2]), nextDown = Data([0xfe, 0, 3, 4])
        try clientB.write(nextUp)
        b.received(nextDown)
        try await wait("healthy session lost its original TCP stream during peer recovery") {
            _ = try clientB.read(into: &rxB)
            return Data(b.sent.joined()) == upB + nextUp && rxB == downB + nextDown
        }
        try check(a.closedByBridge && rxA == downA && sessionA.status.tx == UInt64(upA.count),
                  "failed device forwarded stale data or acknowledged an abandoned write")
        try check(radioB.links.count == 1 && !b.closedByBridge && sessionB.status.channel == 7 &&
                  sessionB.status.tx == UInt64(upB.count + nextUp.count) &&
                  sessionB.status.rx == UInt64(downB.count + nextDown.count), "failure affected another device's radio or counters")
        var changed = configB
        changed.mode = .pty
        let oldTCP = endpoints["b"]!
        sessionB.configure(changed)
        try check(!oldTCP.localReady && oldTCP.tcpClientAttached == false &&
                  sessionB.currentStatus.localReady == true && sessionB.currentStatus.tcpClientAttached == nil &&
                  endpoints["b"]?.listeningPort == nil && !b.closedByBridge, "mode change did not release TCP and publish PTY")
        try await wait("mode change did not close old terminal") { try clientB.read(into: &rxB) }
        let ptyPath = endpoints["b"]!.path
        sessionB.configure(configB)
        try await wait("mode change did not restore TCP") { sessionB.currentStatus.localReady == true }
        var info = stat()
        try check(lstat(ptyPath, &info) == -1 && errno == ENOENT && sessionB.currentStatus.tcpClientAttached == false &&
                  !b.closedByBridge && radioB.links.count == 1, "switching back leaked PTY or replaced the radio")
    }

    static func runConfig() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(directory: directory)
        var settings = try store.load()
        let device = config()
        settings.devices = [device]
        settings.desired = [device.address]
        try store.save(settings)
        let loaded = try store.load()
        try check(loaded.devices == [device] && loaded.desired == settings.desired, "settings round trip")
        var duplicate = device
        duplicate.address = "AA-BB-CC-DD-EE-FF"
        do {
            _ = try ConfigurationStore.validated(duplicate, others: settings.devices)
            throw CheckFailure("duplicate active TCP port allowed")
        } catch is BridgeError {}
        var serial = duplicate
        serial.mode = .pty
        let checkedSerial = try ConfigurationStore.validated(serial, others: [device])
        settings.devices = [device, checkedSerial]
        try store.save(settings)
        let sharedPresets = try store.load()
        try check(sharedPresets.devices == settings.devices, "cross-mode presets did not round-trip")
        var third = device
        third.address = "00:00:00:00:00:03"
        third.port += 1
        _ = try ConfigurationStore.validated(third, others: settings.devices)
        third.mode = .pty
        third.alias = device.alias.uppercased()
        do {
            _ = try ConfigurationStore.validated(third, others: settings.devices)
            throw CheckFailure("case-insensitive active PTY alias collision accepted when switching modes")
        } catch is BridgeError {}
        third.port = device.port
        third.alias += "-3"
        _ = try ConfigurationStore.validated(third, others: settings.devices)
        var traversal = device
        traversal.alias = "../config"
        _ = try ConfigurationStore.validated(traversal, others: [])
        traversal.mode = .pty
        do {
            _ = try ConfigurationStore.validated(traversal, others: [])
            throw CheckFailure("unsafe alias allowed")
        } catch is BridgeError {}
        var dormantPort = serial
        dormantPort.port = 0
        _ = try ConfigurationStore.validated(dormantPort, others: [])
        dormantPort.mode = .tcp
        do {
            _ = try ConfigurationStore.validated(dormantPort, others: [])
            throw CheckFailure("invalid preset accepted when switching to TCP")
        } catch is BridgeError {}
        let legacyJSON = Data("""
        {"config":{"address":"01:23:45:67:89:AB","name":"Test","alias":"test","port":7001,"mode":"tcp","autoReconnect":true,"maxRetrySeconds":30,"restore":true},"phase":"idle","rx":0,"tx":0,"desired":false}
        """.utf8)
        let legacyStatus = try JSONDecoder().decode(DeviceStatus.self, from: legacyJSON)
        try check(legacyStatus.localReady == nil && legacyStatus.tcpClientAttached == nil &&
                  legacyStatus.retryAttempt == nil && legacyStatus.lastConnectionError == nil, "old agent status compatibility")
        let corrupt = Data("invalid".utf8)
        try corrupt.write(to: store.file)
        do { _ = try store.load(); throw CheckFailure("unexpected reset of corrupt config") }
        catch is DecodingError {}
        let after = try Data(contentsOf: store.file)
        try check(after == corrupt, "corrupt config must be preserved")
    }

    static func runAuthorization() throws {
        let initialStates: [(CBManagerAuthorization, String)] = [
            (.notDetermined, "notDetermined"), (.denied, "denied"), (.restricted, "restricted")
        ]
        for (initial, expected) in initialStates {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let access = FakeAccess(initial)
            var powerReads = 0
            var pairedReads = 0
            let controller = BridgeController(store: ConfigurationStore(directory: directory), access: access,
                                              controllerPoweredOn: {
                precondition(access.authorization == .allowedAlways, "read Classic controller while unauthorized")
                powerReads += 1
                return true
            }, pairedDevices: {
                precondition(access.authorization == .allowedAlways, "read paired devices while unauthorized")
                pairedReads += 1
                return []
            }, discoveryRadio: FakeDiscovery())
            defer { controller.stop() }
            func checkUnavailable(_ authorization: String) throws {
                try controller.perform(Command(.snapshot))
                let snapshot = controller.snapshot()
                try check(snapshot.bluetoothAuthorization == authorization && !snapshot.powered && !snapshot.scanning
                          && snapshot.nearby.isEmpty, "authorization snapshot did not reflect \(authorization)")
                for action: Action in [.scan, .pair, .checkSPP, .startProbe, .answerPIN, .answerConfirmation] {
                    do {
                        try controller.perform(Command(action))
                        throw CheckFailure("radio command \(action) accepted with \(authorization)")
                    } catch let error as BridgeError {
                        try check(error.localizedDescription.contains("蓝牙") || error.localizedDescription.contains("授权"),
                                  "radio command \(action) did not explain authorization")
                    }
                }
            }
            try checkUnavailable(expected)
            try check(powerReads == 0 && pairedReads == 0, "startup or request read Classic hardware while unauthorized")
            if initial == .notDetermined {
                access.set(.allowedAlways)
                let granted = controller.snapshot()
                try check(granted.bluetoothAuthorization == "allowed" && granted.powered && granted.pairedCount == 0
                          && powerReads > 0 && pairedReads > 0, "authorization grant did not refresh the controller and pairing list")
                let readsAtGrant = (powerReads, pairedReads)
                access.set(.denied)
                try checkUnavailable("denied")
                try check((powerReads, pairedReads) == readsAtGrant, "revocation accessed Classic hardware")
            }
        }
    }

    static func runPairingEvents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let access = FakeAccess(.notDetermined)
        let radio = FakeDiscovery()
        radio.failNextRegistration = true
        let console = try JSONDecoder().decode(ClassicDevice.self, from:
            Data(#"{"address":"01:23:45:67:89:AB","name":"Console","paired":true}"#.utf8))
        var pairedReads = 0
        let controller = BridgeController(store: ConfigurationStore(directory: directory), access: access,
                                          controllerPoweredOn: { true }, pairedDevices: {
            pairedReads += 1
            return [console]
        }, discoveryRadio: radio)
        defer { controller.stop() }
        try check(radio.registrationAttempts == 0, "watched Classic connections before authorization")
        access.set(.allowedAlways)
        try check(radio.registrationAttempts == 1 && pairedReads == 1, "power-on did not read pairing and try to watch connections")
        for _ in 0..<3 { access.set(.allowedAlways) }
        try check(radio.registrationAttempts == 1, "repeated power callbacks retried a failed subscription too early")
        controller.fallbackPoll()
        controller.fallbackPoll()
        try check(radio.registrationAttempts == 2 && radio.connectionEvent != nil, "fallback did not recover the subscription exactly once")
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try check(pairedReads == 1, "idle Agent re-read the paired list")
        for _ in 0..<5 { radio.connectionEvent?() }
        try await wait("connection event refreshes pairing") { pairedReads == 2 }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try check(pairedReads == 2, "a burst of connection events was not coalesced")

        // Starting an inquiry during the debounce window must not cancel the event.
        radio.connectionEvent?()
        try controller.perform(Command(.scan))
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try check(pairedReads == 3, "read paired devices during an inquiry")
        try controller.perform(Command(.stopScan))
        try check(pairedReads == 4, "inquiry completion lost a deferred pairing event")

        // An SDP query may start before the inquiry has finished stopping. Only the final
        // completion may read the inventory, and only if a pairing refresh was requested.
        try controller.perform(Command(.scan))
        try controller.perform(Command(.checkSPP, address: console.address))
        for _ in 0..<5 { radio.connectionEvent?() }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try controller.perform(Command(.stopScan))
        try check(pairedReads == 5, "inquiry completion reloaded pairing during SDP")
        radio.completeInspection(channel: 4)
        try check(pairedReads == 6, "SDP completion lost or duplicated a deferred pairing event")
        try controller.perform(Command(.checkSPP, address: console.address))
        radio.completeInspection(channel: 4)
        try check(pairedReads == 6, "SDP completion reloaded pairing without a pending event")
        access.set(.denied)
        try check(radio.connectionEvent == nil, "connection observer was retained after permission was revoked")
        access.set(.allowedAlways)
        try check(radio.registrationAttempts == 3 && radio.connectionEvent != nil, "connection observer was not restored")
        controller.stop()
        try check(radio.connectionEvent == nil, "shutdown left a connection observer registered")
    }

    static func runConfirmedShutdown() throws {
        for confirmed in ["0", nil] as [String?] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let controller = BridgeController(store: ConfigurationStore(directory: directory), access: FakeAccess(.denied),
                                              controllerPoweredOn: { false }, pairedDevices: { [] })
            defer { controller.stop() }
            var stops = 0
            controller.didRequestShutdown = { stops += 1 }
            for stale in ["1", "invalid"] {
                do {
                    try controller.perform(Command(.shutdown, value: stale))
                } catch {
                    try check(stops == 0, "rejected confirmation stopped the Agent")
                    continue
                }
                throw CheckFailure("stale or invalid connection count allowed shutdown")
            }
            try controller.perform(Command(.shutdown, value: confirmed))
            try check(stops == 1, "confirmed or legacy shutdown did not stop the Agent")
        }
    }

    static func runDeferredConnection() throws {
        var config = config()
        config.autoReconnect = false
        let radio = FakeRadio()
        let session = DeviceSession(config: config, dialer: radio, journal: EventJournal()) { _, input, _ in
            FakePort(input)
        }
        defer { session.stop() }
        session.configure(config)
        session.setPower(false)
        session.setDesired(true, waitForAccess: true)
        try check(radio.links.isEmpty && session.status.phase == "waitingPower", "restored connection dialed before authorization")
        session.setPower(true)
        session.setPower(true)
        try check(radio.links.count == 1, "grant should release exactly one pending connection")
        radio.links[0].opened(.success(7))
        session.setPower(false)
        session.setPower(true)
        try check(radio.links.count == 1 && radio.links[0].closedByBridge && session.status.phase == "idle",
                  "one-time grant overrode autoReconnect on a later power cycle")

        session.setPower(false)
        session.setDesired(true, waitForAccess: true)
        session.setDesired(false)
        session.setPower(true)
        try check(radio.links.count == 1 && !session.status.desired && session.status.phase == "idle",
                  "user disconnect failed to cancel an authorization-pending connection")
    }

    static func runProbe() async throws {
        let radio = FakeRadio()
        var result: ProbeReport?
        let runner = ProbeRunner(address: config().address, mode: "loopback", target: 2, dialer: radio, interval: 0, quietPeriod: 0.005) { result = $0 }
        runner.start()
        for i in 0..<2 {
            for _ in 0..<100 where radio.links.count <= i { try await Task.sleep(nanoseconds: 1_000_000) }
            try check(radio.links.count == i + 1, "missing probe iteration")
            let link = radio.links[i]
            link.opened(.success(2))
            try check(link.sent.count == 1, "missing echo challenge")
            if i == 0 {
                let data = link.sent[0]
                link.received(data.prefix(5))
                link.done?(nil)
                link.received(data.dropFirst(5))
            } else { link.received(Data([0])) }
            for _ in 0..<100 where !link.closedByBridge { try await Task.sleep(nanoseconds: 1_000_000) }
            try check(link.closedByBridge, "probe did not release channel")
        }
        try check(result?.opened == 2 && result?.verified == 1 && result?.failures == 1 && result?.finished != nil, "probe must distinguish open and verified")
        let linkOnly = ProbeRunner(address: config().address, mode: "link", target: 1, dialer: radio, interval: 0) { result = $0 }
        linkOnly.start()
        for _ in 0..<100 where radio.links.count < 3 { try await Task.sleep(nanoseconds: 1_000_000) }
        try check(radio.links.count == 3, "missing link-only round")
        radio.links[2].opened(.success(4))
        try check(radio.links[2].sent.isEmpty && result?.verified == 0 && result?.opened == 1, "link-only mode must send nothing")
    }

    static func runProbeDeadlines() throws {
        var now: TimeInterval = 0
        var scheduled: (deadline: TimeInterval, item: DispatchWorkItem)?
        func advance(by seconds: TimeInterval) {
            let end = now + seconds
            while let next = scheduled, next.deadline <= end {
                scheduled = nil
                now = next.deadline
                next.item.perform()
            }
            now = end
        }
        let radio = FakeRadio()
        var reports: [ProbeReport] = []
        func start(_ mode: String) -> ProbeRunner {
            let runner = ProbeRunner(address: config().address, mode: mode, target: 1, dialer: radio, interval: 0,
                                     enqueue: { delay, item in scheduled = (now + delay, item) }) { reports.append($0) }
            runner.start()
            advance(by: 0)
            return runner
        }
        let slow = start("link")
        // ACL, full SDP timeout, targeted SDP and RFCOMM can jointly use almost 80 seconds.
        advance(by: 79)
        try check(slow.report.finished == nil && !radio.links[0].closedByBridge, "probe preempted a valid multi-stage open")
        radio.links[0].opened(.success(7))
        try check(slow.report.opened == 1 && slow.report.failures == 0 && radio.links[0].closedByBridge, "slow open failed")

        let hung = start("link")
        guard let deadline = scheduled?.deadline, deadline.isFinite else { throw CheckFailure("missing open watchdog") }
        advance(by: deadline - now)
        radio.links[1].opened(.success(7))
        try check(hung.report.opened == 0 && hung.report.failures == 1 && hung.report.note == "通道建立超时"
                  && radio.links[1].closedByBridge && reports.count == 2, "hung open or late completion miscounted")

        let unanswered = start("loopback")
        radio.links[2].opened(.success(7))
        advance(by: 10)
        try check(unanswered.report.opened == 1 && unanswered.report.failures == 1 && unanswered.report.note == "回环响应超时"
                  && radio.links[2].closedByBridge && reports.count == 3, "opening watchdog leaked into echo phase")
    }
}
#if SESSION_STANDALONE
@main private struct Runner {
    @MainActor static func main() async throws {
        try DiscoveryChecks.scanEvidence()
        try DiscoveryChecks.serviceEvidence()
        try DiscoveryChecks.compatibility()
        try SessionChecks.runConfig()
        try SessionChecks.runAuthorization()
        try await SessionChecks.runPairingEvents()
        try SessionChecks.runDeferredConnection()
        try SessionChecks.runConfirmedShutdown()
        try SessionChecks.runSession()
        try await SessionChecks.runCancelRetry()
        try await SessionChecks.runProbe()
        try SessionChecks.runProbeDeadlines()
        try await SessionChecks.runDeviceIsolation()
        print("PASS: configuration, Bluetooth authorization, event-driven pairing refresh, recovery, backpressure, stale callbacks, probe evidence and deadlines, two-device loopback isolation, discovery evidence and compatibility")
    }
}
#else
final class SessionCoreTests: XCTestCase {
    func testDiscoveryScanEvidence() throws { try DiscoveryChecks.scanEvidence() }
    func testDiscoveryServiceEvidence() throws { try DiscoveryChecks.serviceEvidence() }
    func testDiscoveryCompatibility() throws { try DiscoveryChecks.compatibility() }
    func testConfig() async throws { try await SessionChecks.runConfig() }
    func testAuthorization() async throws { try await SessionChecks.runAuthorization() }
    func testPairingEvents() async throws { try await SessionChecks.runPairingEvents() }
    func testConfirmedShutdown() async throws { try await SessionChecks.runConfirmedShutdown() }
    func testDeferredConnection() async throws { try await SessionChecks.runDeferredConnection() }
    func testRecovery() async throws { try await SessionChecks.runSession() }
    func testDisableScheduledRetry() async throws { try await SessionChecks.runCancelRetry() }
    func testTwoDeviceLoopbackIsolation() async throws { try await SessionChecks.runDeviceIsolation() }
    func testProbe() async throws { try await SessionChecks.runProbe() }
    func testProbeDeadlines() async throws { try await SessionChecks.runProbeDeadlines() }
}
#endif
