import Foundation
import IOBluetooth

/// Each channel must be advertised by the same record that declares the Serial Port class
/// or profile. Apple's UUID index also matches UUIDs in unrelated attributes.
enum SPPServiceCatalog {
    static let serialPort = IOBluetoothSDPUUID(uuid16: 0x1101)!
    private static let baseTail = Data([0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB])

    struct Inspection {
        let result: Result<UInt8?, ClassicBluetoothError>
        let summary: String
    }

    static func inspect(_ device: IOBluetoothDevice) -> Inspection {
        inspect(device.services, lookup: { device.getServiceRecord(for: serialPort) })
    }

    static func read(_ records: [Any]?, lookup: () -> IOBluetoothSDPServiceRecord? = { nil }) -> Result<UInt8?, ClassicBluetoothError> {
        inspect(records, lookup: lookup).result
    }

    private static func inspect(_ records: [Any]?, lookup: () -> IOBluetoothSDPServiceRecord?) -> Inspection {
        let items = records ?? []
        var unreadable = 0
        var missingIdentity = 0
        var missingChannel = 0
        var selected: UInt8?
        var samples: [String] = []
        func examine(_ item: Any) {
            let fields: [AnyHashable: Any]?
            let native = item as? IOBluetoothSDPServiceRecord
            if let native { fields = native.attributes }
            else { fields = item as? [AnyHashable: Any] }
            guard fields != nil || native != nil else { unreadable += 1; return }
            func attribute(_ id: BluetoothSDPServiceAttributeID) -> Any? {
                fields?[NSNumber(value: id)] ?? native?.getAttributeDataElement(id)
            }
            let classAttribute = attribute(0x0001)
            let classValues = serviceClasses(classAttribute)
            let classes = classValues ?? []
            let classIDs = classes.compactMap(uuid)
            let profileAttribute = attribute(0x0009)
            let profileSequence = sequence(profileAttribute)
            let profiles = profileSequence ?? []
            let profileIDs = profiles.compactMap { value -> Data? in
                guard let descriptor = sequence(value), descriptor.count == 2,
                      let version = unsigned(descriptor[1]), version <= UInt16.max else { return nil }
                return uuid(descriptor[0])
            }
            let protocols = attribute(0x0004)
            let descriptors = rfcommDescriptors(protocols)
            var channels = descriptors.compactMap { $0.count >= 2 ? unsigned($0[1]) : nil }
            let isSPP = (classIDs + profileIDs).contains(where: { shortValue($0) == 0x1101 })
            if isSPP {
                // Some SDK records expose a native channel but omit the decoded protocol list.
                // Never let an 8-bit accessor truncate a visible invalid or oversized parameter.
                if descriptors.isEmpty, let native,
                   protocols == nil || protocols is IOBluetoothSDPDataElement {
                    var channel: BluetoothRFCOMMChannelID = 0
                    if native.getRFCOMMChannelID(&channel) == kIOReturnSuccess { channels.append(UInt64(channel)) }
                }
                if let value = channels.first(where: { (1...30).contains($0) }) { selected = selected ?? UInt8(value) }
                else { missingChannel += 1 }
            } else if (classIDs.isEmpty && profileIDs.isEmpty) || classIDs.count != classes.count || profileIDs.count != profiles.count
                       || (classAttribute != nil && classValues == nil) || (profileAttribute != nil && profileSequence == nil) {
                missingIdentity += 1
            }
            if samples.count < 3 {
                let classes = classIDs.prefix(2).map(display).joined(separator: "/")
                let profiles = profileIDs.prefix(2).map(display).joined(separator: "/")
                let ports = channels.prefix(2).map(String.init).joined(separator: "/")
                samples.append("类 \(classes.isEmpty ? "—" : classes)，配置 \(profiles.isEmpty ? "—" : profiles)，RFCOMM \(ports.isEmpty ? "—" : ports)")
            }
        }
        items.forEach(examine)
        var indexStatus = "无需查找"
        if selected == nil {
            let indexed = lookup()
            indexStatus = indexed == nil ? "未命中" : "命中"
            if let indexed, !items.contains(where: { ($0 as? IOBluetoothSDPServiceRecord) === indexed }) { examine(indexed) }
        }
        let count = records.map { String($0.count) } ?? "不可读"
        let details = samples.isEmpty ? "" : "；" + samples.joined(separator: "；")
        let summary = "记录 \(count)，UUID 索引\(indexStatus)，无法读取 \(unreadable)，身份不全 \(missingIdentity)，SPP 缺有效通道 \(missingChannel)\(details)"
        let result: Result<UInt8?, ClassicBluetoothError>
        if let selected { result = .success(selected) }
        else if missingChannel > 0 { result = .failure(.init(.service, "已声明标准 SPP，但其记录未给出 1–30 的有效 RFCOMM 通道")) }
        else if records == nil { result = .failure(.init(.service, "系统未提供可读取的 SDP 服务目录")) }
        else if unreadable > 0 || missingIdentity > 0 { result = .failure(.init(.service, "部分 SDP 记录缺少可识别的服务类或配置描述")) }
        else { result = .success(nil) }
        return Inspection(result: result, summary: summary)
    }

