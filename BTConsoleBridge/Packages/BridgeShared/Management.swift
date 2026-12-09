import Foundation

@objc public protocol BridgeAgentProtocol {
    func perform(_ request: Data, withReply reply: @escaping (Data) -> Void)
}

public enum AccessMode: String, Codable, CaseIterable { case tcp, pty }
public enum Action: String, Codable {
    case snapshot, scan, stopScan, checkSPP, pair, answerPIN, answerConfirmation, cancelPair
    case save, remove, connect, disconnect, reconnectAll, disconnectAll, setLoginRestore
    case startProbe, stopProbe, shutdown, shutdownIfIdle
}

public struct DeviceConfig: Codable, Equatable {
    public var address: String
    public var name: String
    public var alias: String
    public var port: UInt16
    public var mode: AccessMode
    public var autoReconnect: Bool
    public var maxRetrySeconds: Int
    public var restore: Bool

    public var hasValidAlias: Bool {
        alias.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z"#, options: .regularExpression) != nil
    }

    public init(address: String, name: String, alias: String, port: UInt16, mode: AccessMode = .tcp,
                autoReconnect: Bool = true, maxRetrySeconds: Int = 30, restore: Bool = true) {
        self.address = address
        self.name = name
        self.alias = alias
        self.port = port
        self.mode = mode
        self.autoReconnect = autoReconnect
        self.maxRetrySeconds = maxRetrySeconds
        self.restore = restore
    }
}

public struct Command: Codable {
    public var action: Action
    public var address: String?
    public var device: DeviceConfig?
    public var value: String?
    public var count: Int?
    public init(_ action: Action, address: String? = nil, device: DeviceConfig? = nil, value: String? = nil, count: Int? = nil) {
        self.action = action
        self.address = address
        self.device = device
        self.value = value
        self.count = count
    }
}

public enum SPPStatus: String, Codable { case unknown, checking, supported, unsupported }

public struct FoundDevice: Codable, Equatable {
    public var address: String
    public var name: String
    public var paired: Bool
    public var sppStatus: SPPStatus
    public var rfcommChannel: UInt8?
    public var seenInScan: Bool
    public var sppDetail: String?

    public init(address: String, name: String, paired: Bool, sppStatus: SPPStatus = .unknown,
                rfcommChannel: UInt8? = nil, seenInScan: Bool = false, sppDetail: String? = nil) {
        self.address = address
        self.name = name
        self.paired = paired
        self.rfcommChannel = sppStatus == .supported ? rfcommChannel.flatMap { (1...30).contains($0) ? $0 : nil } : nil
        self.sppStatus = sppStatus == .supported && self.rfcommChannel == nil ? .unknown : sppStatus
        self.seenInScan = seenInScan
        self.sppDetail = sppDetail
    }

    public func isConsoleCandidate(configuredAddresses: Set<String>) -> Bool {
        configuredAddresses.contains(address) || (sppStatus == .supported && rfcommChannel != nil)
    }

    // v0.1.0 combined system pairings and scan results without recording SPP evidence.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(address: values.decode(String.self, forKey: .address),
                      name: values.decode(String.self, forKey: .name),
                      paired: values.decode(Bool.self, forKey: .paired),
                      sppStatus: values.decodeIfPresent(SPPStatus.self, forKey: .sppStatus) ?? .unknown,
                      rfcommChannel: values.decodeIfPresent(UInt8.self, forKey: .rfcommChannel),
                      seenInScan: values.decodeIfPresent(Bool.self, forKey: .seenInScan) ?? false,
                      sppDetail: values.decodeIfPresent(String.self, forKey: .sppDetail))
    }
}

public struct PairChallenge: Codable {
    public var address: String
    public var kind: String
    public var number: UInt32?
    public init(address: String, kind: String, number: UInt32? = nil) {
        self.address = address
        self.kind = kind
        self.number = number
    }
}

public struct DeviceStatus: Codable {
    public var config: DeviceConfig
    public var phase = "idle"
    public var localIssue: String?
    public var localReady: Bool?
    public var tcpClientAttached: Bool?
    public var lastConnectionError: String?
    /// A `ConnectionFailureKind` value. Kept as a string so either side tolerates kinds it does not know.
    public var lastConnectionErrorKind: String?
    public var retryAttempt: Int?
    public var detail: String?
    public var rx: UInt64 = 0
    public var tx: UInt64 = 0
    public var channel: UInt8?
    public var desired = false
    public init(config: DeviceConfig) { self.config = config }
}

/// Machine-readable causes of a failed connection, so the UI never has to match message text.
public enum ConnectionFailureKind {
    /// The RFCOMM channel did not open in time: usually cable power, or another client still holds the link.
    public static let rfcommTimeout = "rfcommTimeout"
}

public struct LogEntry: Codable {
    public var date: Date
    public var address: String?
    public var message: String
    public init(date: Date = Date(), address: String?, message: String) {
        self.date = date
        self.address = address
        self.message = message
    }
}

public struct ProbeReport: Codable {
    public var address: String
    public var mode: String
    public var target: Int
    public var attempts = 0
    public var opened = 0
    public var verified = 0
    public var failures = 0
    public var started = Date()
    public var finished: Date?
    public var note: String?
    public var system = ProcessInfo.processInfo.operatingSystemVersionString
    public init(address: String, mode: String, target: Int) {
        self.address = address
        self.mode = mode
        self.target = target
    }
}

public struct ServiceSnapshot: Codable {
    public var devices: [DeviceStatus] = []
    public var nearby: [FoundDevice] = []
    public var scanning = false
    public var bluetoothAuthorization = "unknown"
    public var powered = false
    public var pairedCount = 0
    public var loginRestore = false
    public var logs: [LogEntry] = []
    public var pairingAddress: String?
    public var challenge: PairChallenge?
    public var probe: ProbeReport?
    public var version = "1.0.1"
    public init() {}
}

public struct Reply: Codable {
    public var state: ServiceSnapshot
    public var error: String?
    public init(state: ServiceSnapshot, error: String? = nil) {
        self.state = state
        self.error = error
    }
}

extension ServiceSnapshot {
    public var idleForUpdate: Bool {
        !scanning && pairingAddress == nil && challenge == nil
            && (probe == nil || probe?.finished != nil)
            && !nearby.contains { $0.sppStatus == .checking }
            && devices.allSatisfy { !$0.desired && $0.phase == "idle" && $0.tcpClientAttached != true }
    }
}
