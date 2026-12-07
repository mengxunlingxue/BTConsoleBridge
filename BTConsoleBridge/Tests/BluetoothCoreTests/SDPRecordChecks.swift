import Foundation
import IOBluetooth
@testable import BluetoothCore
#if !SDP_STANDALONE
import XCTest
#endif

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private enum Evidence: Equatable { case channel(UInt8), absent, unknown }

private enum SDPChecks {
    static let serial = IOBluetoothSDPUUID(uuid16: 0x1101)!
    static let spp16 = Data([0x11, 0x01])
    static let spp32 = Data([0, 0, 0x11, 0x01])
    static let spp128 = Data([0, 0, 0x11, 0x01, 0, 0, 0x10, 0, 0x80, 0, 0, 0x80, 0x5f, 0x9b, 0x34, 0xfb])
    static let headset = Data([0x11, 0x1e])
    static let fileTransfer = Data([0x11, 0x06])

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message) }
    }

    static func value(_ object: NSObject) -> IOBluetoothSDPDataElement {
        IOBluetoothSDPDataElement(elementValue: object)!
    }

    static func unsigned(_ number: Int, size: Int) -> NSDictionary {
        ["DataElementType": 1, "DataElementSize": size, "DataElementValue": number]
    }

    static func record(classes: IOBluetoothSDPDataElement?, channel: UInt8? = nil,
                       profile: IOBluetoothSDPDataElement? = nil, other: IOBluetoothSDPDataElement? = nil) -> IOBluetoothSDPServiceRecord {
        var attributes: [NSNumber: IOBluetoothSDPDataElement] = [:]
        attributes[1] = classes
        if let channel {
            let protocols: NSArray = [[Data([0x01, 0x00])], [Data([0, 3]), unsigned(Int(channel), size: 1)]]
            attributes[4] = value(protocols)
        }
        attributes[9] = profile
        attributes[0x0200] = other
        // Build a local object with typed attributes. Never publish this record to the SDP server.
        return IOBluetoothSDPServiceRecord(serviceDictionary: attributes, device: nil)!
    }

    static func classes(_ data: Data...) -> IOBluetoothSDPDataElement { value(data as NSArray) }

    static func evidence(_ result: Result<UInt8?, ClassicBluetoothError>) -> Evidence {
        switch result {
        case .success(let channel?): return .channel(channel)
        case .success(nil): return .absent
        case .failure: return .unknown
        }
    }

    static func testRecords() throws {
        // Some SPP adapters expose a single 32-bit UUID element in ServiceClassIDList.
        let singleSerial = value(IOBluetoothSDPUUID(uuid32: 0x1101)!)
        let singlePnP = value(IOBluetoothSDPUUID(uuid32: 0x1200)!)
        let cable = record(classes: singleSerial, channel: 1)
        let cableClass = cable.getAttributeDataElement(1)
        try expect(cableClass?.getTypeDescriptor() == 3 && cableClass?.getUUIDValue()?.length == 4,
                   "Cable fixture must contain a scalar 32-bit UUID element")
        try expect(evidence(SPPServiceCatalog.read([cable, record(classes: singlePnP)])) == .channel(1),
                   "Missed channel 1 on the cable's single SerialPort service class")
        let unrelated = record(classes: singlePnP, channel: 9)
        try expect(evidence(SPPServiceCatalog.read([unrelated])) == .absent,
                   "Single PnP service class qualified as SerialPort")
        try expect(evidence(SPPServiceCatalog.read([record(classes: singleSerial), unrelated])) == .unknown,
                   "Single SerialPort class borrowed another record's channel")
        let numericClass = value(unsigned(0x1101, size: 2))
        try expect(evidence(SPPServiceCatalog.read([record(classes: numericClass, channel: 1)])) == .unknown,
                   "Unsigned service-class element was accepted as a UUID")

        for bytes in [spp16, spp32, spp128] {
            let serialRecord = record(classes: classes(bytes), channel: 7)
            try expect(evidence(SPPServiceCatalog.read([serialRecord])) == .channel(7),
                       "Did not normalize a \(bytes.count * 8)-bit Bluetooth SerialPort UUID")
        }

        // getArrayValue() returns [Any]. Both forms below have a SerialPort service class.
        // The older wrapped-element-only cast drops the direct UUID and returned a false negative.
        let direct = IOBluetoothSDPDataElement(type: 6, sizeDescriptor: 5, size: 3, value: [serial] as NSArray)!
        let flatRecord = record(classes: direct, channel: 13)
        let nodes = flatRecord.getAttributeDataElement(1)!.getArrayValue()!
        let oldClassList = nodes.compactMap { ($0 as? IOBluetoothSDPDataElement)?.getUUIDValue() }
        try expect(nodes.first is IOBluetoothSDPUUID && oldClassList.isEmpty, "Fixture does not reproduce previous class-list cast")
        var nativeChannel: UInt8 = 0
        try expect(flatRecord.getRFCOMMChannelID(&nativeChannel) == kIOReturnSuccess && nativeChannel == 13,
                   "Framework did not recognize the fixture's RFCOMM protocol descriptor")
        try expect(evidence(SPPServiceCatalog.read([flatRecord])) == .channel(13), "Ignored direct service-class UUID")

        let profiles = value([[spp128, unsigned(0x0102, size: 2)]] as NSArray)
        let profileOnly = record(classes: nil, channel: 30, profile: profiles)
        try expect(evidence(SPPServiceCatalog.read([profileOnly])) == .channel(30), "Lost standardized ProfileDescriptorList evidence")
        let malformedProfile = value([[spp16, "not a profile version"]] as NSArray)
        try expect(evidence(SPPServiceCatalog.read([record(classes: nil, channel: 7, profile: malformedProfile)])) == .unknown,
                   "Malformed profile descriptor counted as positive SPP evidence")
        let harmlessProfiles = value([[headset, unsigned(0x0107, size: 2)]] as NSArray)
        try expect(evidence(SPPServiceCatalog.read([record(classes: nil, channel: 2, profile: harmlessProfiles)])) == .absent,
                   "An unrelated profile descriptor qualified as SPP")

        let incidental = record(classes: classes(headset), channel: 8, other: classes(spp16))
        // matchesUUID16 can match an unrelated attribute. getRFCOMMChannelID only searches ProtocolDescriptorList.
        // Neither SDK method establishes that RFCOMM represents a serial console.
        var incidentalChannel: UInt8 = 0
        try expect(incidental.matchesUUID16(0x1101) && incidental.getRFCOMMChannelID(&incidentalChannel) == kIOReturnSuccess &&
                   incidentalChannel == 8, "Broad UUID lookup fixture did not match a non-serial service")
        let obex = record(classes: classes(fileTransfer), channel: 9)
        try expect(evidence(SPPServiceCatalog.read([incidental, obex], lookup: { incidental })) == .absent,
                   "Promoted a headset or OBEX service to SPP")
        try expect(evidence(SPPServiceCatalog.inspect(ScriptedDevice(records: [obex], lookup: incidental)).result) == .absent,
                   "The device-level lookup accepted another profile's RFCOMM channel")
        try expect(evidence(SPPServiceCatalog.inspect(ScriptedDevice(records: nil, lookup: profileOnly)).result) == .channel(30),
                   "Shared device-level lookup missed a valid channel")

        let vendorUUID = Data([0, 0, 0x11, 1] + Array(repeating: UInt8(0x49), count: 12))
        try expect(evidence(SPPServiceCatalog.read([record(classes: classes(vendorUUID), channel: 3)])) == .absent,
                   "UUID outside the Bluetooth Base UUID namespace aliased SerialPort")
        for invalidParameter: NSNumber in [NSNumber(value: true), NSNumber(value: -1), NSNumber(value: 257)] {
            let dictionary: [NSNumber: Any] = [1: [spp16], 4: [[Data([0, 3]), invalidParameter]]]
            try expect(evidence(SPPServiceCatalog.read([dictionary])) == .unknown,
                       "Invalid RFCOMM parameter was coerced to a valid channel")
        }
        let dictionary: [NSNumber: Any] = [1: [spp16], 4: [[Data([0, 3]), NSNumber(value: UInt8(19))]]]
        try expect(evidence(SPPServiceCatalog.read([dictionary])) == .channel(19),
                   "Foundation-backed protocol descriptor data did not yield a valid channel")
        let firstStack = value([[Data([1, 0])]] as NSArray)
        let alternateStack = value([[Data([1, 0])], [Data([0, 3]), unsigned(5, size: 1)]] as NSArray)
        let alternatives = IOBluetoothSDPDataElement(type: 7, sizeDescriptor: 5, size: 22,
                                                    value: [firstStack, alternateStack] as NSArray)!
        let alternate = IOBluetoothSDPServiceRecord(serviceDictionary: [NSNumber(value: 1): classes(spp16),
                                                                        NSNumber(value: 4): alternatives], device: nil)!
        try expect(evidence(SPPServiceCatalog.read([alternate])) == .channel(5),
                   "SPP's second protocol-stack alternative was ignored")
        try expect(evidence(SPPServiceCatalog.read(nil)) == .unknown, "Missing record inventory reported absence")
        try expect(evidence(SPPServiceCatalog.read([])) == .absent, "Empty completed record inventory reported a service")
        try expect(evidence(SPPServiceCatalog.read([record(classes: nil, channel: 3)])) == .unknown,
                   "RFCOMM endpoint without profile evidence changed from unknown")
        for channel: UInt8? in [nil, 0, 31] {
            let broken = record(classes: classes(spp16), channel: channel)
            try expect(evidence(SPPServiceCatalog.read([broken, obex])) == .unknown,
                       "Joined another record's RFCOMM channel to incomplete SPP evidence")
            try expect(evidence(SPPServiceCatalog.read([broken, obex, flatRecord])) == .channel(13),
                       "Malformed records masked a later valid record")
        }
        try expect(evidence(SPPServiceCatalog.read(nil, lookup: { profileOnly })) == .channel(30),
                   "Device-specific lookup could not recover a missing record list")
    }

    @MainActor
    static func testInspection() async throws {
        let serialRecord = record(classes: classes(spp16), channel: 11)
        let headsetRecord = record(classes: classes(headset), channel: 6)
        func wait(_ predicate: () -> Bool) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while !predicate() {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure("Inspection did not progress") }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        func exercise(full: IOReturn, initial: [Any]?, targeted: IOReturn?, after: [Any]?,
                      lookup: IOBluetoothSDPServiceRecord?, expected: Evidence) async throws {
            let device = ScriptedDevice(records: initial)
            var outcomes: [Evidence] = []
            let inspection = SPPInspection(device: device) { outcomes.append(evidence($0)) }
            inspection.begin()
            try await wait { device.targets.count == 1 }
            try expect(device.queries == [.complete], "Inspection did not begin with full service discovery")
            device.targets[0].sdpQueryComplete(device, status: full)
            if let targeted {
                try await wait { device.targets.count == 2 }
                try expect(outcomes.isEmpty && device.queries == [.complete, .targetedSerial],
                           "Inspection reported a result before a single targeted SPP query")
                device.records = after
                device.lookup = lookup
                // A completion from the preceding request cannot finish the in-progress targeted query.
                device.targets[0].sdpQueryComplete(device, status: kIOReturnSuccess)
                try expect(outcomes.isEmpty, "An obsolete full-query callback completed the targeted request")
                device.targets[1].sdpQueryComplete(device, status: targeted)
            }
            try await wait { !outcomes.isEmpty }
            try expect(outcomes == [expected] && device.queries.count == (targeted == nil ? 1 : 2),
                       "Unexpected inspection outcome \(outcomes), expected \(expected)")
            inspection.finish(.failure(.init(.cancelled, "test cleanup")))
            try expect(outcomes.count == 1, "A finished inspection completed twice")
        }
        try await exercise(full: kIOReturnSuccess, initial: [serialRecord], targeted: nil,
                           after: nil, lookup: nil, expected: .channel(11))
        try await exercise(full: kIOReturnError, initial: nil, targeted: kIOReturnSuccess,
                           after: nil, lookup: serialRecord, expected: .channel(11))
        try await exercise(full: kIOReturnSuccess, initial: [headsetRecord], targeted: kIOReturnSuccess,
                           after: [serialRecord], lookup: nil, expected: .channel(11))
        try await exercise(full: kIOReturnSuccess, initial: [headsetRecord], targeted: kIOReturnSuccess,
                           after: [], lookup: nil, expected: .absent)
        try await exercise(full: kIOReturnSuccess, initial: [record(classes: classes(spp16))], targeted: kIOReturnSuccess,
                           after: [], lookup: nil, expected: .unknown)
        try await exercise(full: kIOReturnError, initial: nil, targeted: kIOReturnError,
                           after: nil, lookup: nil, expected: .unknown)
        try await exercise(full: kIOReturnSuccess, initial: [headsetRecord], targeted: kIOReturnError,
                           after: nil, lookup: nil, expected: .unknown)
    }

    @MainActor
    static func testConnectionUsesInspectedChannel() async throws {
        let spp = record(classes: classes(spp128), channel: 23)
        let other = record(classes: classes(headset), channel: 4)
        func answer(_ device: ScriptedDevice, from offset: Int = 0, complete: [Any], targeted: [Any],
                    until finished: () -> Bool) async throws {
            var index = offset
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while !finished() {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure("Radio stub received no terminal result") }
                if index < device.targets.count {
                    let target = device.targets[index]
                    switch device.queries[index] {
                    case .complete: device.records = complete
                    case .targetedSerial: device.records = targeted
                    case .unexpected: throw Failure("Requested an unrelated service")
                    }
                    index += 1
                    target.sdpQueryComplete(device, status: kIOReturnSuccess)
                } else { try await Task.sleep(nanoseconds: 1_000_000) }
            }
        }
        func run(full: [Any], targeted: [Any], expected: UInt8?, expectTargeted: Bool) async throws {
            let device = ScriptedDevice(records: nil)
            var detected: Evidence?
            let manual = SPPInspection(device: device) { detected = evidence($0) }
            manual.begin()
            try await answer(device, complete: full, targeted: targeted) { detected != nil }

            let offset = device.queries.count
            device.records = nil
            var ended = false
            let link = ClassicConnection(received: { _ in }, closed: { _ in }, completion: { _ in ended = true })
            link.start(address: "00:11:22:33:44:55", poweredOn: true, resolveDevice: { _ in device })
            try await answer(device, from: offset, complete: full, targeted: targeted) { ended }
            let expectedQueries: [ScriptedDevice.Query] = expectTargeted ? [.complete, .targetedSerial] : [.complete]
            try expect(Array(device.queries.dropFirst(offset)) == expectedQueries, "Connection used a different discovery path")
            try expect(detected == (expected.map(Evidence.channel) ?? .absent) &&
                       device.openAttempts == (expected.map { [$0] } ?? []),
                       "RFCOMM open did not use the channel corroborated by manual inspection")
            link.close()
        }

        // This adapter supplies SPP only to the full query. A targeted-only connection would fail.
        let cable = record(classes: value(IOBluetoothSDPUUID(uuid32: 0x1101)!), channel: 1)
        try await run(full: [cable], targeted: [], expected: 1, expectTargeted: false)
        try await run(full: [other, spp], targeted: [other], expected: 23, expectTargeted: false)
        try await run(full: [other], targeted: [spp], expected: 23, expectTargeted: true)
        try await run(full: [other], targeted: [other], expected: nil, expectTargeted: true)
    }

    @MainActor
    static func testOpenCompletionRouting() throws {
        let device = ScriptedDevice(records: [record(classes: classes(spp16), channel: 1)])
        defer { device.makeChannel = nil }
        let failed = ScriptedChannel(peer: nil, id: 0)
        let foreign = ScriptedChannel(peer: ScriptedDevice(records: []), id: 1)
        let wrongID = ScriptedChannel(peer: device, id: 2)
        let valid = ScriptedChannel(peer: device, id: 1)
        var failures: [IOReturn?] = []
        var successes = 0
        func connect() throws -> ClassicConnection {
            let link = ClassicConnection(received: { _ in }, closed: { _ in }, completion: { outcome in
                switch outcome {
                case .success: successes += 1
                case .failure(let error): failures.append(error.status)
                }
            })
            link.start(address: device.addressString, poweredOn: true, resolveDevice: { _ in device })
            guard let query = device.targets.last else { throw Failure("No pending SDP query") }
            query.sdpQueryComplete(device, status: kIOReturnSuccess)
            return link
        }
        device.makeChannel = { _ in failed }
        let first = try connect()
        defer { first.close() }
        NativeChannelEvents.shared.rfcommChannelOpenComplete(foreign, status: kIOReturnError)
        try expect(failures.isEmpty && successes == 0, "Unregistered channel failed a pending open")
        NativeChannelEvents.shared.rfcommChannelOpenComplete(failed, status: kIOReturnNoDevice)
        try expect(failures == [kIOReturnNoDevice] && successes == 0, "Mapped channel lost its native open failure")

        var ignoredBeforeSuccess = false
        device.makeChannel = { events in
            events.rfcommChannelOpenComplete(failed, status: kIOReturnError)
            events.rfcommChannelOpenComplete(foreign, status: kIOReturnSuccess)
            events.rfcommChannelOpenComplete(wrongID, status: kIOReturnSuccess)
            ignoredBeforeSuccess = failures.count == 1 && successes == 0
            events.rfcommChannelOpenComplete(valid, status: kIOReturnSuccess)
            return valid
        }
        let second = try connect()
        defer { second.close() }
        try expect(ignoredBeforeSuccess && successes == 1 && failures == [kIOReturnNoDevice],
                   "Synchronous callback accepted the wrong channel or rejected the requested one")
    }

    @MainActor
    static func testOpenChannelLifetime() throws {
        let device = ScriptedDevice(records: [record(classes: classes(spp16), channel: 1)])
        let notification = ScriptedDisconnectNotification()
        device.disconnectNotification = notification
        weak var pending: ScriptedChannel?
        device.makeChannel = { _ in
            let channel = ScriptedChannel(peer: nil, id: 0)
            pending = channel
            return channel
        }
        var failures = 0
        let link = ClassicConnection(received: { _ in }, closed: { _ in }, completion: { outcome in
            if case .failure = outcome { failures += 1 }
        })
        try autoreleasepool {
            link.start(address: device.addressString, poweredOn: true, resolveDevice: { _ in device })
            guard let query = device.targets.last else { throw Failure("No pending SDP query") }
            query.sdpQueryComplete(device, status: kIOReturnSuccess)
        }
        try expect(pending != nil, "Pending channel did not survive its opening autorelease pool")
        autoreleasepool { link.deviceDisconnected(notification, device: device) }
        link.close()
        try expect(failures == 1 && notification.unregisterCount == 1 && pending == nil,
                   "Disconnect must release the channel and unregister exactly once")
    }
}

