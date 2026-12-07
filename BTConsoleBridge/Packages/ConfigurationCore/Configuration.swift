import Foundation
import BridgeShared

public struct BridgeError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

public struct Settings: Codable {
    public var devices: [DeviceConfig] = []
    public var desired: Set<String> = []
    public var loginRestore = false
    public var loginSession: String?
    public init() {}
}

public struct ConfigurationStore {
    public let file: URL
    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BTConsoleBridge", isDirectory: true)
        file = base.appendingPathComponent("devices.json")
    }

    public static func address(_ raw: String) throws -> String {
        let clean = raw.uppercased()
        let pattern = #"^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$|^(?:[0-9A-F]{2}-){5}[0-9A-F]{2}$"#
        guard clean.range(of: pattern, options: .regularExpression) != nil else { throw BridgeError("蓝牙地址无效") }
        return clean.replacingOccurrences(of: "-", with: ":")
    }

    public static func validated(_ device: DeviceConfig, others: [DeviceConfig]) throws -> DeviceConfig {
        var result = device
        result.address = try address(device.address)
        result.name = result.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.name.isEmpty, result.name.count <= 100 else { throw BridgeError("请输入 1 至 100 字的设备名称") }
        guard (1...3600).contains(device.maxRetrySeconds) else { throw BridgeError("重连上限为 1 至 3600 秒") }
        let peers = others.filter { $0.address != result.address && $0.mode == result.mode }
        switch result.mode {
        case .tcp:
            guard result.port >= 1024 else { throw BridgeError("端口范围为 1024 至 65535") }
            guard !peers.contains(where: { $0.port == result.port }) else { throw BridgeError("此端口已分配给另一台设备") }
        case .pty:
            guard result.hasValidAlias else {
                throw BridgeError("路径别名仅允许字母、数字、下划线和短横线，首字符须为字母或数字")
            }
            guard !peers.contains(where: { $0.alias.caseInsensitiveCompare(result.alias) == .orderedSame }) else {
                throw BridgeError("此别名已被使用")
            }
        }
        return result
    }

    public func load() throws -> Settings {
        let bytes: Data
        do { bytes = try Data(contentsOf: file) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return Settings() }
        var settings = try JSONDecoder().decode(Settings.self, from: bytes)
        var checked: [DeviceConfig] = []
        for candidate in settings.devices {
            let device = try Self.validated(candidate, others: checked)
            guard !checked.contains(where: { $0.address == device.address }) else { throw BridgeError("配置中有重复设备地址") }
            checked.append(device)
        }
        settings.devices = checked
        settings.desired.formIntersection(checked.map(\.address))
        return settings
    }

    public func save(_ settings: Settings) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(settings).write(to: file, options: .atomic)
    }
}
