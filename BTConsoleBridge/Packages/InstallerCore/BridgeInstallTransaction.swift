import Darwin
import Foundation

private final class Directory {
    let url: URL
    let fd: Int32
    let identity: ObjectID

    init(_ url: URL) throws {
        self.url = url
        let handle = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { throw InstallError.system("无法打开目录 \(url.path)") }
        var info = stat()
        guard fstat(handle, &info) == 0 else {
            let error = InstallError.system("无法确认目录")
            close(handle)
            throw error
        }
        fd = handle
        identity = ObjectID(info)
    }

    func check() throws {
        guard let info = try metadata(url), info.st_mode & S_IFMT == S_IFDIR, ObjectID(info) == identity else {
            throw InstallError("安装目录已被移动或替换：\(url.path)")
        }
    }
    deinit { close(fd) }
}

/// Source and target identities were verified, but the selected installation directory cannot be written.
public struct InstallerDestinationPermissionError: LocalizedError {
    public let directory: URL
    public let code: Int32
    public var errorDescription: String? { "没有权限在 \(directory.path) 安装或替换应用：\(String(cString: strerror(code)))" }

    fileprivate static func classify(_ code: Int32, directory: URL) -> Self? {
        [EACCES, EPERM, EROFS].contains(code) ? Self(directory: directory, code: code) : nil
    }
}

/// Synchronous steps of one app-bundle installation. The caller owns service shutdown and activation.
public final class BridgeInstallTransaction {
    public let destination: URL
    public let replacingExisting: Bool
    public let recoveryDirectory: URL
    private let parent: Directory
    private let staging: Directory
    private let previous: BridgeBundle?
    private let staged: BridgeBundle
    private var stagedURL: URL { recoveryDirectory.appendingPathComponent(BridgeBundle.filename) }
    private enum Phase { case prepared, installed, finished }
    private var phase = Phase.prepared

    private init(destination: URL, parent: Directory, staging: Directory, previous: BridgeBundle?, staged: BridgeBundle) {
        self.destination = destination
        self.parent = parent
        self.staging = staging
        self.previous = previous
        self.staged = staged
        replacingExisting = previous != nil
        recoveryDirectory = staging.url
    }

    /// Validates this application's bundle structure and signatures, returning its display version.
    public static func validate(at app: URL) throws -> String { try BridgeBundle(app).version }

    public static func prepare(source: URL, destination: URL, expectedSHA256: String) throws -> BridgeInstallTransaction {
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let systemApps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        return try prepare(source: source, destination: destination, expectedSHA256: expectedSHA256,
                           allowedDirectories: [systemApps, userApps], creatableDirectory: userApps)
    }

    // Tests run the same copy, signature checks and atomic renames in a temporary Applications folder.
    static func prepare(source: URL, destination: URL, expectedSHA256: String,
                        allowedDirectories: [URL], creatableDirectory: URL? = nil) throws -> BridgeInstallTransaction {
        guard source.isFileURL, destination.isFileURL, destination.lastPathComponent == BridgeBundle.filename,
              let root = allowedDirectories.first(where: { $0.appendingPathComponent(BridgeBundle.filename).path == destination.path })
        else { throw InstallError("请选择系统或当前用户的 Applications 目录") }
        let payload = try BridgeBundle(source)
        guard payload.digest == expectedSHA256.lowercased() else { throw InstallError("待安装应用与安装器签名中记录的版本摘要不符") }
        if root.path == creatableDirectory?.path, try metadata(root) == nil,
           mkdir(root.path, 0o755) != 0 && errno != EEXIST { throw InstallError.system("无法创建当前用户的 Applications 目录") }
        let parent = try Directory(root)
        guard flock(parent.fd, LOCK_EX | LOCK_NB) == 0 else { throw InstallError.system("安装目录正被占用或无法锁定") }
        let existing = try metadata(destination) == nil ? nil : try BridgeBundle(destination)
        if let existing {
            guard existing.object != payload.object else { throw InstallError("安装源和目标指向同一份应用") }
            if let previousTeam = existing.signerTeam, previousTeam != payload.signerTeam {
                throw InstallError("已安装应用的开发者签名与新版本不匹配")
            }
        }
        let name = ".BTConsoleBridge-install-" + UUID().uuidString
        guard mkdirat(parent.fd, name, 0o700) == 0 else {
            let reason = errno
            if let permission = InstallerDestinationPermissionError.classify(reason, directory: root) { throw permission }
            throw InstallError.system("无法在 \(root.path) 创建安装暂存目录", code: reason)
        }
        let temp = root.appendingPathComponent(name, isDirectory: true)
        let stage = try Directory(temp)
        let copy = temp.appendingPathComponent(BridgeBundle.filename)
        do {
            try FileManager.default.copyItem(at: source, to: copy)
            let copied = try BridgeBundle(copy)
            guard copied.digest == payload.digest, copied.signerTeam == payload.signerTeam else {
                throw InstallError("暂存副本校验失败")
            }
            return BridgeInstallTransaction(destination: destination, parent: parent, staging: stage, previous: existing, staged: copied)
        } catch {
            // Only this freshly created directory can contain a partial copy. Never follow a replaced directory.
            if (try? stage.check()) != nil, (try? parent.check()) != nil {
                if (try? metadata(copy)) != nil { try? FileManager.default.removeItem(at: copy) }
                _ = unlinkat(parent.fd, name, AT_REMOVEDIR)
            }
            throw error
        }
    }