private final class ScriptedDisconnectNotification: IOBluetoothUserNotification {
    var unregisterCount = 0
    override func unregister() { unregisterCount += 1 }
}

private final class ScriptedChannel: IOBluetoothRFCOMMChannel {
    private let peer: IOBluetoothDevice?
    private let id: BluetoothRFCOMMChannelID
    init(peer: IOBluetoothDevice?, id: BluetoothRFCOMMChannelID) {
        self.peer = peer
        self.id = id
        super.init()
    }
    override func getDevice() -> IOBluetoothDevice! { peer }
    override func getID() -> BluetoothRFCOMMChannelID { id }
    override func getMTU() -> BluetoothRFCOMMMTU { 127 }
    override func setDelegate(_ delegate: Any!) -> IOReturn { kIOReturnSuccess }
    override func close() -> IOReturn { kIOReturnSuccess }
}

/// All methods used by the production inspection are overridden. No host controller, radio or system records are consulted.
private final class ScriptedDevice: IOBluetoothDevice {
    enum Query: Equatable { case complete, targetedSerial, unexpected }
    var records: [Any]?
    var lookup: IOBluetoothSDPServiceRecord?
    var queries: [Query] = []
    var targets: [DeviceRequestTarget] = []
    var openAttempts: [UInt8] = []
    var makeChannel: ((NativeChannelEvents) -> IOBluetoothRFCOMMChannel)?
    var disconnectNotification: IOBluetoothUserNotification?