    private static func serviceClasses(_ node: Any?) -> [Any]? {
        // IOBluetooth can expose a one-class ServiceClassIDList as a single UUID element.
        if let element = node as? IOBluetoothSDPDataElement, element.getTypeDescriptor() == 3 {
            return [element]
        }
        return sequence(node)
    }

    private static func sequence(_ node: Any?) -> [Any]? {
        if let element = node as? IOBluetoothSDPDataElement {
            guard element.getTypeDescriptor() == 6 || element.getTypeDescriptor() == 7 else { return nil }
            return element.getArrayValue()
        }
        return node as? [Any]
    }

    /// Foundation-backed sequences may contain UUID/NSData values directly or wrapped elements.
    /// The short (16/32-bit) encodings are aliases for the Bluetooth Base UUID.
    private static func uuid(_ node: Any) -> Data? {
        let data: Data?
        if let element = node as? IOBluetoothSDPDataElement {
            guard element.getTypeDescriptor() == 3 else { return nil }
            data = element.getUUIDValue().map { Data(referencing: $0) }
        } else { data = node as? Data }
        guard let data else { return nil }
        switch data.count {
        case 2: return Data([0, 0]) + data + baseTail
        case 4: return data + baseTail
        case 16: return data
        default: return nil
        }
    }

    private static func shortValue(_ bytes: Data) -> UInt32? {
        guard bytes.suffix(12) == baseTail else { return nil }
        return bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func display(_ bytes: Data) -> String {
        if let short = shortValue(bytes) { return String(format: "0x%04X", short) }
        return bytes.map { String(format: "%02X", $0) }.joined()
    }

    private static func unsigned(_ node: Any) -> UInt64? {
        let number: NSNumber?
        if let element = node as? IOBluetoothSDPDataElement {
            guard element.getTypeDescriptor() == 1 else { return nil }
            number = element.getNumberValue()
        } else { number = node as? NSNumber }
        guard let number, CFGetTypeID(number) != CFBooleanGetTypeID(),
              ["c","C","s","S","i","I","l","L","q","Q"].contains(String(cString: number.objCType)),
              number.compare(0) != .orderedAscending else { return nil }
        return number.uint64Value
    }

    private static func rfcommDescriptors(_ value: Any?) -> [[Any]] {
        guard let entries = sequence(value) else { return [] }
        let stacks: [[Any]]
        if let element = value as? IOBluetoothSDPDataElement, element.getTypeDescriptor() == 7 {
            // A ProtocolDescriptorList alternative holds several complete stacks.
            stacks = entries.compactMap(sequence)
        } else { stacks = [entries] }
        return stacks.flatMap { stack in
            stack.compactMap { item in
                guard let descriptor = sequence(item), let head = descriptor.first,
                      let protocolID = uuid(head), shortValue(protocolID) == 0x0003 else { return nil }
                return descriptor
            }
        }
    }
}
