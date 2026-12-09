import Foundation
@preconcurrency import Network

public enum BridgeInputMode: String, Codable, CaseIterable, Sendable {
    case pty, tcp
}

/// One device owns one raw, bidirectional local endpoint at a time.
/// In PTY mode, ordinary serial programs must open the slave exclusively to exclude other PTY clients.
@MainActor
public final class LocalBridge {
    public let path: String
    public private(set) var listeningPort: UInt16?
    public var issue: String? { listenerIssue ?? ptyIssue ?? clientIssue }
    public var localReady: Bool {
        switch writer {
        case .tcp: return listeningPort != nil
        case .pty: return pty != nil && link?.isPublished == true
        }
    }
    public var tcpClientAttached: Bool? { writer == .tcp ? tcpReady : nil }
    private let directory: URL
    private let standardDirectory: Bool
    private let alias: String
    private let port: UInt16
    private let writer: BridgeInputMode
    private let onInput: (Data) -> Void
    private let onError: (String) -> Void
    private let onStatusChange: () -> Void
    private var listenerIssue: String?
    private var ptyIssue: String?
    private var clientIssue: String?
    private var link: DeviceLink?
    private var pty: PseudoTerminal?
    private var online = false
    private var started = false
    private var inputPaused = false
    private var tcpReady = false
    private var receiveOutstanding = false
    private var deferredInput: Data?
    private var finishAfterInput = false
    private var listener: NWListener?
    private var client: NWConnection?
    private var output = Data()
    private var inFlight = 0
    private var listenerRetry = 1
    private var ptyRetry = 1
    private var serviceGeneration: UInt64 = 0
    private var ptyGeneration: UInt64 = 0
    private var discardReported = false
    private let staleAfter: TimeInterval
    private static let capacity = 256 * 1024

