import BridgeShared
import Foundation

@main
enum DiscoveryInventoryChecks {
    static func main() throws {
        var snapshot = ServiceSnapshot()
        let saved = DeviceConfig(address: "saved", name: "Saved cable", alias: "saved", port: 7001)
        snapshot.devices = [DeviceStatus(config: saved)]
        snapshot.nearby = [
            FoundDevice(address: "verified", name: "Adapter", paired: true, sppStatus: .supported, rfcommChannel: 9),
            FoundDevice(address: "paired", name: "Fixture_sPp-1", paired: true),
            FoundDevice(address: "seen", name: "SPP / Fixture", paired: false, seenInScan: true),
            FoundDevice(address: "checking", name: "Fixture (SPP)", paired: true, sppStatus: .checking),
            FoundDevice(address: "rejected", name: "Fixture SPP", paired: true, sppStatus: .unsupported),
            FoundDevice(address: "prefix", name: "xSPP", paired: true),
            FoundDevice(address: "suffix", name: "SPP2", paired: true),
            FoundDevice(address: "unseen", name: "SPP", paired: false),
            FoundDevice(address: "generic", name: "Bluetooth Console", paired: true)
        ]
        let inventory = DiscoveryInventory(snapshot)
        let known = Set(inventory.consoles.filter(\.isConsole).map(\.id))
        let hints = inventory.consoles.filter(\.isNameHint)
        precondition(known == ["saved", "verified"])
        precondition(Set(hints.map(\.id)) == ["paired", "seen", "checking"])
        precondition(hints.allSatisfy { $0.channel == nil })
        precondition(inventory.all.count == 10 && inventory.all.first?.id == "seen")
        precondition(inventory.consoles.first { $0.id == "verified" }?.channel == 9)
        precondition(inventory.all.filter { $0.matches("bluetooth") }.map(\.id) == ["generic"])

        let savedAtScan = FoundDevice(address: "saved", name: "Updated Fixture SPP", paired: true, seenInScan: true)
        snapshot.nearby.append(savedAtScan)
        let merged = DiscoveryInventory(snapshot)
        precondition(merged.all.count == inventory.all.count)
        let existing = merged.consoles.first { $0.id == "saved" }
        precondition(existing?.name == saved.name && existing?.isNameHint == false && existing?.seenInScan == true)

        let oldRecord = Data(#"{"address":"00:00:00:00:00:01","name":"Fixture SPP","paired":true}"#.utf8)
        snapshot.nearby = [try! JSONDecoder().decode(FoundDevice.self, from: oldRecord)]
        snapshot.devices = []
        let oldEntry = DiscoveryInventory(snapshot).consoles.first
        precondition(oldEntry?.isNameHint == true && oldEntry?.isConsole == false && oldEntry?.channel == nil)
        precondition(oldEntry?.matches("00-00-00-00-00-01") == true)
        try checkNewDeviceDefaults()
        print("PASS: Console inventory classification and collision-free default aliases and ports")
    }

    private static func checkNewDeviceDefaults() throws {
        let address = "00:11:22:33:44:55"
        let alias = "console-001122334455"
        let first = DeviceConfig(address: "other", name: "A", alias: alias.uppercased(), port: 7001)
        let second = DeviceConfig(address: "another", name: "B", alias: alias + "-2", port: 7002)
        var firstPTY = first, secondPTY = second
        firstPTY.mode = .pty
        secondPTY.mode = .pty
        let existing = [firstPTY, secondPTY]
        precondition(NewDeviceDefaults.alias(for: address, existing: []) == alias)
        precondition(NewDeviceDefaults.alias(for: address, existing: [first, second]) == alias)
        precondition(NewDeviceDefaults.alias(for: address, preferred: "Spare-Alias", existing: existing) == "Spare-Alias")
        for preferred in [alias, "../invalid"] {
            precondition(NewDeviceDefaults.alias(for: address, preferred: preferred, existing: existing) == alias + "-3")
        }
        let kept = try NewDeviceDefaults.port(preferred: 6024, existing: existing)
        let retainedAcrossModes = try NewDeviceDefaults.port(preferred: first.port, existing: existing)
        let reassigned = try NewDeviceDefaults.port(preferred: first.port, existing: [first, second])
        precondition(kept == 6024 && retainedAcrossModes == first.port && reassigned == 7003)

        func occupied(_ port: UInt16) -> DeviceConfig {
            DeviceConfig(address: String(port), name: "Fixture", alias: String(port), port: port)
        }
        var devices = (UInt16(7001)...UInt16.max).map(occupied)
        let wrapped = try NewDeviceDefaults.port(existing: devices)
        precondition(wrapped == 1024)
        devices.append(contentsOf: (UInt16(1024)...7000).map(occupied))
        do {
            _ = try NewDeviceDefaults.port(existing: devices)
            preconditionFailure("expected an error when every valid port is assigned")
        } catch {
            precondition(error.localizedDescription.contains("全部 TCP 端口"))
        }
        let found = FoundDevice(address: address, name: "PTY", paired: true)
        let fallback = NewDeviceDefaults.configuration(for: found, existing: devices)
        precondition(fallback.mode == .pty && fallback.alias == alias)
    }
}
