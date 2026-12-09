import Darwin
import Foundation

struct EndpointError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }

    static func posix(_ operation: String, _ code: Int32 = errno) -> Self {
        Self("\(operation): \(String(cString: strerror(code)))")
    }
}

private final class Descriptor {
    let value: Int32
    init(_ value: Int32) { self.value = value }
    deinit { Darwin.close(value) }
}

/// Per-alias ownership serializes replacement of stale links after an agent crash.
final class DeviceLink {
    let url: URL
    private var lock: Descriptor?
    private var installedID: String?
    private var knownIDs = Set<String>()
    private static let recordHeader = "BTConsoleBridge alias lock v1"

    var isPublished: Bool {
        guard let installedID else { return false }
        return (try? linkID(at: url.path)) == installedID
    }

    init(directory: URL, alias: String, createParent: Bool) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard !alias.isEmpty, alias.utf8.count <= 80, alias.unicodeScalars.allSatisfy(allowed.contains) else {
            throw EndpointError("Invalid device alias")
        }
        if createParent { try Self.privateDirectory(directory.deletingLastPathComponent().path) }
        try Self.privateDirectory(directory.path)
        url = directory.appendingPathComponent(alias)
        let path = directory.appendingPathComponent(".\(alias).lock").path
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw EndpointError.posix("open device lock") }
        lock = Descriptor(fd)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_nlink == 1 else {
            throw EndpointError("Unsafe device lock")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw EndpointError("Device alias is already in use") }
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = pread(fd, &bytes, bytes.count, 0)
        guard count >= 0 else { throw EndpointError.posix("read device lock") }
        if count > 0 {
            let lines = String(decoding: bytes.prefix(count).prefix(while: { $0 != 0 }), as: UTF8.self)
                .split(separator: "\n").map(String.init)
            guard lines.first == Self.recordHeader else { throw EndpointError("Unrecognized device lock") }
            for line in lines.dropFirst() {
                if line.hasPrefix("staging ") {
                    let fields = line.split(separator: " ")
                    if fields.count == 3, let uuid = UUID(uuidString: String(fields[1])) {
                        let stage = directory.appendingPathComponent(".pty-\(uuid.uuidString)").path
                        if (try? FileManager.default.destinationOfSymbolicLink(atPath: stage)) == String(fields[2]) {
                            unlink(stage)
                        }
                    }
                } else {
                    knownIDs.insert(line)
                }
            }
        }
    }

    private func record(_ ids: Set<String>, staging: UUID, target: String) throws {
        guard let lock else { throw EndpointError("Lost ownership of device alias") }
        let lines = [Self.recordHeader, "staging \(staging.uuidString) \(target)"] + ids.sorted()
        var bytes = Array(lines.joined(separator: "\n").utf8)
        guard bytes.count < 1024 else { throw EndpointError("Device ownership record too large") }
        bytes += [UInt8](repeating: 0, count: 1024 - bytes.count)
        guard pwrite(lock.value, &bytes, bytes.count, 0) == bytes.count else {
            throw EndpointError.posix("write device ownership record")
        }
        knownIDs = ids
    }

    private static func privateDirectory(_ path: String) throws {
        if mkdir(path, 0o700) != 0 && errno != EEXIST { throw EndpointError.posix("create device directory") }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o077 == 0 else {
            throw EndpointError("Device directory must be private and owned by the current user")
        }
    }

    private func linkID(at path: String) throws -> String? {
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw EndpointError.posix("inspect device path")
        }
        guard info.st_mode & S_IFMT == S_IFLNK, info.st_uid == geteuid() else {
            throw EndpointError("Device path is occupied by another file")
        }
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: path)
        let birth = info.st_birthtimespec
        return "\(info.st_dev):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec):\(target)"
    }

    func install(target: String) throws {
        let old = try linkID(at: url.path)
        if let old, !knownIDs.contains(old) { throw EndpointError("Device path is occupied by another symlink") }
        let token = UUID()
        let staging = url.deletingLastPathComponent().appendingPathComponent(".pty-\(token.uuidString)").path
        // Record the staging name first, so a crash during publication leaves a recoverable link.
        try record(Set([old].compactMap { $0 }), staging: token, target: target)
        guard symlink(target, staging) == 0 else { throw EndpointError.posix("create device symlink") }
        defer { unlink(staging) }
        guard let id = try linkID(at: staging) else { throw EndpointError("Lost staging symlink") }
        // At the atomic rename, either inode may be the published one if the service dies.
        try record(Set([id, old].compactMap { $0 }), staging: token, target: target)
        let result = renamex_np(staging, url.path, old == nil ? UInt32(RENAME_EXCL) : 0)
        guard result == 0 else { throw EndpointError.posix("publish device symlink") }
        installedID = id
    }

    func remove() {
        if let installedID, (try? linkID(at: url.path)) == installedID { unlink(url.path) }
        installedID = nil
    }

    deinit { remove() }
}

