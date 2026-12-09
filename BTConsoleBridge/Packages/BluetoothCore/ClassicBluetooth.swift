import Foundation
import CoreBluetooth
import IOBluetooth

/// Public operations and all client callbacks run on the main thread of a process with a run loop.
public struct ClassicDevice: Codable, Equatable, Sendable {
    public let address: String
    public let name: String
    public let paired: Bool
    /// A positive observation from local SDP records. Missing records mean capability is unknown.
    public let cachedSPPChannel: UInt8?

    fileprivate init?(_ device: IOBluetoothDevice) {
        guard let address = device.addressString, !address.isEmpty else { return nil }
        self.address = address.replacingOccurrences(of: "-", with: ":").uppercased()
        name = device.name ?? self.address
        paired = device.isPaired()
        cachedSPPChannel = try? SPPServiceCatalog.inspect(device).result.get()
    }
}

public enum PairingChallenge: Equatable, Sendable {
    case pin
    case confirm(UInt32)
    case display(UInt32)
}

public struct ClassicBluetoothError: LocalizedError, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case authentication, unavailable, discovery, service, channel, timeout, cancelled, busy, invalidInput
        /// The RFCOMM open stage timed out. Other stages keep `.timeout`.
        case channelTimeout
    }

    public let kind: Kind
    public let message: String
    public let status: Int32?
    public var errorDescription: String? {
        guard let status else { return message }
        return "\(message) (\(String(format: "0x%08X", UInt32(bitPattern: status))))"
    }

    init(_ kind: Kind, _ message: String, status: IOReturn? = nil) {
        // Only these explicit HCI errors describe authentication/key failures.
        // Other IOReturn domains may reuse the same low byte.
        let authCodes = [kBluetoothHCIErrorAuthenticationFailure, kBluetoothHCIErrorKeyMissing]
        if let status, authCodes.contains(where: { IOReturn($0) == status }) {
            self.kind = .authentication
        } else {
            self.kind = kind
        }
        self.message = message
        self.status = status
    }
}

func onBluetoothMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
}

func bluetoothDevice(at address: String) -> IOBluetoothDevice? {
    let parts = address.replacingOccurrences(of: ":", with: "-").split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 6, parts.allSatisfy({ $0.utf8.count == 2 && UInt8($0, radix: 16) != nil }) else { return nil }
    return IOBluetoothDevice(addressString: parts.joined(separator: "-"))
}

public final class ClassicBluetooth: NSObject, IOBluetoothDeviceInquiryDelegate, IOBluetoothDevicePairDelegate {
    private var inquiry: IOBluetoothDeviceInquiry?
    private var foundDevice: ((ClassicDevice) -> Void)?
    private var scanDone: ((ClassicBluetoothError?) -> Void)?
    private var scanTimeout: DispatchWorkItem?
    private var inspection: SPPInspection?
    private var pairing: IOBluetoothDevicePair?
    private var pairingPrompt: ((PairingChallenge) -> Void)?
    private var pendingQuestion: PairingChallenge?
    private var pairingDone: ((ClassicBluetoothError?) -> Void)?
    private var pairingTimeout: DispatchWorkItem?
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [IOBluetoothUserNotification] = []
    private var connectionChanged: (() -> Void)?

    public override init() { super.init() }

    /// Reports, on the main thread, each Classic device connecting or disconnecting anywhere in the system,
    /// including a device that was just paired in System Settings. Needs prior Bluetooth authorization.
    public func observeConnections(_ changed: @escaping () -> Void) -> Bool {
        precondition(Thread.isMainThread)
        guard CBManager.authorization == .allowedAlways else { return false }
        if connectNotification == nil {
            connectNotification = IOBluetoothDevice.register(forConnectNotifications: self,
                                                             selector: #selector(deviceConnected(_:device:)))
        }
        guard connectNotification != nil else { return false }
        connectionChanged = changed
        return true
    }

    public func stopObservingConnections() {
        precondition(Thread.isMainThread)
        connectNotification?.unregister()
        connectNotification = nil
        for notification in disconnectNotifications { notification.unregister() }
        disconnectNotifications.removeAll()
        connectionChanged = nil
    }

    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        onBluetoothMain { [weak self] in
            guard let self, self.connectNotification === notification else { return }
            if let watch = device.register(forDisconnectNotification: self, selector: #selector(self.deviceDisconnected(_:device:))) {
                self.disconnectNotifications.append(watch)
            }
            self.connectionChanged?()
        }
    }

