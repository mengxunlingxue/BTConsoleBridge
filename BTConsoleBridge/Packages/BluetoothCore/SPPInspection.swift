import Foundation
import IOBluetooth

final class SPPInspection: SDPRequestObserver {
    typealias Outcome = Result<UInt8?, ClassicBluetoothError>
    private enum Stage { case waitingForInquiry, openingACL, fullSDP, targetedSDP, finished }
    private var stage: Stage = .waitingForInquiry
    private let device: IOBluetoothDevice
    private var timeout: DispatchWorkItem?
    private var pollTimer: DispatchSourceTimer?
    private var done: ((Outcome) -> Void)?
    private let onDiagnostics: ((String) -> Void)?
    private var fullResult: Outcome?
    // At most three relays: ACL, full SDP and targeted SDP. An unanswered native request
    // also keeps its own (owner-less after timeout) relay alive in DeviceRequestTarget.
    private var relays: [DeviceRequestTarget] = []

    init(device: IOBluetoothDevice, onDiagnostics: ((String) -> Void)? = nil, done: @escaping (Outcome) -> Void) {
        self.device = device
        self.onDiagnostics = onDiagnostics
        self.done = done
        armTimeout(10, message: "等待蓝牙扫描停止超时")
    }

    var waitingForInquiry: Bool { stage == .waitingForInquiry }

    func begin() {
        guard stage == .waitingForInquiry else { return }
        if device.isConnected() { discover(targeted: false); return }
        let target = acquireRelay()
        stage = .openingACL
        armTimeout(ClassicConnection.openStageTimeout, message: "连接设备以查询 SDP 服务超时")
        let status = device.openConnection(target ?? DeviceRequestTarget.passive)
        guard stage == .openingACL else { return }
        if status != kIOReturnSuccess {
            target?.releaseSlot()
            aclComplete(device, status: status)
        } else if target == nil {
            poll { [weak self] in
                guard let self, self.stage == .openingACL, self.device.isConnected() else { return }
                self.aclComplete(self.device, status: kIOReturnSuccess)
            }
        }
    }

    private func acquireRelay() -> DeviceRequestTarget? {
        guard let relay = DeviceRequestTarget.acquireForInspection(owner: self) else { return nil }
        relays.append(relay)
        return relay
    }

    func aclComplete(_ sender: IOBluetoothDevice?, status: IOReturn) {
        guard stage == .openingACL, sender === device else { return }
        guard status == kIOReturnSuccess || device.isConnected() else {
            finish(.failure(.init(.service, "无法连接设备以查询 SDP 服务", status: status))); return
        }
        discover(targeted: false)
    }

    /// A bridge connection has already completed its own ACL negotiation.
    func beginServiceQuery() {
        guard stage == .waitingForInquiry else { return }
        discover(targeted: false)
    }

    private func discover(targeted: Bool) {
        pollTimer?.cancel()
        let target = acquireRelay()
        let expected: Stage = targeted ? .targetedSDP : .fullSDP
        stage = expected
        var observedDate = device.getLastServicesUpdate()
        armTimeout(ClassicConnection.openStageTimeout, message: "\(queryName)超时")
        let status = targeted ? device.performSDPQuery(target, uuids: [SPPServiceCatalog.serialPort]) : device.performSDPQuery(target)
        guard stage == expected else { return }
        if status != kIOReturnSuccess {
            target?.releaseSlot()
            record(.failure(.init(.service, "\(queryName)启动失败", status: status)), summary: nil)
            return
        }
        // A missing native callback can leave its small relay outstanding. Even when every
        // slot is occupied the SDK accepts a nil SDP target and updates this device's cache.
        // A timestamp change is positive evidence only: it cannot prove which query finished.
        poll { [weak self] in
            guard let self, self.stage == expected,
                  let update = self.device.getLastServicesUpdate(), update != observedDate else { return }
            observedDate = update
            let catalog = SPPServiceCatalog.inspect(self.device)
            if case .success(_?) = catalog.result {
                self.record(catalog.result, summary: "设备服务目录已刷新；" + catalog.summary)
            }
        }
    }

    private func poll(_ check: @escaping () -> Void) {
        pollTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler(handler: check)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        pollTimer = timer
        timer.activate()
    }

    private var queryName: String { stage == .fullSDP ? "完整 SDP 查询" : "0x1101 定向 SDP 查询" }

    func sdpQueryComplete(_ sender: IOBluetoothDevice!, status: IOReturn) {
        guard stage == .fullSDP || stage == .targetedSDP, sender === device else { return }
        guard status == kIOReturnSuccess else {
            record(.failure(.init(.service, "\(queryName)失败", status: status)), summary: nil); return
        }
        let catalog = SPPServiceCatalog.inspect(device)
        record(catalog.result, summary: catalog.summary)
    }

    private func record(_ result: Outcome, summary: String?) {
        let phase = queryName
        if let summary { onDiagnostics?("\(phase)：\(summary)") }
        else if case .failure(let error) = result { onDiagnostics?(error.localizedDescription) }
        guard stage == .fullSDP || stage == .targetedSDP else { return }
        if case .success(let channel?) = result { finish(.success(channel)); return }
        if stage == .fullSDP {
            fullResult = result
            discover(targeted: true)
        } else if case .failure(let error) = result {
            let reason = summary == nil ? error.message : "\(phase)：\(error.message)"
            finish(.failure(.init(error.kind, reason, status: error.status)))
        } else if case .failure(let firstError) = fullResult {
            finish(.failure(.init(firstError.kind, "\(firstError.message)；定向查询未确认标准 SPP", status: firstError.status)))
        } else {
            finish(.success(nil))
        }
    }

    private func armTimeout(_ seconds: Int, message: String) {
        timeout?.cancel()
        let expectedStage = stage
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.stage == expectedStage else { return }
            self.relays.last?.ignoreLateCompletion()
            let failure = Outcome.failure(.init(.timeout, message))
            if self.stage == .fullSDP || self.stage == .targetedSDP { self.record(failure, summary: nil) }
            else { self.finish(failure) }
        }
        timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: item)
    }

    func finish(_ result: Outcome) {
        guard stage != .finished else { return }
        stage = .finished
        timeout?.cancel()
        timeout = nil
        pollTimer?.cancel()
        pollTimer = nil
        for relay in relays { relay.ignoreLateCompletion() }
        let callback = done
        done = nil
        callback?(result)
    }

    deinit {
        pollTimer?.cancel()
        timeout?.cancel()
    }
}