@MainActor
final class PseudoTerminal {
    enum OutputDiscard {
        case bufferFull, timeout
    }

    let target: String
    private let master: Descriptor
    // Darwin resets the line discipline when the last slave closes. Keep it raw across external opens.
    private let slave: Descriptor
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var inputPaused = false
    private var writerEnabled = false
    private var pending = Data()
    private let input: (Data) -> Void
    private let fault: (String) -> Void
    private let discarded: (OutputDiscard) -> Void
    private let staleAfter: TimeInterval
    // Unread device output is watched only while some is queued, so an idle port costs nothing.
    private var staleTimer: DispatchSourceTimer?
    private var lastUnread = 0
    private var writtenSinceCheck = 0
    private var stalledSince: TimeInterval = 0
    private var lastWriteTime: TimeInterval = 0
    private var lastSlaveReadTime: Duration?
    private var observedRead = false
    private static let capacity = 256 * 1024
    // _IOR('f', 127, int). The macro is not imported into Swift.
    private static let bytesUnread: UInt = 0x4004_667F

    /// Device output that no terminal consumes for `staleAfter` seconds is dropped instead of being
    /// replayed to the next opener or growing until the PTY has to be replaced.
    init(staleAfter: TimeInterval = 3, input: @escaping (Data) -> Void, fault: @escaping (String) -> Void,
         discarded: @escaping (OutputDiscard) -> Void = { _ in }) throws {
        self.input = input
        self.fault = fault
        self.discarded = discarded
        self.staleAfter = staleAfter
        var primary: Int32 = -1, replica: Int32 = -1
        guard openpty(&primary, &replica, nil, nil, nil) == 0 else { throw EndpointError.posix("openpty") }
        master = Descriptor(primary)
        slave = Descriptor(replica)
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let nameError = ttyname_r(replica, &name, name.count)
        guard nameError == 0 else { throw EndpointError.posix("resolve PTY", nameError) }
        target = String(cString: name)
        var attributes = termios()
        guard tcgetattr(replica, &attributes) == 0 else { throw EndpointError.posix("read PTY attributes") }
        cfmakeraw(&attributes)
        guard tcsetattr(replica, TCSANOW, &attributes) == 0,
              fchmod(replica, 0o600) == 0,
              fcntl(primary, F_SETFL, O_NONBLOCK) == 0,
              fcntl(primary, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(replica, F_SETFD, FD_CLOEXEC) == 0 else { throw EndpointError.posix("configure PTY") }
    }

    func start() {
        let fd = master
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd.value, queue: .main)
        readSource.setEventHandler { [weak self] in self?.readAvailable() }
        // Each source retains the descriptor through cancellation to avoid recycled-fd events.
        readSource.setCancelHandler { withExtendedLifetime(fd) {} }
        reader = readSource
        readSource.resume()
        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: fd.value, queue: .main)
        writeSource.setEventHandler { [weak self] in self?.flush() }
        writeSource.setCancelHandler { withExtendedLifetime(fd) {} }
        writer = writeSource
    }

    func setInputPaused(_ value: Bool) {
        guard reader != nil, inputPaused != value else { return }
        inputPaused = value
        if value { reader?.suspend() } else { reader?.resume() }
    }

    func discardOfflineInput() -> Bool {
        // A terminal writes to the slave's output queue, which the bridge reads at the master.
        // Device output queued before this connection is equally stale.
        tcflush(slave.value, TCIOFLUSH) == 0
    }

    func stop() {
        stopStaleWatch()
        if inputPaused { reader?.resume(); inputPaused = false }
        reader?.cancel()
        reader = nil
        if !writerEnabled { writer?.resume() }
        writer?.cancel()
        writer = nil
        writerEnabled = false
        pending.removeAll()
    }

    deinit {
        staleTimer?.cancel()
        if inputPaused { reader?.resume() }
        reader?.cancel()
        if !writerEnabled { writer?.resume() }
        writer?.cancel()
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 8192)
        for _ in 0..<16 {
            guard reader != nil, !inputPaused else { return }
            let count = Darwin.read(master.value, &buffer, buffer.count)
            if count > 0 { input(Data(buffer.prefix(count))); continue }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno == EAGAIN { return }
            fault(count == 0 ? "PTY closed" : EndpointError.posix("read PTY").message)
            return
        }
    }

    func send(_ data: Data) {
        guard !data.isEmpty, reader != nil else { return }
        if data.count > Self.capacity - pending.count {
            // A terminal that keeps reading but falls behind loses the oldest bytes, like a
            // hardware UART overrun, instead of losing its handle to a PTY replacement.
            let excess = min(pending.count, data.count + pending.count - Self.capacity)
            pending.removeFirst(excess)
            let kept = data.suffix(Self.capacity - pending.count)
            pending.append(kept)
            discarded(.bufferFull)
        } else {
            pending.append(data)
        }
        flush()
    }

    private func flush() {
        while !pending.isEmpty {
            let count = pending.withUnsafeBytes { Darwin.write(master.value, $0.baseAddress, $0.count) }
            if count > 0 {
                pending.removeFirst(count)
                writtenSinceCheck += count
                lastWriteTime = ProcessInfo.processInfo.systemUptime
                watchUnread()
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno == EAGAIN {
                if !writerEnabled { writerEnabled = true; writer?.resume() }
                watchUnread()
                return
            }
            fault(EndpointError.posix("write PTY").message)
            return
        }
        if writerEnabled { writerEnabled = false; writer?.suspend() }
    }

    private func slaveReadTime() -> Duration? {
        var info = stat()
        guard fstat(slave.value, &info) == 0 else { return nil }
        return .seconds(info.st_atimespec.tv_sec) + .nanoseconds(info.st_atimespec.tv_nsec)
    }

    private func watchUnread() {
        guard staleTimer == nil, reader != nil else { return }
        lastUnread = 0
        stalledSince = ProcessInfo.processInfo.systemUptime
        lastSlaveReadTime = slaveReadTime()
        observedRead = false
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + min(1, staleAfter / 3), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.checkUnread() }
        }
        staleTimer = timer
        timer.resume()
    }

    private func stopStaleWatch() {
        staleTimer?.cancel()
        staleTimer = nil
        lastUnread = 0
        writtenSinceCheck = 0
    }

    private func checkUnread() {
        var count: Int32 = 0
        var attributes = termios()
        guard ioctl(slave.value, Self.bytesUnread, &count) == 0,
              tcgetattr(slave.value, &attributes) == 0 else {
            fault(EndpointError.posix("inspect PTY input queue").message)
            return
        }
        let unread = Int(count)
        let canonical = attributes.c_lflag & tcflag_t(ICANON) != 0
        let noReadableOutput = unread == 0 && pending.isEmpty
        if noReadableOutput && !canonical { stopStaleWatch(); return }

        // In canonical mode FIONREAD excludes the unfinished line. Darwin devfs
        // updates the slave's access time on read attempts, including nonblocking ones.
        let now = ProcessInfo.processInfo.systemUptime
        let progress: Bool
        if canonical {
            let access = slaveReadTime()
            progress = access != nil && access != lastSlaveReadTime
            lastSlaveReadTime = access
        } else {
            progress = lastUnread + writtenSinceCheck > unread
        }
        writtenSinceCheck = 0
        lastUnread = unread
        if progress {
            stalledSince = now
            observedRead = true
        }
        // If a canonical reader keeps polling an empty queue, finish this watch
        // once even the most recent possible partial line is old enough to clear.
        let hiddenLine = canonical && noReadableOutput
        let expires = (hiddenLine ? min(stalledSince, lastWriteTime) : stalledSince) + staleAfter
        if expires > now {
            let remaining = expires - now
            let delay = hiddenLine ? remaining : min(remaining, 1, staleAfter / 3)
            staleTimer?.schedule(deadline: .now() + delay, leeway: .milliseconds(200))
            return
        }
        guard tcflush(slave.value, TCIFLUSH) == 0 else {
            fault(EndpointError.posix("flush PTY input queue").message)
            return
        }
        pending.removeAll()
        if writerEnabled { writerEnabled = false; writer?.suspend() }
        stopStaleWatch()
        // A complete canonical line may already have been consumed before the
        // first sample. Only report a discard when we have evidence of a backlog.
        if !hiddenLine || !observedRead { discarded(.timeout) }
    }
}