    @objc private func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        onBluetoothMain { [weak self] in
            guard let self, let index = self.disconnectNotifications.firstIndex(where: { $0 === notification }) else { return }
            self.disconnectNotifications.remove(at: index)
            notification.unregister()
            self.connectionChanged?()
        }
    }

    public var poweredOn: Bool {
        precondition(Thread.isMainThread)
        // IOBluetooth can block the caller while a system permission prompt is unanswered.
        guard CBManager.authorization == .allowedAlways else { return false }
        return IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
    }

    public func pairedDevices() -> [ClassicDevice] {
        precondition(Thread.isMainThread)
        guard CBManager.authorization == .allowedAlways else { return [] }
        let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        return devices.compactMap(ClassicDevice.init)
    }

    public func scan(found: @escaping (ClassicDevice) -> Void, completion: @escaping (ClassicBluetoothError?) -> Void) {
        precondition(Thread.isMainThread)
        guard inquiry == nil else { completion(.init(.busy, "设备扫描正在进行")); return }
        guard inspection == nil else { completion(.init(.busy, "正在检查设备 SPP 服务")); return }
        guard poweredOn, let inquiry = IOBluetoothDeviceInquiry(delegate: self) else {
            completion(.init(.unavailable, "蓝牙控制器不可用")); return
        }
        self.inquiry = inquiry
        foundDevice = found
        scanDone = completion
        inquiry.searchType = kIOBluetoothDeviceSearchClassic.rawValue
        inquiry.inquiryLength = 8
        inquiry.updateNewDeviceNames = true
        let timeout = DispatchWorkItem { [weak self, weak inquiry] in
            guard let self, let inquiry, self.inquiry === inquiry else { return }
            self.finishScan(.init(.timeout, "蓝牙设备扫描超时"), stop: true)
        }
        scanTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 35, execute: timeout)
        let result = inquiry.start()
        if result != kIOReturnSuccess { finishScan(.init(.discovery, "无法启动扫描", status: result), stop: false) }
    }

    public func stopScan() {
        precondition(Thread.isMainThread)
        if inspection?.waitingForInquiry == true { return }
        finishScan(.init(.cancelled, "扫描已取消"), stop: true)
    }

    private func finishScan(_ error: ClassicBluetoothError?, stop: Bool) {
        let current = inquiry
        inquiry = nil
        current?.delegate = nil
        scanTimeout?.cancel()
        scanTimeout = nil
        let completion = scanDone
        scanDone = nil
        foundDevice = nil
        if stop { _ = current?.stop() }
        completion?(error)
    }

    public func deviceInquiryDeviceFound(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!) {
        onBluetoothMain { [weak self] in
            guard let self, let sender, self.inquiry === sender, let device, let info = ClassicDevice(device) else { return }
            self.foundDevice?(info)
        }
    }

    public func deviceInquiryDeviceNameUpdated(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!, devicesRemaining: UInt32) {
        deviceInquiryDeviceFound(sender, device: device)
    }

    public func deviceInquiryComplete(_ sender: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool) {
        onBluetoothMain { [weak self] in
            guard let self, let sender, self.inquiry === sender else { return }
            let failure = error == kIOReturnSuccess ? nil : ClassicBluetoothError(.discovery, "扫描失败", status: error)
            let pending = self.inspection
            self.finishScan(failure, stop: false)
            // Start after leaving the framework's inquiry delegate call.
            if let pending { DispatchQueue.main.async { [weak pending] in pending?.begin() } }
        }
    }

    /// A successful nil result requires a completed full SDP query and readable records.
    /// This action does not pair a device, open an RFCOMM channel, or write serial data.
    public func inspectSPP(address: String, onDiagnostics: ((String) -> Void)? = nil, completion: @escaping (Result<UInt8?, ClassicBluetoothError>) -> Void) {
        precondition(Thread.isMainThread)
        guard inspection == nil, pairing == nil else { completion(.failure(.init(.busy, "正在检查设备或配对"))); return }
        guard poweredOn else { completion(.failure(.init(.unavailable, "蓝牙控制器不可用"))); return }
        guard let device = bluetoothDevice(at: address) else {
            completion(.failure(.init(.invalidInput, "无效的蓝牙设备地址"))); return
        }
        let pending = SPPInspection(device: device, onDiagnostics: onDiagnostics) { [weak self] result in
            self?.inspection = nil
            completion(result)
        }
        inspection = pending
        guard let inquiry else { pending.begin(); return }
        let status = inquiry.stop()
        guard self.inquiry === inquiry else { return } // Completion may be synchronous.
        if status == kIOReturnNotPermitted {
            // The SDK documents this result when the inquiry is already stopped.
            finishScan(nil, stop: false)
            DispatchQueue.main.async { [weak pending] in pending?.begin() }
        } else if status != kIOReturnSuccess {
            pending.finish(.failure(.init(.discovery, "无法停止设备扫描", status: status)))
        }
    }

    public func cancelSPPInspection() {
        precondition(Thread.isMainThread)
        inspection?.finish(.failure(.init(.cancelled, "SPP 服务检查已取消")))
    }

    /// Only called as a result of a user's explicit pairing action.
    public func pair(address: String, challenge: @escaping (PairingChallenge) -> Void, completion: @escaping (ClassicBluetoothError?) -> Void) {
        precondition(Thread.isMainThread)
        guard pairing == nil else { completion(.init(.busy, "另一个配对操作正在进行")); return }
        guard inspection == nil else { completion(.init(.busy, "正在检查设备 SPP 服务")); return }
        guard poweredOn else { completion(.init(.unavailable, "蓝牙控制器不可用")); return }
        guard let device = bluetoothDevice(at: address), let pairing = IOBluetoothDevicePair(device: device) else {
            completion(.init(.invalidInput, "无效的蓝牙设备地址")); return
        }
        self.pairing = pairing
        pairingPrompt = challenge
        pairingDone = completion
        pairing.delegate = self
        let timeout = DispatchWorkItem { [weak self, weak pairing] in
            guard let self, let pairing, self.pairing === pairing else { return }
            self.finishPairing(.init(.timeout, "蓝牙配对超时"), stop: true)
        }
        pairingTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 75, execute: timeout)
        let result = pairing.start()
        if result != kIOReturnSuccess {
            finishPairing(.init(.channel, "无法启动配对", status: result), stop: false)
        }
    }

    public func answerPIN(_ pin: String) {
        precondition(Thread.isMainThread)
        guard pendingQuestion == .pin, let pairing else { return }
        let bytes = Array(pin.utf8)
        guard (1...16).contains(bytes.count) else {
            finishPairing(.init(.invalidInput, "PIN 长度应为 1 到 16 字节"), stop: true)
            return
        }
        var code = BluetoothPINCode()
        _ = withUnsafeMutableBytes(of: &code) { bytes.copyBytes(to: $0) }
        pendingQuestion = nil
        pairing.replyPINCode(bytes.count, pinCode: &code)
    }

    public func answerConfirmation(_ accepted: Bool) {
        precondition(Thread.isMainThread)
        guard case .confirm? = pendingQuestion else { return }
        pendingQuestion = nil
        pairing?.replyUserConfirmation(accepted)
    }

    public func cancelPairing() {
        precondition(Thread.isMainThread)
        finishPairing(.init(.cancelled, "配对已取消"), stop: true)
    }

    private func finishPairing(_ error: ClassicBluetoothError?, stop: Bool) {
        let current = pairing
        pairing = nil
        current?.delegate = nil
        if stop { current?.stop() }
        pairingTimeout?.cancel()
        pairingTimeout = nil
        pendingQuestion = nil
        pairingPrompt = nil
        let completion = pairingDone
        pairingDone = nil
        completion?(error)
    }

    private func showQuestion(_ question: PairingChallenge, from sender: Any?) {
        onBluetoothMain { [weak self] in
            guard let self, let sender = sender as? IOBluetoothDevicePair, self.pairing === sender else { return }
            self.pendingQuestion = question
            self.pairingPrompt?(question)
        }
    }

    public func devicePairingPINCodeRequest(_ sender: Any!) { showQuestion(.pin, from: sender) }

    public func devicePairingUserConfirmationRequest(_ sender: Any!, numericValue: BluetoothNumericValue) {
        showQuestion(.confirm(numericValue), from: sender)
    }

    public func devicePairingUserPasskeyNotification(_ sender: Any!, passkey: BluetoothPasskey) {
        showQuestion(.display(passkey), from: sender)
    }

    public func devicePairingFinished(_ sender: Any!, error: IOReturn) {
        onBluetoothMain { [weak self] in
            guard let self, let sender = sender as? IOBluetoothDevicePair, self.pairing === sender else { return }
            let failure = error == kIOReturnSuccess ? nil : ClassicBluetoothError(.channel, "配对失败", status: error)
            self.finishPairing(failure, stop: false)
        }
    }

    @discardableResult
    public func connect(address: String, received: @escaping (Data) -> Void, closed: @escaping (ClassicBluetoothError?) -> Void,
                        completion: @escaping (Result<ClassicConnection, ClassicBluetoothError>) -> Void) -> ClassicConnection {
        precondition(Thread.isMainThread)
        let connection = ClassicConnection(received: received, closed: closed, completion: completion)
        DispatchQueue.main.async {
            connection.start(address: address, poweredOn: self.poweredOn)
        }
        return connection
    }

    deinit {
        inquiry?.delegate = nil
        _ = inquiry?.stop()
        pairing?.delegate = nil
        pairing?.stop()
        scanTimeout?.cancel()
        pairingTimeout?.cancel()
    }
}
