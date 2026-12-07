import Foundation
import Darwin
#if !INSTALLER_STANDALONE
@testable import InstallerCore
import XCTest
#endif

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private enum InstallerChecks {
    static let files = FileManager.default
    static func expect(_ message: String, _ condition: @autoclosure () throws -> Bool) throws {
        if try !condition() { throw CheckFailure(message) }
    }

    static func rejected(_ message: String, _ action: () throws -> Void) throws {
        do { try action() }
        catch { return }
        throw CheckFailure(message)
    }

    static func setupFolder(_ url: URL) throws {
        try files.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func sign(_ path: URL, identifier: String? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        var args = ["--force", "--sign", "-", "--timestamp=none"]
        if let identifier { args += ["--identifier", identifier] }
        process.arguments = args + [path.path]
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        try expect("Failed to sign test fixture", process.terminationStatus == 0)
    }

    static func fixture(_ directory: URL, version: String, identifier: String = BridgeBundle.identifier,
                        signed: Bool = true) throws -> URL {
        let app = directory.appendingPathComponent(BridgeBundle.filename, isDirectory: true)
        let contents = app.appendingPathComponent("Contents")
        for path in ["MacOS", "Helpers", "Library/LaunchAgents"] { try setupFolder(contents.appendingPathComponent(path)) }
        let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL",
                                   "CFBundleExecutable": "BTConsoleBridge", "CFBundleVersion": version,
                                   "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let service: [String: Any] = ["Label": BridgeBundle.helperID, "BundleProgram": "Contents/Helpers/BTConsoleAgent",
                                      "MachServices": [BridgeBundle.helperID: true]]
        try PropertyListSerialization.data(fromPropertyList: service, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Library/LaunchAgents/" + BridgeBundle.helperID + ".plist"))
        let binary = URL(fileURLWithPath: "/usr/bin/true")
        let helper = contents.appendingPathComponent("Helpers/BTConsoleAgent")
        try files.copyItem(at: binary, to: helper)
        try files.copyItem(at: binary, to: contents.appendingPathComponent("MacOS/BTConsoleBridge"))
        if signed {
            try sign(helper, identifier: BridgeBundle.helperID)
            try sign(app)
        }
        return app
    }

    static func run(old: URL? = nil, new: URL? = nil) throws {
        let base = files.temporaryDirectory.appendingPathComponent("BTConsoleInstallerChecks-" + UUID().uuidString)
        try setupFolder(base)
        defer { try? files.removeItem(at: base) }
        let oldApp = try old ?? fixture(base.appendingPathComponent("Old"), version: "1.0")
        let newApp = try new ?? fixture(base.appendingPathComponent("New"), version: "2.0")
        let apps = base.appendingPathComponent("Applications")
        try setupFolder(apps)
        let target = apps.appendingPathComponent(BridgeBundle.filename)
        let oldInfo = try BridgeBundle(oldApp), newInfo = try BridgeBundle(newApp)
        func prepare(_ source: URL = newApp, pin: String = newInfo.digest) throws -> BridgeInstallTransaction {
            try BridgeInstallTransaction.prepare(source: source, destination: target, expectedSHA256: pin, allowedDirectories: [apps])
        }
        func readDigest(_ app: URL) throws -> String { try BridgeBundle(app).digest }
        let settings = base.appendingPathComponent("unrelated.json")
        try Data("unchanged".utf8).write(to: settings)

        try rejected("Destination allowlist accepted unrelated path") {
            _ = try BridgeInstallTransaction.prepare(source: newApp, destination: target, expectedSHA256: newInfo.digest)
        }
        try rejected("Tampered package pin accepted") { _ = try prepare(pin: String(repeating: "0", count: 64)) }

        let linked = base.appendingPathComponent("linkedApplications")
        try files.createSymbolicLink(at: linked, withDestinationURL: apps)
        try rejected("Followed a symlink in the destination Applications directory") {
            _ = try BridgeInstallTransaction.prepare(source: newApp, destination: linked.appendingPathComponent(BridgeBundle.filename),
                                                     expectedSHA256: newInfo.digest, allowedDirectories: [linked])
        }
        if geteuid() != 0 {
            let protected = base.appendingPathComponent("Protected")
            try setupFolder(protected)
            try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: protected.path)
            defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: protected.path) }
            do {
                _ = try BridgeInstallTransaction.prepare(source: newApp, destination: protected.appendingPathComponent(BridgeBundle.filename),
                                                         expectedSHA256: newInfo.digest, allowedDirectories: [protected])
                throw CheckFailure("Wrote into a protected destination")
            } catch let error as InstallerDestinationPermissionError {
                try expect("Wrong permission failure classification", [EACCES, EPERM, EROFS].contains(error.code))
            }
            do {
                _ = try BridgeInstallTransaction.prepare(source: newApp, destination: protected.appendingPathComponent(BridgeBundle.filename),
                                                         expectedSHA256: "incorrect", allowedDirectories: [protected])
                throw CheckFailure("Invalid payload accepted")
            } catch is InstallError {
                // Manual replacement must not be offered on authenticity failure.
            }
            try expect("Permission failure left staging files", try files.contentsOfDirectory(atPath: protected.path).isEmpty)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: protected.path)
            let restrictedTarget = protected.appendingPathComponent(BridgeBundle.filename)
            for isUpdate in [false, true] {
                if isUpdate { try files.copyItem(at: oldApp, to: restrictedTarget) }
                let pending = try BridgeInstallTransaction.prepare(source: newApp, destination: restrictedTarget,
                                                                  expectedSHA256: newInfo.digest, allowedDirectories: [protected])
                try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: protected.path)
                do {
                    try pending.install()
                    throw CheckFailure("Unauthorized first rename succeeded")
                } catch let error as InstallerDestinationPermissionError {
                    try expect("Initial atomic rename returned wrong error", [EACCES, EPERM, EROFS].contains(error.code))
                }
                try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: protected.path)
                try pending.rollback()
                if isUpdate {
                    try expect("Denied update modified old app", try readDigest(restrictedTarget) == oldInfo.digest)
                } else { try expect("Denied install published fresh target", !files.fileExists(atPath: restrictedTarget.path)) }
            }
        }
        let prepared = try prepare()
        try expect("Fresh target appeared during preparation", !files.fileExists(atPath: target.path))
        try rejected("Accepted concurrent transaction") { _ = try prepare() }
        try prepared.rollback()
        try expect("Rollback before install left a stage", !files.fileExists(atPath: prepared.recoveryDirectory.path))

        let fresh = try prepare()
        try fresh.install()
        try expect("Fresh install digest", try readDigest(target) == newInfo.digest)
        try fresh.rollback()
        try expect("Fresh rollback retained a live target", !files.fileExists(atPath: target.path))

        let blockedFirstOpen = try prepare()
        try blockedFirstOpen.install()
        try blockedFirstOpen.recoverFromLaunchFailure()
        try expect("First-open refusal lost the installed app needed for Finder approval", try readDigest(target) == newInfo.digest)
        try expect("First-open refusal retained staging files", !files.fileExists(atPath: blockedFirstOpen.recoveryDirectory.path))
        try files.removeItem(at: target)

        try files.copyItem(at: oldApp, to: target)
        let update = try prepare()
        let originalFile = try BridgeBundle(target)
        try expect("Update not identified", update.replacingExisting && originalFile.digest == oldInfo.digest)
        try update.install()
        try expect("Atomic replacement digest", try readDigest(target) == newInfo.digest)
        try update.recoverFromLaunchFailure()
        try expect("Original bundle inode or digest not restored", try BridgeBundle(target) == originalFile)

        let finish = try prepare()
        try finish.install()
        try finish.commit()
        try expect("Committed update missing", try readDigest(target) == newInfo.digest)
        try expect("Committed update retained stage", !files.fileExists(atPath: finish.recoveryDirectory.path))
        try finish.rollback()
        try expect("Late callback changed a committed bundle", try readDigest(target) == newInfo.digest)

        let changed = try prepare(oldApp, pin: oldInfo.digest)
        let occupant = base.appendingPathComponent("moved-before-install.app")
        try files.moveItem(at: target, to: occupant)
        try Data("other file".utf8).write(to: target)
        try rejected("Replaced a target changed after prepare") { try changed.install() }
        try changed.rollback()
        try expect("Overwrote unexpected file", try Data(contentsOf: target) == Data("other file".utf8))
        try files.removeItem(at: target)
        try files.createSymbolicLink(at: target, withDestinationURL: occupant)
        try rejected("Followed target symlink") { _ = try prepare() }
        try files.removeItem(at: target)
        try files.moveItem(at: occupant, to: target)

        do {
            let conflict = try prepare(oldApp, pin: oldInfo.digest)
            try conflict.install()
            try files.moveItem(at: target, to: occupant)
            try Data("preserve me".utf8).write(to: target)
            try rejected("Rollback touched an unexpected target") { try conflict.rollback() }
            try expect("Conflicting rollback removed destination", try Data(contentsOf: target) == Data("preserve me".utf8))
            try expect("Conflicting rollback removed previous app", try readDigest(conflict.recoveryDirectory.appendingPathComponent(BridgeBundle.filename)) == newInfo.digest)
        }
        try files.removeItem(at: target)
        try files.moveItem(at: occupant, to: target)
        try expect("Settings or unrelated file changed", try Data(contentsOf: settings) == Data("unchanged".utf8))

        let unsigned = try fixture(base.appendingPathComponent("Unsigned"), version: "3.0", signed: false)
        try rejected("Unsigned source accepted") { _ = try prepare(unsigned) }
        let foreign = try fixture(base.appendingPathComponent("Foreign"), version: "3.0", identifier: "test.unrelated.application")
        try rejected("Foreign signed source accepted") { _ = try prepare(foreign) }
        let wrongHelper = try fixture(base.appendingPathComponent("WrongHelper"), version: "1.0")
        try sign(wrongHelper.appendingPathComponent("Contents/Helpers/BTConsoleAgent"), identifier: "test.other.helper")
        try sign(wrongHelper)
        try rejected("Valid signature on an unrelated helper accepted") { _ = try BridgeInstallTransaction.validate(at: wrongHelper) }
        let preserved = base.appendingPathComponent("preserved-old.app")
        try files.moveItem(at: target, to: preserved)
        try files.copyItem(at: foreign, to: target)
        try rejected("Replaced a different signed application") { _ = try prepare() }
        try expect("Removed unrelated application", files.fileExists(atPath: target.appendingPathComponent("Contents/Info.plist").path))
        try files.removeItem(at: target)
        try files.moveItem(at: preserved, to: target)
        let tampered = try fixture(base.appendingPathComponent("Tampered"), version: "3.0")
        let agent = tampered.appendingPathComponent("Contents/Library/LaunchAgents/" + BridgeBundle.helperID + ".plist")
        let handle = try FileHandle(forWritingTo: agent)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8)); try handle.close()
        try rejected("Modified sealed resource was accepted") { _ = try BridgeInstallTransaction.validate(at: tampered) }
        try expect("Failed validation changed existing application", try readDigest(target) == oldInfo.digest)
        print("PASS: temporary app install \(oldInfo.version) → \(newInfo.version), rollback, fresh install, identity, seals, pin, conflicts, cleanup")
    }
}

#if INSTALLER_STANDALONE
@main private struct Runner {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty { try InstallerChecks.run() }
        else if args.count == 2 {
            try InstallerChecks.run(old: URL(fileURLWithPath: args[0]), new: URL(fileURLWithPath: args[1]))
        } else { throw CheckFailure("Expected old.app and new.app, or no arguments") }
    }
}
#else
final class InstallerCoreTests: XCTestCase {
    func testFilesystemTransaction() throws { try InstallerChecks.run() }
}
#endif