    convenience init(records: [Any]?, lookup: IOBluetoothSDPServiceRecord? = nil) {
        self.init()
        self.records = records
        self.lookup = lookup
    }

    override func isConnected() -> Bool { true }
    override func isPaired() -> Bool { true }
    override var addressString: String! { "00-11-22-33-44-55" }
    override func getLastServicesUpdate() -> Date! { nil }
    override func register(forDisconnectNotification observer: Any!, selector: Selector!) -> IOBluetoothUserNotification! { disconnectNotification }
    override func openRFCOMMChannelAsync(_ outChannel: AutoreleasingUnsafeMutablePointer<IOBluetoothRFCOMMChannel?>!,
                                         withChannelID channelID: BluetoothRFCOMMChannelID, delegate: Any!) -> IOReturn {
        openAttempts.append(channelID)
        if let makeChannel, let events = delegate as? NativeChannelEvents {
            let channel = makeChannel(events)
            outChannel.pointee = channel
            return kIOReturnSuccess
        }
        // Stop at the real RFCOMM API boundary without creating or transmitting on any radio channel.
        return kIOReturnUnsupported
    }
    override var services: [Any]! { records }
    override func getServiceRecord(for uuid: IOBluetoothSDPUUID!) -> IOBluetoothSDPServiceRecord! {
        uuid?.isEqual(to: SDPChecks.serial) == true ? lookup : nil
    }
    override func performSDPQuery(_ target: Any!) -> IOReturn {
        queries.append(.complete)
        return capture(target)
    }
    override func performSDPQuery(_ target: Any!, uuids: [Any]!) -> IOReturn {
        let valid = uuids?.count == 1 && (uuids?.first as? IOBluetoothSDPUUID)?.isEqual(to: SDPChecks.serial) == true
        queries.append(valid ? .targetedSerial : .unexpected)
        return capture(target)
    }
    private func capture(_ target: Any?) -> IOReturn {
        guard let target = target as? DeviceRequestTarget else { return kIOReturnBadArgument }
        targets.append(target)
        return kIOReturnSuccess
    }
}

#if SDP_STANDALONE
@main private struct Runner {
    @MainActor static func main() async throws {
        try SDPChecks.testRecords()
        try await SDPChecks.testInspection()
        try await SDPChecks.testConnectionUsesInspectedChannel()
        try SDPChecks.testOpenCompletionRouting()
        try SDPChecks.testOpenChannelLifetime()
        print("PASS: SDP record forms, cross-profile exclusion, query fallback, stale callbacks, RFCOMM channel selection, open completion routing and disconnect lifetime")
    }
}
#else
final class BluetoothCoreTests: XCTestCase {
    func testSDPRecords() throws { try SDPChecks.testRecords() }
    func testInspectionFallback() async throws { try await SDPChecks.testInspection() }
    func testConnectionUsesInspectedChannel() async throws { try await SDPChecks.testConnectionUsesInspectedChannel() }
    func testOpenCompletionRouting() async throws { try await SDPChecks.testOpenCompletionRouting() }
    func testOpenChannelLifetime() async throws { try await SDPChecks.testOpenChannelLifetime() }
}
#endif
