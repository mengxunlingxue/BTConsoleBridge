import Darwin
import Foundation
#if !BRIDGE_STANDALONE_TEST
import BridgeCore
import XCTest
#endif

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ value: String) { description = value }
}

@MainActor
private enum LocalBridgeChecks {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message) }
    }

    static func wait(_ message: String, seconds: Double = 3, until predicate: () throws -> Bool) async throws {
        let timeout = ProcessInfo.processInfo.systemUptime + seconds
        while try !predicate() {
            guard ProcessInfo.processInfo.systemUptime < timeout else { throw Failure("Timeout: " + message) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    static func readAvailable(_ fd: Int32) -> Data {
        var bytes = [UInt8](repeating: 0, count: 8192)
        var result = Data()
        while true {
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 { result.append(contentsOf: bytes.prefix(count)); continue }
            if count < 0, errno == EINTR { continue }
            return result
        }
    }

    static func sendAll(_ bytes: Data, to fd: Int32) async throws {
        var offset = 0
        try await wait("local write") {
            let count = bytes.withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset)
            }
            if count > 0 { offset += count }
            else if count < 0, errno != EAGAIN && errno != EINTR { throw Failure("write failed: \(errno)") }
            return offset == bytes.count
        }
    }

    static func connect(_ port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("socket") }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let length = socklen_t(addr.sin_len)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard connected == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd); throw Failure("connect to loopback")
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        return fd
    }

    static func runPTY() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var captured = Data(), errors = [String]()
        let bridge = LocalBridge(alias: "console", port: 0, writer: .pty, directory: root,
                                 onInput: { captured.append($0) }, onError: { errors.append($0) })
        try bridge.start()
        defer { bridge.stop() }
        try check(bridge.localReady && bridge.tcpClientAttached == nil && bridge.listeningPort == nil,
                  "PTY should publish only its serial endpoint before radio connection")
        var fd = Darwin.open(bridge.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw Failure("open stable PTY while radio is connecting") }
        defer { if fd >= 0 { close(fd) } }
        let firstTarget = try FileManager.default.destinationOfSymbolicLink(atPath: bridge.path)
        var offlineByte: UInt8 = 0xaa
        guard Darwin.write(fd, &offlineByte, 1) == 1 else { throw Failure("queue offline byte before first connection") }
        bridge.setOnline(true)
        let connectedTarget = try FileManager.default.destinationOfSymbolicLink(atPath: bridge.path)
        try check(connectedTarget == firstTarget, "first connection invalidated an already open terminal")
        let marker = Data([0, 1, 3, 10, 13, 17, 19, 27, 127, 128, 255])
        bridge.setInputPaused(true)
        try await sendAll(marker, to: fd)
        try await Task.sleep(nanoseconds: 40_000_000)
        try check(captured.isEmpty, "PTY ignored backpressure")
        bridge.setInputPaused(false)
        try await wait("PTY terminal to radio") { captured.count == marker.count }
        try check(captured == marker, "PTY changed outgoing bytes")
        let payload = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0) })
        bridge.deliver(payload)
        var received = Data()
        try await wait("PTY radio to terminal, across partial writes") {
            received.append(readAvailable(fd))
            return received.count == payload.count
        }
        try check(received == payload, "PTY changed incoming bytes")
        close(fd)
        fd = -1
        let reopened = Darwin.open(bridge.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard reopened >= 0 else { throw Failure("reopen PTY") }
        defer { close(reopened) }
        captured = Data()
        try await sendAll(marker, to: reopened)
        try await wait("reopened PTY") { captured == marker }
        bridge.setInputPaused(true)
        try await sendAll(marker, to: reopened)
        bridge.setOnline(false)
        let replacement = try FileManager.default.destinationOfSymbolicLink(atPath: bridge.path)
        try check(replacement != connectedTarget, "disconnect retained the old radio session's terminal")
        let offlineFD = Darwin.open(bridge.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard offlineFD >= 0 else { throw Failure("open offline PTY") }
        defer { close(offlineFD) }
        try await sendAll(marker, to: offlineFD)
        captured = Data()
        bridge.setOnline(true)
        try await Task.sleep(nanoseconds: 40_000_000)
        try check(captured.isEmpty, "Queued bytes crossed connection generations")
        let fresh = Darwin.open(bridge.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fresh >= 0 else { throw Failure("open new PTY at same name") }
        defer { close(fresh) }
        try await sendAll(marker, to: fresh)
        try await wait("new PTY usable") { captured == marker }
        try check(errors.isEmpty, errors.joined(separator: ", "))
        bridge.stop()
        var info = stat()
        try check(lstat(bridge.path, &info) != 0 && errno == ENOENT, "Stale PTY symlink after stop")
    }

    static func runTCP() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var captured = Data(), errors = [String]()
        let bridge = LocalBridge(alias: "console", port: 0, directory: root,
                                 onInput: { captured.append($0) }, onError: { errors.append($0) })
        try bridge.start()
        defer { bridge.stop() }
        bridge.setOnline(true)
        try await wait("loopback listener") { bridge.listeningPort != nil }
        try check(bridge.localReady && bridge.tcpClientAttached == false, "listener ready without client")
        try check(!FileManager.default.fileExists(atPath: root.path), "TCP created the PTY directory")
        let port = bridge.listeningPort!
        let first = try connect(port)
        defer { close(first) }
        let marker = Data([0, 3, 10, 13, 27, 128, 255])
        try await sendAll(marker, to: first)
        try await wait("TCP first writer") { captured == marker }
        try check(bridge.tcpClientAttached == true, "connected client missing from status")
        bridge.setInputPaused(true)
        try await sendAll(marker, to: first)
        try await Task.sleep(nanoseconds: 40_000_000)
        try check(captured == marker, "TCP ignored backpressure")
        bridge.setInputPaused(false)
        try await wait("TCP resumed") { captured == marker + marker }
        captured = marker
        let data = Data((0..<100000).map { UInt8(truncatingIfNeeded: $0) })
        bridge.deliver(data)
        var received = Data()
        try await wait("TCP radio to client") {
            received.append(readAvailable(first))
            return received.count == data.count
        }
        try check(received == data, "TCP changed incoming bytes")
        let second = try connect(port)
        defer { close(second) }
        try? await sendAll(Data([9]), to: second)
        var one: UInt8 = 0
        try await wait("second TCP client rejected") {
            let count = Darwin.read(second, &one, 1)
            return count == 0 || (count < 0 && errno == ECONNRESET)
        }
        try check(captured == marker && bridge.tcpClientAttached == true, "rejecting a second client affected the first")
        shutdown(first, SHUT_RDWR)
        try await wait("terminal closed without radio disconnect") { bridge.tcpClientAttached == false }
        try check(bridge.localReady, "closing a terminal lost the listener")
        bridge.setOnline(false)
        try check(bridge.localReady && bridge.tcpClientAttached == false, "offline listener status")
        bridge.setOnline(true)
        captured = Data()
        let fresh = try connect(port)
        defer { close(fresh) }
        try await sendAll(marker, to: fresh)
        try await wait("TCP reconnect on same port") { captured == marker }
        try check(errors.isEmpty, errors.joined(separator: ", "))
        bridge.stop()
        try check(!bridge.localReady && bridge.tcpClientAttached == false, "stopped TCP endpoint status")
    }

    static func runPortConflict() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let holder = LocalBridge(alias: "first", port: 0, directory: root, onInput: { _ in }, onError: { _ in })
        try holder.start()
        defer { holder.stop() }
        try await wait("first listener") { holder.listeningPort != nil }
        let port = holder.listeningPort!
        var incoming = Data()
        let peer = LocalBridge(alias: "first", port: port, writer: .pty, directory: root,
                               onInput: { incoming.append($0) }, onError: { _ in })
        try peer.start()
        defer { peer.stop() }
        peer.setOnline(true)
        let recovering = LocalBridge(alias: "first", port: port, writer: .tcp, directory: root,
                                     onInput: { _ in }, onError: { _ in })
        try recovering.start()
        defer { recovering.stop() }
        recovering.setOnline(true)
        try await wait("listener collision diagnosed") { recovering.issue != nil }
        try check(!recovering.localReady && peer.localReady && peer.issue == nil && peer.listeningPort == nil,
                  "a TCP port conflict affected the other mode")
        let fd = Darwin.open(peer.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw Failure("port collision destroyed PTY") }
        defer { close(fd) }
        try await sendAll(Data([0, 42]), to: fd)
        try await wait("PTY during TCP recovery") { incoming == Data([0, 42]) }
        holder.stop()
        try check(peer.localReady, "stopping TCP removed the peer's PTY")
        try await wait("listener rebound after conflict", seconds: 5) {
            recovering.listeningPort == port && recovering.issue == nil
        }
    }

    static func runDescriptorCycles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = LocalBridge(alias: "cycles", port: 0, writer: .pty, directory: root,
                                 onInput: { _ in }, onError: { _ in })
        try bridge.start()
        defer { bridge.stop() }
        try check(bridge.localReady && bridge.listeningPort == nil, "PTY listener was allocated")
        bridge.setOnline(true)
        try await Task.sleep(nanoseconds: 40_000_000)
        let baseline = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        for index in 0..<100 {
            bridge.setInputPaused(index.isMultiple(of: 2))
            bridge.setOnline(false)
            bridge.setOnline(true)
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        try await wait("PTY descriptor count returned to baseline") {
            try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count <= baseline + 1
        }
        try check(bridge.issue == nil, "Endpoint issue after repeated recreation")
    }

    static func runSafety() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = LocalBridge(alias: "same", port: 0, writer: .pty, directory: root, onInput: { _ in }, onError: { _ in })
        try first.start()
        defer { first.stop() }
        let second = LocalBridge(alias: "same", port: 0, writer: .pty, directory: root, onInput: { _ in }, onError: { _ in })
        do { try second.start(); throw Failure("Allowed two owners of the same alias") }
        catch is Failure { throw Failure("Allowed two owners of the same alias") }
        catch {}
        try FileManager.default.removeItem(atPath: first.path)
        try check(!first.localReady, "removed PTY alias still reported as ready")
        first.stop()
        let file = URL(fileURLWithPath: first.path)
        try Data("user file".utf8).write(to: file)
        do { try second.start(); throw Failure("Replaced an unrelated file") }
        catch is Failure { throw Failure("Replaced an unrelated file") }
        catch {}
        try check(!second.localReady, "PTY reported ready after failing to publish")
        let saved = try Data(contentsOf: file)
        try check(saved == Data("user file".utf8), "Unrelated file changed")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "/dev/ttys123")
        do { try second.start(); throw Failure("Replaced an unrelated device symlink") }
        catch is Failure { throw Failure("Replaced an unrelated device symlink") }
        catch {}
        let untouched = try FileManager.default.destinationOfSymbolicLink(atPath: file.path)
        try check(untouched == "/dev/ttys123", "Changed unrelated PTY symlink")
    }
}

