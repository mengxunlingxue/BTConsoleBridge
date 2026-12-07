import Foundation
import BridgeShared

/// Main-thread inventory. System pairing and presence in this inquiry are independent facts.
struct DiscoveryCatalog {
    private var rows: [String: FoundDevice] = [:]
    private var explicitlyChecked: Set<String> = []
    private(set) var activeScan: UUID?
    private var inspection: (address: String, id: UUID)?
    var inspectingAddress: String? { inspection?.address }
    var pairedCount: Int { rows.values.filter(\.paired).count }
    var devices: [FoundDevice] { rows.values.sorted { ($0.name, $0.address) < ($1.name, $1.address) } }
    func device(at address: String) -> FoundDevice? { rows[address] }

    mutating func beginScan() -> UUID {
        let id = UUID()
        activeScan = id
        rows = rows.filter { $0.value.paired || $0.key == inspectingAddress }
        explicitlyChecked.formIntersection(rows.keys)
        for address in Array(rows.keys) { rows[address]?.seenInScan = false }
        return id
    }

    mutating func endScan(_ id: UUID) {
        if activeScan == id { activeScan = nil }
    }

    mutating func recordInquiry(_ device: FoundDevice, scan id: UUID) {
        guard id == activeScan else { return }
        merge(device, sighting: true)
    }

    mutating func refreshPaired(_ paired: [FoundDevice]) {
        let ids = Set(paired.map(\.address))
        for key in Array(rows.keys) where !ids.contains(key) {
            if rows[key]?.seenInScan == true || key == inspectingAddress { rows[key]?.paired = false }
            else {
                rows.removeValue(forKey: key)
                explicitlyChecked.remove(key)
            }
        }
        for var item in paired {
            item.paired = true
            merge(item, sighting: false)
        }
    }

    private mutating func merge(_ device: FoundDevice, sighting: Bool) {
        var row = rows[device.address] ?? FoundDevice(address: device.address, name: device.name, paired: device.paired)
        // A name read from an earlier pairing may be empty or just the address.
        if !device.name.isEmpty, device.name != device.address,
           sighting || !row.seenInScan || row.name == row.address { row.name = device.name }
        if !row.paired && device.paired && row.sppStatus != .checking {
            // Bonding can expose records which a pre-pairing service query could not read.
            explicitlyChecked.remove(device.address)
            row.sppDetail = nil
            if row.sppStatus != .supported { row.sppStatus = .unknown }
        }
        row.paired = device.paired
        row.seenInScan = row.seenInScan || sighting
        // A completed targeted query outranks cached service records in a pairing refresh.
        if !explicitlyChecked.contains(device.address), row.sppStatus != .checking,
           device.sppStatus == .supported, let channel = device.rfcommChannel {
            row.sppStatus = .supported
            row.rfcommChannel = channel
        }
        rows[device.address] = row
    }

    func isInspecting(_ address: String, id: UUID) -> Bool {
        inspection?.address == address && inspection?.id == id
    }

    mutating func beginInspection(_ address: String) -> UUID? {
        guard inspection == nil, var row = rows[address] else { return nil }
        let id = UUID()
        inspection = (address, id)
        row.sppStatus = .checking
        row.rfcommChannel = nil
        row.sppDetail = nil
        rows[address] = row
        return id
    }

    @discardableResult
    mutating func finishInspection(_ address: String, id: UUID, status: SPPStatus, channel: UInt8? = nil,
                                   detail: String? = nil) -> FoundDevice? {
        guard isInspecting(address, id: id) else { return nil }
        inspection = nil
        guard let row = rows[address] else { return nil }
        explicitlyChecked.insert(address)
        let updated = FoundDevice(address: address, name: row.name, paired: row.paired, sppStatus: status,
                                  rfcommChannel: channel, seenInScan: row.seenInScan, sppDetail: detail)
        rows[address] = updated
        return updated
    }
}