    public func install() throws {
        guard phase == .prepared else { throw InstallError("安装事务状态已改变") }
        try checkDirectories()
        guard try BridgeBundle(stagedURL) == staged else { throw InstallError("暂存应用在安装前已改变") }
        if let previous {
            guard try BridgeBundle(destination) == previous else { throw InstallError("已安装应用在准备后发生变化") }
            try rename(staging, parent, flags: UInt32(RENAME_SWAP), initialInstall: true)
        } else {
            try rename(staging, parent, flags: UInt32(RENAME_EXCL), initialInstall: true)
        }
        phase = .installed
        // Catch destination changes concurrent with the rename, preserving any unexpectedly displaced item.
        do {
            guard try BridgeBundle(destination) == staged else { throw InstallError("安装后的应用校验失败") }
            if let previous, try BridgeBundle(stagedURL) != previous { throw InstallError("被替换的应用与已检查版本不一致") }
        } catch {
            do { try undoRename(); phase = .prepared }
            catch let recoveryError { throw InstallError("安装校验失败，无法自动恢复：\(recoveryError.localizedDescription)；已保留 \(recoveryDirectory.path)") }
            throw error
        }
    }

    /// Keep the validated application at its destination and release the transaction.
    public func commit() throws {
        guard phase == .installed else { throw InstallError("没有等待确认的安装") }
        try checkDirectories()
        guard try BridgeBundle(destination) == staged else { throw InstallError("已安装的应用发生变化，保留原版本副本") }
        if let previous, try BridgeBundle(stagedURL) != previous { throw InstallError("原版本副本已变更，已保留暂存目录") }
        phase = .finished
        defer { flock(parent.fd, LOCK_UN) }
        do { try removeStaging(expected: previous?.object) }
        catch { throw InstallError("新版已安装，暂存目录需要清理：\(recoveryDirectory.path)（\(error.localizedDescription)）") }
    }

    /// Finder may need to open a freshly installed app interactively. A failed
    /// upgrade instead keeps the previously usable application at this path.
    public func recoverFromLaunchFailure() throws {
        if replacingExisting { try rollback() }
        else { try commit() }
    }

    /// Safe before or after install. If other software replaced the installed app, leave both copies intact.
    public func rollback() throws {
        guard phase != .finished else { return }
        try checkDirectories()
        if phase == .installed {
            guard try BridgeBundle(destination) == staged else { throw InstallError("目标应用已改变，已保留副本：\(recoveryDirectory.path)") }
            if let previous, try BridgeBundle(stagedURL) != previous { throw InstallError("原应用副本已改变，无法自动恢复：\(recoveryDirectory.path)") }
            try undoRename()
        }
        phase = .finished
        defer { flock(parent.fd, LOCK_UN) }
        try removeStaging(expected: staged.object)
    }

    private func checkDirectories() throws { try parent.check(); try staging.check() }

    private func rename(_ from: Directory, _ to: Directory, flags: UInt32, initialInstall: Bool = false) throws {
        guard renameatx_np(from.fd, BridgeBundle.filename, to.fd, BridgeBundle.filename, flags) == 0 else {
            let reason = errno
            if initialInstall, let permission = InstallerDestinationPermissionError.classify(reason, directory: parent.url) {
                throw permission
            }
            throw InstallError.system("无法原子替换应用", code: reason)
        }
    }

    private func undoRename() throws {
        // Verify the installed object before undoing; do not move away a concurrently installed third-party bundle.
        guard let info = try metadata(destination), ObjectID(info) == staged.object else {
            throw InstallError("目标应用已被其他操作替换")
        }
        try rename(parent, staging, flags: previous == nil ? UInt32(RENAME_EXCL) : UInt32(RENAME_SWAP))
    }

    private func removeStaging(expected: ObjectID?) throws {
        try checkDirectories()
        if let info = try metadata(stagedURL) {
            guard let expected, ObjectID(info) == expected else { throw InstallError("暂存目录含有未预期的文件") }
            try FileManager.default.removeItem(at: stagedURL)
        }
        guard unlinkat(parent.fd, recoveryDirectory.lastPathComponent, AT_REMOVEDIR) == 0 else {
            throw InstallError.system("无法清理暂存目录")
        }
    }

    deinit {
        // Preserve the old bundle when the caller exits after install but before commit.
        if phase == .prepared { try? removeStaging(expected: staged.object) }
    }
}
