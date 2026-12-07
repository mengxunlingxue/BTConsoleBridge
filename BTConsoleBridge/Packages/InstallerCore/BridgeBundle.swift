import CryptoKit
import Darwin
import Foundation
import Security

struct InstallError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    static func system(_ action: String, code: Int32 = errno) -> Self {
        Self("\(action)：\(String(cString: strerror(code)))")
    }
}

struct ObjectID: Equatable {
    let device: dev_t
    let inode: ino_t
    init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
}

func metadata(_ url: URL) throws -> stat? {
    var info = stat()
    if lstat(url.path, &info) == 0 { return info }
    if errno == ENOENT { return nil }
    throw InstallError.system("无法读取 \(url.path)")
}

struct BridgeBundle: Equatable {
    static let filename = "BTConsoleBridge.app"
    static let identifier = "com.btconsole.BTConsoleBridge"
    static let helperID = identifier + ".Agent"
    let version: String
    let digest: String
    let signerTeam: String?
    let object: ObjectID

    init(_ app: URL) throws {
        guard app.isFileURL, app.lastPathComponent == Self.filename,
              let info = try metadata(app), info.st_mode & S_IFMT == S_IFDIR else {
            throw InstallError("所选位置不是有效的 BTConsoleBridge.app：\(app.path)")
        }
        object = ObjectID(info)
        let contents = app.appendingPathComponent("Contents")
        _ = try Self.component(app, ["Contents", "Info.plist"], executable: false)
        let main = try Self.component(app, ["Contents", "MacOS", "BTConsoleBridge"], executable: true)
        let agent = try Self.component(app, ["Contents", "Helpers", "BTConsoleAgent"], executable: true)
        let launch = try Self.component(app, ["Contents", "Library", "LaunchAgents", Self.helperID + ".plist"], executable: false)
        let plist = try Self.plist(contents.appendingPathComponent("Info.plist"))
        guard plist["CFBundlePackageType"] as? String == "APPL", plist["CFBundleIdentifier"] as? String == Self.identifier,
              plist["CFBundleExecutable"] as? String == "BTConsoleBridge",
              let version = plist["CFBundleShortVersionString"] as? String, !version.isEmpty else {
            throw InstallError("应用标识、主程序或版本与 BTConsole Bridge 不匹配")
        }
        self.version = version
        let service = try Self.plist(launch)
        guard service["Label"] as? String == Self.helperID,
              service["BundleProgram"] as? String == "Contents/Helpers/BTConsoleAgent",
              (service["MachServices"] as? [String: Bool])?[Self.helperID] == true else {
            throw InstallError("桥接服务注册信息与 BTConsole Bridge 不匹配")
        }
        signerTeam = try Self.verify(app, identifier: Self.identifier)
        guard try Self.verify(agent, identifier: Self.helperID) == signerTeam else {
            throw InstallError("主应用和桥接服务的签名身份不匹配")
        }
        digest = try Self.digest(main)
    }

    private static func component(_ root: URL, _ names: [String], executable: Bool) throws -> URL {
        var url = root
        for (index, name) in names.enumerated() {
            url.appendPathComponent(name)
            let final = index == names.count - 1
            guard let info = try metadata(url), info.st_mode & S_IFMT == (final ? S_IFREG : S_IFDIR),
                  !final || !executable || access(url.path, X_OK) == 0 else {
                throw InstallError("应用组件缺失、损坏或为符号链接：\(name)")
            }
        }
        return url
    }

    private static func plist(_ url: URL) throws -> [String: Any] {
        guard let result = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any] else {
            throw InstallError("应用配置文件格式不正确")
        }
        return result
    }

    private static func verify(_ url: URL, identifier: String) throws -> String? {
        var code: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard created == errSecSuccess, let code else { throw InstallError("无法读取签名：\(url.lastPathComponent)（\(created)）") }
        var requirement: SecRequirement?
        let createdRequirement = SecRequirementCreateWithString("identifier \"\(identifier)\"" as CFString, [], &requirement)
        guard createdRequirement == errSecSuccess, let requirement else { throw InstallError("无法验证应用标识") }
        let options = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let checked = SecStaticCodeCheckValidity(code, options, requirement)
        guard checked == errSecSuccess else { throw InstallError("代码签名校验失败：\(url.lastPathComponent)（\(checked)）") }
        var info: CFDictionary?
        let result = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        guard result == errSecSuccess, let properties = info as? [String: Any],
              properties[kSecCodeInfoIdentifier as String] as? String == identifier else {
            throw InstallError("代码签名标识与 \(identifier) 不匹配")
        }
        let team = properties[kSecCodeInfoTeamIdentifier as String] as? String
        let flags = (properties[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        guard team != nil || (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0 else {
            throw InstallError("无法识别应用签名身份")
        }
        return team
    }

    static func digest(_ file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
