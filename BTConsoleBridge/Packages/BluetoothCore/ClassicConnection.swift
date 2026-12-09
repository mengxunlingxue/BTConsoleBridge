import Foundation
import IOBluetooth

/// A single SDP/RFCOMM attempt. Keep the handle until close or failure.
/// A new attempt uses a new delegate, so late callbacks cannot revive an old session.
public final class ClassicConnection: NSObject {
    static let openStageTimeout = 20
    /// A cold connection may need ACL, full SDP, targeted SDP, and RFCOMM in sequence.
    public static let maximumOpenDuration = TimeInterval(4 * openStageTimeout)

    private enum State { case initial, connectingACL, querying, opening, open, closed }
    private struct Write {
        let data: NSData
        var offset = 0
        let completion: (ClassicBluetoothError?) -> Void
    }

    private var state: State = .initial
    private var device: IOBluetoothDevice?
    private var channel: IOBluetoothRFCOMMChannel?
    private var disconnectNotification: IOBluetoothUserNotification?
    private var timer: DispatchSourceTimer?
    private var pollTimer: DispatchSourceTimer?
    private var serviceInspection: SPPInspection?
    private var deadline: DispatchTime?
    private var timeoutReason = ""
    private var timeoutKind = ClassicBluetoothError.Kind.timeout
    private var received: ((Data) -> Void)?
    private var closed: ((ClassicBluetoothError?) -> Void)?
    private var completion: ((Result<ClassicConnection, ClassicBluetoothError>) -> Void)?
    private var writes: [Write] = []
    private var bufferedBytes = 0
    // Refcons remain distinct even if IOBluetooth reuses its channel object on reconnect.
    private static var nextWriteToken = 0
    private var activeToken: Int?
    private var activeLength = 0
    private var waitingForCapacity = false
    public private(set) var channelID: UInt8?

    init(received: @escaping (Data) -> Void, closed: @escaping (ClassicBluetoothError?) -> Void,
         completion: @escaping (Result<ClassicConnection, ClassicBluetoothError>) -> Void) {
        self.received = received
        self.closed = closed
        self.completion = completion
        super.init()
    }

