import Foundation
import BluetoothCore
import BridgeShared

/// A link-only run emits no bytes. Echo checks require an isolated loopback fixture.
@MainActor final class ProbeRunner {
    private let dialer: RadioDialer
    private let done: (ProbeReport) -> Void
    private let quietPeriod: TimeInterval
    private let interval: TimeInterval
    private let enqueue: (TimeInterval, DispatchWorkItem) -> Void
    private(set) var report: ProbeReport
    private var link: RadioLink?
    private var timer: DispatchWorkItem?
    private var generation = 0
    private var expected = Data()
    private var echo = Data()
    private var sent = false

    init(address: String, mode: String, target: Int, dialer: RadioDialer, interval: TimeInterval = 1, quietPeriod: TimeInterval = 0.25,
         enqueue: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, item in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
         },
         done: @escaping (ProbeReport) -> Void) {
        report = ProbeReport(address: address, mode: mode, target: target)
        self.dialer = dialer
        self.interval = interval
        self.quietPeriod = quietPeriod
        self.enqueue = enqueue
        self.done = done
    }

    func start() { schedule(after: interval) { [weak self] in self?.attempt() } }
    func stop(reason: String) {
        guard report.finished == nil else { return }
        invalidate()
        report.note = reason
        report.finished = Date()
        done(report)
    }

    private func invalidate() {
        generation += 1
        timer?.cancel()
        timer = nil
        let old = link
        link = nil
        old?.close()
        echo.removeAll()
        expected.removeAll()
        sent = false
    }

    private func schedule(after seconds: TimeInterval, _ work: @escaping () -> Void) {
        timer?.cancel()
        let id = generation
        let item = DispatchWorkItem { [weak self] in
            guard self?.generation == id else { return }
            work()
        }
        timer = item
        enqueue(seconds, item)
    }

    private func attempt() {
        let id = generation
        report.attempts += 1
        // Allow the native stage timers to report their own errors before the probe watchdog fires.
        schedule(after: ClassicConnection.maximumOpenDuration + 5) { [weak self] in self?.next(error: "通道建立超时") }
        link = dialer.open(report.address, received: { [weak self] bytes in
            guard let self, self.generation == id, self.report.mode == "loopback", !self.expected.isEmpty else { return }
            guard bytes.count <= self.expected.count - self.echo.count else {
                self.next(error: "回环包含额外字节"); return
            }
            self.echo.append(bytes)
            if !self.expected.starts(with: self.echo) { self.next(error: "回环字节不匹配") }
            else { self.checkEcho() }
        }, closed: { [weak self] error in
            guard let self, self.generation == id else { return }
            self.next(error: error?.message ?? "通道意外关闭", auth: error?.needsPairing ?? false)
        }, opened: { [weak self] result in
            guard let self, self.generation == id else { return }
            switch result {
            case .failure(let error): self.next(error: error.message, auth: error.needsPairing)
            case .success:
                self.report.opened += 1
                if self.report.mode == "link" {
                    self.next(error: nil)
                } else {
                    self.expected = Data(UUID().uuidString.utf8) + Data(0...255) + Data(0...255)
                    self.schedule(after: 10) { [weak self] in self?.next(error: "回环响应超时") }
                    self.link?.send(self.expected) { [weak self] error in
                        guard let self, self.generation == id else { return }
                        if let error { self.next(error: error.message); return }
                        self.sent = true
                        self.checkEcho()
                    }
                }
            }
        })
    }

    private func checkEcho() {
        if sent, !expected.isEmpty, echo == expected {
            schedule(after: quietPeriod) { [weak self] in
                guard let self else { return }
                self.report.verified += 1
                self.next(error: nil)
            }
        }
    }

    private func next(error: String?, auth: Bool = false) {
        invalidate()
        if let error {
            report.failures += 1
            report.note = error
        }
        if auth { stop(reason: error ?? "需要配对"); return }
        if report.attempts >= report.target {
            report.finished = Date()
            done(report)
        } else {
            schedule(after: interval) { [weak self] in self?.attempt() }
        }
    }
}