    /// In PTY mode, device output that no terminal reads within `staleAfter` seconds is dropped.
    public init(alias: String, port: UInt16, writer: BridgeInputMode = .tcp, directory: URL? = nil,
                staleAfter: TimeInterval = 3,
                onInput: @escaping (Data) -> Void, onError: @escaping (String) -> Void,
                onStatusChange: @escaping () -> Void = {}) {
        self.staleAfter = staleAfter
        self.alias = alias
        self.port = port
        self.writer = writer
        self.onInput = onInput
        self.onError = onError
        self.onStatusChange = onStatusChange
        standardDirectory = directory == nil
        self.directory = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".btconsole/devices", isDirectory: true)
        self.path = self.directory.appendingPathComponent(alias).path
    }

    public func start() throws {
        guard !started else { return }
        started = true
        switch writer {
        case .tcp: openListener()
        case .pty:
            do {
                link = try DeviceLink(directory: directory, alias: alias, createParent: standardDirectory)
                try openTerminal()
            } catch { stop(); throw error }
        }
    }

    public func setOnline(_ value: Bool) {
        guard started, online != value else { return }
        online = value
        inputPaused = false
        discardReported = false
        disconnectClient()
        if writer == .pty {
            // Disconnect invalidates the previous session's handles. A terminal opened
            // while waiting can stay attached on connect, after discarding any offline input.
            if !value || pty?.discardOfflineInput() != true { replaceTerminal() }
        }
    }

    public func setInputPaused(_ paused: Bool) {
        guard online, inputPaused != paused else { return }
        inputPaused = paused
        if writer == .pty { pty?.setInputPaused(paused) }
        if !paused, let client {
            if let data = deferredInput {
                let finished = finishAfterInput
                deferredInput = nil
                finishAfterInput = false
                forwardTCP(data, from: client, finished: finished)
            } else { receiveTCP(client) }
        }
    }

    public func deliver(_ bytes: Data) {
        guard online, !bytes.isEmpty else { return }
        switch writer {
        case .pty:
            pty?.send(bytes)
        case .tcp:
            guard let client else { return }
            guard bytes.count <= Self.capacity - inFlight - output.count else {
                disconnectClient()
                reportClient("TCP reader exceeded its buffer limit")
                return
            }
            output.append(bytes)
            flushTCP(client)
        }
    }

    public func stop() {
        started = false
        online = false
        inputPaused = false
        serviceGeneration &+= 1
        ptyGeneration &+= 1
        listener?.cancel()
        listener = nil
        listeningPort = nil
        disconnectClient()
        pty?.stop()
        pty = nil
        link?.remove()
        link = nil
        listenerIssue = nil
        ptyIssue = nil
        clientIssue = nil
        listenerRetry = 1
        ptyRetry = 1
    }

    private func openTerminal() throws {
        guard let link else { return }
        let generation = ptyGeneration
        let endpoint = try PseudoTerminal(staleAfter: staleAfter, input: { [weak self] data in
            guard let self, self.ptyGeneration == generation, self.online, self.writer == .pty else { return }
            self.onInput(data)
        }, fault: { [weak self] reason in
            guard let self, self.ptyGeneration == generation else { return }
            self.onError(reason)
            self.replaceTerminal()
        }, discarded: { [weak self] reason in
            // Journal once per connection: an unattended chatty device would otherwise log every few seconds.
            guard let self, self.ptyGeneration == generation, !self.discardReported else { return }
            self.discardReported = true
            switch reason {
            case .bufferFull: self.onError("虚拟串口输出缓冲区已满，已丢弃部分设备输出")
            case .timeout: self.onError("虚拟串口接收队列已按超时设置清理")
            }
        })
        try link.install(target: endpoint.target)
        pty = endpoint
        endpoint.start()
        if writer == .pty && inputPaused { endpoint.setInputPaused(true) }
        ptyRetry = 1
        if ptyIssue != nil { ptyIssue = nil; onStatusChange() }
    }

    private func replaceTerminal() {
        ptyGeneration &+= 1
        pty?.stop()
        pty = nil
        do { try openTerminal() }
        catch {
            link?.remove()
            let message = error.localizedDescription
            if ptyIssue != message { ptyIssue = message; onError(message); onStatusChange() }
            let generation = ptyGeneration
            let delay = ptyRetry
            ptyRetry = min(30, ptyRetry * 2)
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
                guard let self, self.link != nil, self.ptyGeneration == generation else { return }
                self.replaceTerminal()
            }
        }
    }

    private func openListener() {
        guard started else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),
                                                         port: NWEndpoint.Port(rawValue: port) ?? .any)
            let socket = try NWListener(using: parameters)
            listener = socket
            socket.stateUpdateHandler = { [weak self, weak socket] state in
                MainActor.assumeIsolated {
                    guard let self, let socket, self.listener === socket else { return }
                    switch state {
                    case .ready:
                        self.listeningPort = socket.port?.rawValue
                        self.listenerIssue = nil
                        self.listenerRetry = 1
                        self.onStatusChange()
                    case .failed(let error), .waiting(let error):
                        self.listenerFailed(error)
                    default: break
                    }
                }
            }
            socket.newConnectionHandler = { [weak self, weak socket] incoming in
                MainActor.assumeIsolated {
                    guard let self, let socket, self.listener === socket else { incoming.cancel(); return }
                    self.accept(incoming)
                }
            }
            socket.start(queue: .main)
        } catch { listenerFailed(error) }
    }

    private func listenerFailed(_ error: Error) {
        listener?.cancel()
        listener = nil
        listeningPort = nil
        let message = "TCP listener: \(error.localizedDescription)"
        if listenerIssue != message { listenerIssue = message; onError(message); onStatusChange() }
        let generation = serviceGeneration
        let delay = listenerRetry
        listenerRetry = min(30, listenerRetry * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
            guard let self, self.started, self.serviceGeneration == generation, self.listener == nil else { return }
            self.openListener()
        }
    }

    private func accept(_ incoming: NWConnection) {
        guard online, writer == .tcp, client == nil else { incoming.cancel(); return }
        client = incoming
        if clientIssue != nil { clientIssue = nil; onStatusChange() }
        incoming.stateUpdateHandler = { [weak self, weak incoming] state in
            MainActor.assumeIsolated {
                guard let self, let incoming, self.client === incoming else { return }
                switch state {
                case .ready:
                    self.tcpReady = true
                    self.onStatusChange()
                    self.receiveTCP(incoming)
                case .failed, .cancelled: self.disconnectClient()
                default: break
                }
            }
        }
        incoming.start(queue: .main)
    }

    private func receiveTCP(_ source: NWConnection) {
        guard tcpReady, !inputPaused, !receiveOutstanding else { return }
        receiveOutstanding = true
        source.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self, weak source] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let source, self.client === source, self.online else { return }
                self.receiveOutstanding = false
                let finished = error != nil || done
                if self.inputPaused, let data, !data.isEmpty {
                    // One already-issued receive may complete after suspension.
                    self.deferredInput = data
                    self.finishAfterInput = finished
                } else {
                    self.forwardTCP(data, from: source, finished: finished)
                }
            }
        }
    }

    private func forwardTCP(_ data: Data?, from source: NWConnection, finished: Bool) {
        if let data, !data.isEmpty { onInput(data) }
        guard client === source else { return }
        if finished { disconnectClient() }
        else { receiveTCP(source) }
    }

    private func flushTCP(_ destination: NWConnection) {
        guard inFlight == 0, !output.isEmpty else { return }
        let batch = output
        output = Data()
        inFlight = batch.count
        destination.send(content: batch, completion: .contentProcessed { [weak self, weak destination] error in
            MainActor.assumeIsolated {
                guard let self, let destination, self.client === destination else { return }
                self.inFlight = 0
                if error != nil { self.disconnectClient() }
                else { self.flushTCP(destination) }
            }
        })
    }

    private func reportClient(_ message: String) {
        clientIssue = message
        onError(message)
        onStatusChange()
    }

    private func disconnectClient() {
        let wasAttached = tcpReady
        client?.cancel()
        client = nil
        tcpReady = false
        receiveOutstanding = false
        deferredInput = nil
        finishAfterInput = false
        output = Data()
        inFlight = 0
        if wasAttached { onStatusChange() }
    }

    deinit {
        listener?.cancel()
        client?.cancel()
    }
}
