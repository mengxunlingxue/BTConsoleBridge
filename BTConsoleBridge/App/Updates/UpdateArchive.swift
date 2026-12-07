import Foundation
import InstallerCore

struct UpdateBundleVersion {
    let version: String
    let build: Int

    init(_ app: URL) throws {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "com.btconsole.BTConsoleBridge",
              let version = plist["CFBundleShortVersionString"] as? String,
              let build = (plist["CFBundleVersion"] as? String).flatMap(Int.init) else {
            throw ReleaseUpdateError("应用的版本信息无效。")
        }
        self.version = version
        self.build = build
    }
}

enum UpdateArchive {
    static func prepare(_ manifest: ReleaseManifest, zip: URL, work: URL, destination: URL,
                        prepareBundle: (URL, URL, String) throws -> BridgeInstallTransaction = BridgeInstallTransaction.prepare(source:destination:expectedSHA256:)) throws -> BridgeInstallTransaction {
        try manifest.verifyArchive(zip)
        let extracted = work.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        let extract = Process()
        extract.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        extract.arguments = ["-x", "-k", zip.path, extracted.path]
        extract.standardOutput = FileHandle.nullDevice
        extract.standardError = FileHandle.nullDevice
        try extract.run()
        extract.waitUntilExit()
        guard extract.terminationStatus == 0 else { throw ReleaseUpdateError("已验证的更新包无法解压。") }
        let source = extracted.appendingPathComponent("BTConsoleBridge.app")
        let payload = try UpdateBundleVersion(source)
        guard payload.version == manifest.version, payload.build == manifest.build else {
            throw ReleaseUpdateError("应用版本与签名清单不符。")
        }
        let transaction = try prepareBundle(source, destination, manifest.executableSHA256)
        // Re-read the installed plist while the destination is locked by this transaction.
        let installed = try UpdateBundleVersion(destination)
        guard manifest.isNewer(than: installed.version, build: installed.build) else {
            throw ReleaseUpdateError("安装位置已有相同或更新的版本。")
        }
        return transaction
    }
}