    func start(address: String, poweredOn: Bool, resolveDevice: (String) -> IOBluetoothDevice? = bluetoothDevice(at:)) {
        guard state == .initial else { return }
        guard poweredOn else { finish(.init(.unavailable, "蓝牙控制器不可用")); return }
        guard let device = resolveDevice(address) else {
            finish(.init(.invalidInput, "无效的蓝牙设备地址")); return
        }
        guard device.isPaired() else {
            finish(.init(.authentication, "设备尚未配对，请在管理界面配对")); return
        }
        self.device = device
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in
            guard let self, let deadline = self.deadline, .now() >= deadline else { return }
            self.finish(.init(self.timeoutKind, self.timeoutReason))
        }
        self.timer = timer
        timer.activate()
        if device.isConnected() { queryServices(device); return }
        state = .connectingACL
        armTimeout(Self.openStageTimeout, "蓝牙底层连接超时")
        let target = DeviceRequestTarget.acquireACL(device: device, owner: self)
        let result = device.openConnection(target ?? DeviceRequestTarget.passive)
        if result != kIOReturnSuccess {
            target?.releaseSlot()
            if device.isConnected() { aclComplete(device, status: kIOReturnSuccess) }
            else { finish(.init(.channel, "蓝牙底层连接失败", status: result)) }
        } else if target == nil {
            poll { [weak self] in
                if device.isConnected() { self?.aclComplete(device, status: kIOReturnSuccess) }
            }
        }
    }

    func aclComplete(_ device: IOBluetoothDevice?, status: IOReturn) {
        guard let device, device === self.device, state == .connectingACL else { return }
        guard status == kIOReturnSuccess || device.isConnected() else {
            finish(.init(.channel, "蓝牙底层连接失败", status: status)); return
        }
        queryServices(device)
    }

    private func queryServices(_ device: IOBluetoothDevice) {
        stopPolling()
        state = .querying
        clearTimeout()
        let inspection = SPPInspection(device: device) { [weak self] result in
            guard let self, self.state == .querying else { return }
            self.serviceInspection = nil
            switch result {
            case .success(let channel?): self.openChannel(channel, on: device)
            case .success(nil): self.finish(.init(.service, "设备未公布标准 SPP 服务"))
            case .failure(let error): self.finish(error)
            }
        }
        serviceInspection = inspection
        inspection.beginServiceQuery()
    }

    private func poll(_ check: @escaping () -> Void) {
        stopPolling()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.setEventHandler(handler: check)
        source.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        pollTimer = source
        source.activate()
    }

    private func stopPolling() {
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func openChannel(_ id: BluetoothRFCOMMChannelID, on device: IOBluetoothDevice) {
        channelID = id
        state = .opening
        armTimeout(Self.openStageTimeout, "RFCOMM 连接超时", kind: .channelTimeout)
        let events = NativeChannelEvents.shared
        disconnectNotification = events.registerDisconnect(device, owner: self)
        let (result, opened) = events.open(device, channelID: id, owner: self)
        if state != .closed { channel = opened }
        if result != kIOReturnSuccess || opened == nil {
            finish(.init(.channel, "无法打开 RFCOMM 通道", status: result))
        }
    }

    func acceptsOpening(_ opened: IOBluetoothRFCOMMChannel) -> Bool {
        state == .opening && opened.getDevice() === device && opened.getID() == channelID
    }

    var finished: Bool { state == .closed }

    func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        onBluetoothMain { [weak self] in
            guard let self, notification === self.disconnectNotification, device === self.device else { return }
            self.finish(.init(.channel, "蓝牙底层连接已断开"))
        }
    }

    public func rfcommChannelOpenComplete(_ opened: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        onBluetoothMain { [weak self] in
            guard let self, let opened, self.state == .opening,
                  self.channel == nil || self.channel === opened else { return }
            self.channel = opened
            guard error == kIOReturnSuccess else {
                self.finish(.init(.channel, "RFCOMM 连接失败", status: error)); return
            }
            guard opened.getMTU() > 0 else { self.finish(.init(.channel, "RFCOMM MTU 无效")); return }
            self.state = .open
            self.clearTimeout()
            let ready = self.completion
            self.completion = nil
            ready?(.success(self))
        }
    }

    public func rfcommChannelClosed(_ sender: IOBluetoothRFCOMMChannel!) {
        onBluetoothMain { [weak self] in
            guard let self, let sender, self.channel === sender else { return }
            self.finish(.init(.channel, "RFCOMM 通道已关闭"))
        }
    }

    func accept(_ data: Data, from sender: IOBluetoothRFCOMMChannel) {
        guard state == .open, channel === sender else { return }
        received?(data)
    }

    public func send(_ data: Data, completion: @escaping (ClassicBluetoothError?) -> Void) {
        precondition(Thread.isMainThread)
        guard state == .open else { completion(.init(.channel, "RFCOMM 未连接")); return }
        guard !data.isEmpty else { completion(nil); return }
        guard data.count <= 256 * 1024 - bufferedBytes, writes.count < 256 else {
            completion(.init(.busy, "RFCOMM 发送缓冲区已满")); return
        }
        // Keep immutable, address-stable storage through the matching write-complete callback.
        writes.append(Write(data: data as NSData, completion: completion))
        bufferedBytes += data.count
        pump()
    }

    private func pump() {
        guard state == .open, let channel, activeToken == nil, let write = writes.first else { return }
        if waitingForCapacity || channel.isTransmissionPaused() {
            if deadline == nil { armTimeout(30, "等待 RFCOMM 发送流控超时") }
            return
        }
        let length = min(write.data.length - write.offset, Int(channel.getMTU()))
        guard length > 0 else { finish(.init(.channel, "RFCOMM MTU 无效")); return }
        Self.nextWriteToken = Self.nextWriteToken == Int.max ? 1 : Self.nextWriteToken + 1
        let token = Self.nextWriteToken
        activeToken = token
        activeLength = length
        armTimeout(30, "RFCOMM 发送确认超时")
        let bytes = UnsafeMutableRawPointer(mutating: write.data.bytes.advanced(by: write.offset))
        let result = channel.writeAsync(bytes, length: UInt16(length), refcon: UnsafeMutableRawPointer(bitPattern: token))
        if result == kIOReturnNoResources || result == kIOReturnBusy {
            // IOBluetooth documents that an immediate error means zero bytes were accepted.
            activeToken = nil
            waitingForCapacity = true
        } else if result != kIOReturnSuccess {
            finish(.init(.channel, "RFCOMM 写入失败", status: result))
        }
    }

    func capacityChanged(_ sender: IOBluetoothRFCOMMChannel?) {
        onBluetoothMain { [weak self] in
            guard let self, let sender, self.channel === sender else { return }
            self.waitingForCapacity = false
            self.pump()
        }
    }

    func written(sender: IOBluetoothRFCOMMChannel?, token: Int, error: IOReturn, byteCount: Int?) {
        onBluetoothMain { [weak self] in
            guard let self, let sender, self.state == .open, self.channel === sender,
                  self.activeToken == token, !self.writes.isEmpty else { return }
            guard error == kIOReturnSuccess, byteCount == nil || byteCount == self.activeLength else {
                self.finish(.init(.channel, "RFCOMM 写入未完整确认", status: error)); return
            }
            self.clearTimeout()
            self.activeToken = nil
            self.writes[0].offset += self.activeLength
            if self.writes[0].offset == self.writes[0].data.length {
                let completed = self.writes.removeFirst()
                self.bufferedBytes -= completed.data.length
                completed.completion(nil)
            }
            self.pump()
        }
    }

    private func armTimeout(_ seconds: Int, _ reason: String, kind: ClassicBluetoothError.Kind = .timeout) {
        let when = DispatchTime.now() + .seconds(seconds)
        deadline = when
        timeoutReason = reason
        timeoutKind = kind
        timer?.schedule(deadline: when)
    }

    private func clearTimeout() {
        deadline = nil
        timer?.schedule(deadline: .distantFuture)
    }

    public func close() {
        precondition(Thread.isMainThread)
        finish(nil)
    }

    private func finish(_ error: ClassicBluetoothError?) {
        guard state != .closed else { return }
        let wasOpen = state == .open
        state = .closed
        let failed = error ?? ClassicBluetoothError(.cancelled, "连接已关闭")
        serviceInspection?.finish(.failure(failed))
        serviceInspection = nil
        stopPolling()
        timer?.cancel()
        timer = nil
        deadline = nil
        disconnectNotification?.unregister()
        disconnectNotification = nil
        if let channel { NativeChannelEvents.shared.forget(channel) }
        _ = channel?.setDelegate(nil)
        _ = channel?.close()
        channel = nil
        device = nil
        activeToken = nil
        let abandoned = writes
        writes.removeAll()
        bufferedBytes = 0
        let connectResult = completion
        let closeResult = closed
        completion = nil
        closed = nil
        received = nil
        if wasOpen { closeResult?(error) } else { connectResult?(.failure(failed)) }
        for write in abandoned { write.completion(failed) }
    }

    deinit {
        pollTimer?.cancel()
        timer?.cancel()
        disconnectNotification?.unregister()
        if let channel { NativeChannelEvents.shared.forget(channel) }
        _ = channel?.setDelegate(nil)
        _ = channel?.close()
    }
}
