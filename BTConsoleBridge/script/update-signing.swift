import CryptoKit
import Foundation
import Security

struct SigningError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

typealias SigningKey = Curve25519.Signing.PrivateKey
let keyQuery: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "com.btconsole.BTConsoleBridge.release-signing",
    kSecAttrAccount as String: "ed25519-v1"
]

func privateKey(create: Bool) throws -> SigningKey {
    if !create, let value = ProcessInfo.processInfo.environment["BTCONSOLE_UPDATE_PRIVATE_KEY"] {
        guard let data = Data(base64Encoded: value) else { throw SigningError("Invalid CI signing key.") }
        return try SigningKey(rawRepresentation: data)
    }
    var query = keyQuery
    query[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecSuccess, let data = result as? Data { return try SigningKey(rawRepresentation: data) }
    guard status == errSecItemNotFound && create else {
        throw SigningError("Signing key unavailable in the login keychain (OSStatus \(status)).")
    }
    let key = SigningKey()
    var record = keyQuery
    record[kSecAttrLabel as String] = "BTConsole Bridge release signing"
    record[kSecValueData as String] = key.rawRepresentation
    let saved = SecItemAdd(record as CFDictionary, nil)
    if saved == errSecDuplicateItem { return try privateKey(create: false) }
    guard saved == errSecSuccess else { throw SigningError("Cannot save signing key (OSStatus \(saved)).") }
    return key
}

func digest(_ url: URL) throws -> String {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var hash = SHA256()
    while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

struct Envelope: Codable {
    let payload: Data
    let signature: Data
}

struct Manifest: Codable {
    let product: String
    let version: String
    let build: Int
    let archive: String
    let sha256: String
    let executableSHA256: String
    let dmgSHA256: String
    let sourceRevision: String
    let distribution: String
}

func run(_ args: [String]) throws {
    if args == ["generate-key"] {
        print(try privateKey(create: true).publicKey.rawRepresentation.base64EncodedString())
        return
    }
    guard (args.count == 6 && args[0] == "sign" && ["local", "developer-id"].contains(args[5]))
            || (args.count == 4 && args[0] == "verify") else {
        throw SigningError("Usage: generate-key | sign OUTPUT INFO_PLIST SOURCE_COMMIT EXECUTABLE local|developer-id | verify OUTPUT INFO_PLIST SOURCE_COMMIT")
    }
    let folder = URL(fileURLWithPath: args[1], isDirectory: true)
    let infoData = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    guard let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
          let product = info["CFBundleIdentifier"] as? String, product == "com.btconsole.BTConsoleBridge",
          let version = info["CFBundleShortVersionString"] as? String,
          version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
          let number = info["CFBundleVersion"] as? String, let build = Int(number), build > 0,
          let encoded = info["BTConsoleUpdatePublicKey"] as? String, let bytes = Data(base64Encoded: encoded),
          args[3].range(of: #"\A[0-9a-f]{40}\z"#, options: .regularExpression) != nil else {
        throw SigningError("Invalid release identity, version, public key or Git commit.")
    }
    let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
    let archive = "BTConsoleBridge-\(version).zip"
    let zipURL = folder.appendingPathComponent(archive)
    let dmgURL = folder.appendingPathComponent("BTConsoleBridge-\(version).dmg")
    let manifestURL = folder.appendingPathComponent("update.json")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if args[0] == "sign" {
        let key = try privateKey(create: false)
        guard key.publicKey.rawRepresentation == publicKey.rawRepresentation else {
            throw SigningError("Release key does not match the public key embedded in the app.")
        }
        let manifest = Manifest(product: product, version: version, build: build, archive: archive,
                                sha256: try digest(zipURL), executableSHA256: try digest(URL(fileURLWithPath: args[4])),
                                dmgSHA256: try digest(dmgURL), sourceRevision: args[3], distribution: args[5])
        let body = try encoder.encode(manifest)
        let result = Envelope(payload: body, signature: try key.signature(for: body))
        try encoder.encode(result).write(to: manifestURL, options: .atomic)
    }
    let envelope = try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: manifestURL))
    guard publicKey.isValidSignature(envelope.signature, for: envelope.payload) else {
        throw SigningError("Invalid Ed25519 signature.")
    }
    let manifest = try JSONDecoder().decode(Manifest.self, from: envelope.payload)
    guard manifest.product == product, manifest.version == version, manifest.build == build,
          manifest.sourceRevision == args[3], manifest.archive == archive, ["local", "developer-id"].contains(manifest.distribution),
          manifest.sha256 == (try digest(zipURL)), manifest.dmgSHA256 == (try digest(dmgURL)) else {
        throw SigningError("Signed release metadata, ZIP or DMG differs from its expected value.")
    }
    print("Verified v\(version) build \(build) at \(args[3]).")
}

do { try run(Array(CommandLine.arguments.dropFirst())) }
catch { FileHandle.standardError.write(Data(("Release signing: " + error.localizedDescription + "\n").utf8)); exit(1) }
