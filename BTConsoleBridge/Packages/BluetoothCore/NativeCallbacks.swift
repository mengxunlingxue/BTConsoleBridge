import Foundation
import IOBluetooth

/// IOBluetooth may deliver a completion to an unretained Objective-C target after a timeout.
/// Retain only a small relay; the cancelled bridge and its buffered bytes are never retained.
/// If the framework drops a completion, later attempts poll the public device state.
protocol DeviceRequestObserver: AnyObject {
    func aclComplete(_ device: IOBluetoothDevice?, status: IOReturn)
}

protocol SDPRequestObserver: DeviceRequestObserver {
    func sdpQueryComplete(_ sender: IOBluetoothDevice!, status: IOReturn)
}

extension ClassicConnection: DeviceRequestObserver {}

final class DeviceRequestTarget: NSObject {
    private static var outstanding: [String: DeviceRequestTarget] = [:]
    private static var inspectionTargets: Set<DeviceRequestTarget> = []
    static let passive = DeviceRequestTarget(key: "", owner: nil)
    private let key: String
    private weak var owner: DeviceRequestObserver?

    private init(key: String, owner: DeviceRequestObserver?) {
        self.key = key
        self.owner = owner
    }

    static func acquireACL(device: IOBluetoothDevice, owner: DeviceRequestObserver) -> DeviceRequestTarget? {
        let key = device.addressString ?? ""
        guard outstanding[key] == nil, outstanding.count < 128 else { return nil }
        let target = DeviceRequestTarget(key: key, owner: owner)
        outstanding[key] = target
        return target
    }

    /// A fresh target distinguishes a late response from the user's next full SDP inspection.
    /// Missing callbacks can retain bounded relays, never the inspection or its callback.
    static func acquireForInspection(owner: DeviceRequestObserver) -> DeviceRequestTarget? {
        guard inspectionTargets.count < 128 else { return nil }
        let target = DeviceRequestTarget(key: "", owner: owner)
        inspectionTargets.insert(target)
        return target
    }

    func ignoreLateCompletion() { owner = nil }

    func releaseSlot() {
        owner = nil
        if Self.outstanding[key] === self { Self.outstanding.removeValue(forKey: key) }
        Self.inspectionTargets.remove(self)
    }

    @objc func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        onBluetoothMain {
            let recipient = self.owner
            self.releaseSlot()
            (recipient as? SDPRequestObserver)?.sdpQueryComplete(device, status: status)
        }
    }

    @objc func connectionComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        onBluetoothMain {
            let recipient = self.owner
            self.releaseSlot()
            recipient?.aclComplete(device, status: status)
        }
    }
}

/// The framework may dispatch RFCOMM events after removing a delegate. Use one process-lifetime
/// receiver and weak, per-channel routing. Old native channels cannot keep bridge sessions alive.
final class NativeChannelEvents: NSObject, IOBluetoothRFCOMMChannelDelegate {
    static let shared = NativeChannelEvents()
    private let owners = NSMapTable<IOBluetoothRFCOMMChannel, ClassicConnection>(keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .weakMemory)
    private let subscriptions = NSMapTable<IOBluetoothUserNotification, ClassicConnection>(keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .weakMemory)
    private weak var opening: ClassicConnection?

    func registerDisconnect(_ device: IOBluetoothDevice, owner: ClassicConnection) -> IOBluetoothUserNotification? {
        let notification = device.register(forDisconnectNotification: self, selector: #selector(disconnected(_:device:)))
        if let notification { subscriptions.setObject(owner, forKey: notification) }
        return notification
    }

    @objc private func disconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        onBluetoothMain { self.subscriptions.object(forKey: notification)?.deviceDisconnected(notification, device: device) }
    }

    func open(_ device: IOBluetoothDevice, channelID: UInt8, owner: ClassicConnection) -> (IOReturn, IOBluetoothRFCOMMChannel?) {
        opening = owner
        defer { opening = nil }
        var channel: IOBluetoothRFCOMMChannel?
        let status = device.openRFCOMMChannelAsync(&channel, withChannelID: channelID, delegate: self)
        // Swift imports the out parameter as autoreleasing. Keep the resulting ARC reference
        // alive through disconnect and close, including when the framework drops its references.
        if status == kIOReturnSuccess, let channel, !owner.finished {
            owners.setObject(owner, forKey: channel)
        }
        return (status, channel)
    }

    func forget(_ channel: IOBluetoothRFCOMMChannel) { owners.removeObject(forKey: channel) }

    func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        guard let channel else { return }
        onBluetoothMain {
            // A failed channel can lose its device and ID before the callback. The returned
            // channel object still identifies the request, even while another open is in progress.
            if status != kIOReturnSuccess, let owner = self.owners.object(forKey: channel) {
                owner.rfcommChannelOpenComplete(channel, status: status)
                return
            }
            // A successful open can call back synchronously before the out parameter is populated.
            let synchronous = self.opening.flatMap { $0.acceptsOpening(channel) ? $0 : nil }
            guard let owner = synchronous ?? self.owners.object(forKey: channel), owner.acceptsOpening(channel) else { return }
            self.owners.setObject(owner, forKey: channel)
            owner.rfcommChannelOpenComplete(channel, status: status)
        }
    }

    func rfcommChannelData(_ channel: IOBluetoothRFCOMMChannel!, data pointer: UnsafeMutableRawPointer!, length: Int) {
        guard let channel, let pointer, length > 0 else { return }
        let data = Data(bytes: pointer, count: length)
        onBluetoothMain { self.owners.object(forKey: channel)?.accept(data, from: channel) }
    }

    func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel!) {
        guard let channel else { return }
        onBluetoothMain { self.owners.object(forKey: channel)?.rfcommChannelClosed(channel) }
    }

    func rfcommChannelFlowControlChanged(_ channel: IOBluetoothRFCOMMChannel!) { capacity(channel) }
    func rfcommChannelQueueSpaceAvailable(_ channel: IOBluetoothRFCOMMChannel!) { capacity(channel) }

    private func capacity(_ channel: IOBluetoothRFCOMMChannel?) {
        guard let channel else { return }
        onBluetoothMain { self.owners.object(forKey: channel)?.capacityChanged(channel) }
    }

    func rfcommChannelWriteComplete(_ channel: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status: IOReturn) {
        completed(channel, token: Int(bitPattern: refcon), status: status, count: nil)
    }
    func rfcommChannelWriteComplete(_ channel: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status: IOReturn, bytesWritten length: Int) {
        completed(channel, token: Int(bitPattern: refcon), status: status, count: length)
    }
    private func completed(_ channel: IOBluetoothRFCOMMChannel?, token: Int, status: IOReturn, count: Int?) {
        guard let channel else { return }
        onBluetoothMain { self.owners.object(forKey: channel)?.written(sender: channel, token: token, error: status, byteCount: count) }
    }
}
