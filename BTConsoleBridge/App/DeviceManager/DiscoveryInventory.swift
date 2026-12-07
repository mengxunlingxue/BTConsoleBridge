import BridgeShared
import Foundation

struct DiscoveryEntry: Identifiable {
    let id: String
    let found: FoundDevice?
    let config: DeviceConfig?
    let isConsole: Bool

    var name: String { config?.name ?? found?.name ?? id }
    var seenInScan: Bool { found?.seenInScan == true }
    // A delimited SPP token helps a user find a cable. Only SDP can confirm a channel.
    var isNameHint: Bool {
        guard !isConsole, let found, found.paired || found.seenInScan,
              found.sppStatus == .unknown || found.sppStatus == .checking else { return false }
        return found.name.split { !$0.isLetter && !$0.isNumber }.contains { $0.uppercased() == "SPP" }
    }

    var channel: UInt8? {
        guard let found, found.sppStatus == .supported,
              let channel = found.rfcommChannel, (1...30).contains(channel) else { return nil }
        return channel
    }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let normalized = trimmed.replacingOccurrences(of: ":", with: "-")
        return name.localizedCaseInsensitiveContains(trimmed)
            || found?.name.localizedCaseInsensitiveContains(trimmed) == true
            || id.replacingOccurrences(of: ":", with: "-").localizedCaseInsensitiveContains(normalized)
    }
}

struct DiscoveryInventory {
    let all: [DiscoveryEntry]
    var consoles: [DiscoveryEntry] { all.filter { $0.isConsole || $0.isNameHint } }

    init(_ snapshot: ServiceSnapshot?) {
        var configs: [String: DeviceConfig] = [:]
        var found: [String: FoundDevice] = [:]
        for device in snapshot?.devices ?? [] { configs[device.config.address] = device.config }
        for item in snapshot?.nearby ?? [] { found[item.address] = item }
        let configured = Set(configs.keys)
        all = configured.union(found.keys).map { address in
            let item = found[address]
            let config = configs[address]
            let candidate = item?.isConsoleCandidate(configuredAddresses: configured) ?? (config != nil)
            return DiscoveryEntry(id: address, found: item, config: config, isConsole: candidate)
        }.sorted { lhs, rhs in
            if lhs.seenInScan != rhs.seenInScan { return lhs.seenInScan }
            if lhs.isConsole != rhs.isConsole { return lhs.isConsole }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }
}

enum NewDeviceDefaults {
    static func configuration(for item: FoundDevice, existing: [DeviceConfig]) -> DeviceConfig {
        let port = try? Self.port(existing: existing)
        return DeviceConfig(address: item.address, name: item.name, alias: alias(for: item.address, existing: existing),
                            port: port ?? 7001, mode: port == nil ? .pty : .tcp)
    }

    static func alias(for address: String, preferred: String? = nil, existing: [DeviceConfig]) -> String {
        let used = Set(existing.lazy.filter { $0.mode == .pty }.map { $0.alias.lowercased() })
        if let preferred,
           preferred.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z"#, options: .regularExpression) != nil,
           !used.contains(preferred.lowercased()) {
            return preferred
        }
        let base = "console-" + address.filter { $0.isASCII && $0.isHexDigit }.prefix(12).lowercased()
        var alias = base
        var suffix = 2
        while used.contains(alias) {
            alias = "\(base)-\(suffix)"
            suffix += 1
        }
        return alias
    }

    static func port(preferred: UInt16? = nil, existing: [DeviceConfig]) throws -> UInt16 {
        let used = Set(existing.lazy.filter { $0.mode == .tcp }.map(\.port))
        if let preferred, preferred >= 1024, !used.contains(preferred) { return preferred }
        if let port = (UInt16(7001)...UInt16.max).first(where: { !used.contains($0) })
            ?? (UInt16(1024)...7000).first(where: { !used.contains($0) }) {
            return port
        }
        throw NoAvailablePort()
    }

    private struct NoAvailablePort: LocalizedError {
        var errorDescription: String? { "已配置的设备占用了 1024–65535 范围内的全部 TCP 端口。" }
    }
}
