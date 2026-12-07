import Foundation
import BridgeShared
@testable import SessionCore

private struct DiscoveryCheckFailure: Error, CustomStringConvertible {
    let description: String
}

enum DiscoveryChecks {
    private static let console = "01:23:45:67:89:AB"
    private static let peripheral = "01:23:45:67:89:CD"
    private static let additional = "01:23:45:67:89:EF"

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw DiscoveryCheckFailure(description: message) }
    }

    private static func item(_ address: String, name: String, paired: Bool = false) -> FoundDevice {
        FoundDevice(address: address, name: name, paired: paired)
    }

    static func scanEvidence() throws {
        var catalog = DiscoveryCatalog()
        let system = item(console, name: "Console", paired: true)
        let discovered = item(peripheral, name: "Keyboard")
        catalog.refreshPaired([system])
        try check(catalog.pairedCount == 1 && catalog.devices.count == 1 &&
                  catalog.device(at: console)?.seenInScan == false, "A paired inventory row looked freshly discovered")

        let first = catalog.beginScan()
        catalog.recordInquiry(discovered, scan: first)
        catalog.recordInquiry(item(peripheral, name: "Wireless Keyboard"), scan: first)
        catalog.recordInquiry(item(console, name: "Console A", paired: true), scan: first)
        catalog.refreshPaired([system])
        try check(catalog.devices.count == 2 && catalog.pairedCount == 1 &&
                  catalog.device(at: peripheral)?.name == "Wireless Keyboard" &&
                  catalog.device(at: peripheral)?.seenInScan == true &&
                  catalog.device(at: console)?.seenInScan == true && catalog.device(at: console)?.name == "Console A",
                  "Name update, inventory refresh or duplicate inquiry lost current scan evidence")
        catalog.endScan(first)
        catalog.recordInquiry(item(additional, name: "Late"), scan: first)
        try check(catalog.device(at: additional) == nil && catalog.device(at: peripheral)?.seenInScan == true,
                  "A completed inquiry accepted late results or discarded its findings")

        let second = catalog.beginScan()
        catalog.recordInquiry(discovered, scan: first)
        catalog.endScan(first)
        try check(catalog.devices.count == 1 && catalog.device(at: console)?.seenInScan == false,
                  "New scan retained an old sighting")
        catalog.recordInquiry(item(additional, name: "Current"), scan: second)
        try check(catalog.device(at: additional)?.seenInScan == true, "Old completion stopped a more recent scan")
        catalog.endScan(second)
        catalog.refreshPaired([])
        try check(catalog.pairedCount == 0 && catalog.device(at: console) == nil &&
                  catalog.device(at: additional)?.seenInScan == true, "An unpaired history-only device remained in view")
    }

    static func serviceEvidence() throws {
        var catalog = DiscoveryCatalog()
        let cached = FoundDevice(address: console, name: "Console", paired: true,
                                 sppStatus: .supported, rfcommChannel: 4)
        catalog.refreshPaired([cached, item(peripheral, name: "Console Keyboard", paired: true)])
        try check(catalog.device(at: console)?.isConsoleCandidate(configuredAddresses: []) == true,
                  "Known SPP record with usable channel missing from candidates")
        try check(catalog.device(at: peripheral)?.isConsoleCandidate(configuredAddresses: []) == false,
                  "A paired device name was treated as SPP evidence")
        let changedCache = FoundDevice(address: console, name: "Console", paired: true,
                                       sppStatus: .supported, rfcommChannel: 6)
        catalog.refreshPaired([changedCache, item(peripheral, name: "Console Keyboard", paired: true)])
        try check(catalog.device(at: console)?.rfcommChannel == 6, "A fresher system cache channel was ignored")
        guard let attempt = catalog.beginInspection(console) else {
            throw DiscoveryCheckFailure(description: "Could not begin service inspection")
        }
        try check(catalog.beginInspection(peripheral) == nil, "Started a second SDP inspection while one was pending")
        catalog.finishInspection(console, id: UUID(), status: .supported, channel: 12)
        try check(catalog.device(at: console)?.sppStatus == .checking, "Mismatched inspection callback changed the result")
        catalog.finishInspection(console, id: attempt, status: .unsupported)
        catalog.refreshPaired([cached])
        try check(catalog.device(at: console)?.sppStatus == .unsupported &&
                  catalog.device(at: console)?.rfcommChannel == nil &&
                  catalog.device(at: console)?.isConsoleCandidate(configuredAddresses: []) == false,
                  "A stale cached record superseded the explicit negative SDP response")
        try check(catalog.device(at: console)?.isConsoleCandidate(configuredAddresses: [console]) == true,
                  "A configured device disappeared from candidates")
        guard let retry = catalog.beginInspection(console) else {
            throw DiscoveryCheckFailure(description: "Could not repeat service inspection")
        }
        catalog.finishInspection(console, id: attempt, status: .supported, channel: 4)
        try check(catalog.device(at: console)?.sppStatus == .checking, "Previous inspection completed the new attempt")
        catalog.finishInspection(console, id: retry, status: .supported, channel: 27)
        try check(catalog.device(at: console)?.rfcommChannel == 27 &&
                  catalog.device(at: console)?.isConsoleCandidate(configuredAddresses: []) == true,
                  "Verified RFCOMM channel missing from candidates")
        guard let interrupted = catalog.beginInspection(console) else {
            throw DiscoveryCheckFailure(description: "Could not exercise an interrupted inspection")
        }
        catalog.finishInspection(console, id: interrupted, status: .unknown, detail: "SDP timed out")
        catalog.refreshPaired([cached])
        try check(catalog.device(at: console)?.sppStatus == .unknown &&
                  catalog.device(at: console)?.sppDetail == "SDP timed out" &&
                  catalog.device(at: console)?.isConsoleCandidate(configuredAddresses: []) == false,
                  "Failed SDP query was misreported as supported or definitively absent")
        let scan = catalog.beginScan()
        catalog.recordInquiry(item(additional, name: "Unknown adapter"), scan: scan)
        catalog.endScan(scan)
        guard let beforePairing = catalog.beginInspection(additional) else {
            throw DiscoveryCheckFailure(description: "Could not inspect an unpaired device")
        }
        catalog.finishInspection(additional, id: beforePairing, status: .unknown, detail: "Authentication required")
        let newBond = FoundDevice(address: additional, name: "Adapter", paired: true, sppStatus: .supported, rfcommChannel: 13)
        catalog.refreshPaired([changedCache, newBond])
        try check(catalog.device(at: additional)?.rfcommChannel == 13 && catalog.device(at: additional)?.sppDetail == nil,
                  "Pairing could not replace a pre-authentication failure with available SPP evidence")
        for channel: UInt8? in [nil, 0, 31] {
            let invalid = FoundDevice(address: console, name: "Console", paired: true, sppStatus: .supported,
                                      rfcommChannel: channel)
            try check(!invalid.isConsoleCandidate(configuredAddresses: []), "Invalid RFCOMM channel enabled a candidate")
        }
    }

    static func compatibility() throws {
        // Exact required reply/snapshot/device keys emitted by 0.1.0. Its nearby array mixed inventory and inquiry.
        let oldReply = Data("""
        {"state":{"version":"0.1.0","devices":[],"nearby":[{"address":"01:23:45:67:89:AB","name":"Console","paired":true}],"scanning":false,"bluetoothAuthorization":"allowed","powered":true,"pairedCount":1,"loginRestore":false,"logs":[]}}
        """.utf8)
        let decoded = try JSONDecoder().decode(Reply.self, from: oldReply)
        guard let row = decoded.state.nearby.first else { throw DiscoveryCheckFailure(description: "Lost legacy device") }
        try check(!row.seenInScan && row.sppStatus == .unknown && row.rfcommChannel == nil &&
                  !row.isConsoleCandidate(configuredAddresses: []), "Legacy mixed records gained invented scan or SPP evidence")

        let current = FoundDevice(address: peripheral, name: "SPP Adapter", paired: false, sppStatus: .supported,
                                  rfcommChannel: 8, seenInScan: true)
        let encoded = try JSONEncoder().encode(current)
        let roundTrip = try JSONDecoder().decode(FoundDevice.self, from: encoded)
        try check(roundTrip == current, "Discovery evidence changed in the XPC JSON round trip")
        struct OriginalFoundDevice: Decodable { let address: String; let name: String; let paired: Bool }
        let original = try JSONDecoder().decode(OriginalFoundDevice.self, from: encoded)
        try check(original.address == peripheral && original.name == "SPP Adapter" && !original.paired,
                  "An original client could no longer read a new device record")
    }
}