#if BRIDGE_STANDALONE_TEST
@main private struct Runner {
    static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--leave-live-endpoint" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let bridge = LocalBridge(alias: "crash", port: 0, writer: .pty, directory: directory, onInput: { _ in }, onError: { _ in })
            try bridge.start()
            withExtendedLifetime(bridge) { Darwin._exit(0) }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--leave-live-endpoint", directory.path]
        try child.run()
        child.waitUntilExit()
        try LocalBridgeChecks.check(child.terminationStatus == 0, "Crash fixture failed")
        _ = try FileManager.default.destinationOfSymbolicLink(atPath: directory.appendingPathComponent("crash").path)
        let recovered = LocalBridge(alias: "crash", port: 0, writer: .pty, directory: directory, onInput: { _ in }, onError: { _ in })
        try recovered.start()
        recovered.stop()
        try await LocalBridgeChecks.runPTY()
        try await LocalBridgeChecks.runTCP()
        try await LocalBridgeChecks.runPortConflict()
        try await LocalBridgeChecks.runDescriptorCycles()
        try LocalBridgeChecks.runSafety()
        print("PASS: BridgeCore PTY, TCP, backpressure, alias ownership, conflict recovery, crash restart, 100 PTY descriptor cycles")
    }
}
#else
final class LocalBridgeTests: XCTestCase {
    func testPTY() async throws { try await LocalBridgeChecks.runPTY() }
    func testLoopbackTCP() async throws { try await LocalBridgeChecks.runTCP() }
    func testDescriptorCycles() async throws { try await LocalBridgeChecks.runDescriptorCycles() }
    func testPortRecovery() async throws { try await LocalBridgeChecks.runPortConflict() }
    func testAliasOwnership() async throws { try await LocalBridgeChecks.runSafety() }
}
#endif
