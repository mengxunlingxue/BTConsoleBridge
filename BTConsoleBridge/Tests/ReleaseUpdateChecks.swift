import CryptoKit
import Foundation
@testable import InstallerCore

private final class ReleaseHTTPFixture: URLProtocol {
    struct Reply {
        let url: URL
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
    }

    private static let lock = NSLock()
    private static var replies: [Reply] = []

    static func expect(_ next: [Reply]) {
        lock.withLock {
            precondition(replies.isEmpty, "Expected release request never arrived")
            replies = next
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply = Self.lock.withLock {
            precondition(!Self.replies.isEmpty, "Unexpected release request")
            return Self.replies.removeFirst()
        }
        precondition(request.url == reply.url && request.httpMethod == "GET", "Unexpected release endpoint")
        precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
        precondition(request.value(forHTTPHeaderField: "Cookie") == nil)
        let response = HTTPURLResponse(url: reply.url, statusCode: reply.status,
                                       httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        if reply.status == 302, let location = reply.headers["Location"] {
            let redirect = URLRequest(url: URL(string: location)!)
            client?.urlProtocol(self, wasRedirectedTo: redirect, redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main private enum ReleaseUpdateChecks {
    static let version = "1.2.0"
    static let digest = String(repeating: "0", count: 64)

    static func denied(_ operation: () throws -> Void) {
        do { try operation(); preconditionFailure("Unexpectedly accepted an invalid update") } catch {}
    }

    static func manifest(version: String, build: Int, sha: String, executable: String) throws -> (Data, Data) {
        let key = Curve25519.Signing.PrivateKey()
        let payload = try JSONSerialization.data(withJSONObject: [
            "product": "com.btconsole.BTConsoleBridge", "version": version, "build": build,
            "archive": "BTConsoleBridge-\(version).zip", "sha256": sha, "executableSHA256": executable
        ])
        let envelope = try JSONSerialization.data(withJSONObject: [
            "payload": payload.base64EncodedString(), "signature": key.signature(for: payload).base64EncodedString()
        ])
        return (envelope, key.publicKey.rawRepresentation)
    }

    static func run(_ executable: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        precondition(p.terminationStatus == 0)
    }

    static func main() async throws {
        let (data, key) = try manifest(version: version, build: 3, sha: digest, executable: digest)
        let signed = try ReleaseManifest.verify(data, publicKey: key)
        precondition(signed.isNewer(than: "1.1.9", build: 2))
        precondition(!signed.isNewer(than: "1.12.0", build: 2))
        precondition(!signed.isNewer(than: version, build: 3))
        denied { _ = try ReleaseManifest.verify(data, publicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation) }
        var swapped = try JSONSerialization.jsonObject(with: data) as! [String: String]
        swapped["payload"] = Data("{}".utf8).base64EncodedString()
        let altered = try JSONSerialization.data(withJSONObject: swapped)
        denied { _ = try ReleaseManifest.verify(altered, publicKey: key) }
        let (unsafe, alternate) = try manifest(version: "../1.2.0", build: 4, sha: digest, executable: digest)
        denied { _ = try ReleaseManifest.verify(unsafe, publicKey: alternate) }
        print("PASS: release signature, publisher key, safe asset name, build and marketing version ordering")
        try await checkPublicDownloads()
        if CommandLine.arguments.count == 3 {
            try checkArchive(old: URL(fileURLWithPath: CommandLine.arguments[1]), new: URL(fileURLWithPath: CommandLine.arguments[2]))
        }
    }

    static func checkPublicDownloads() async throws {
        let releases = URL(string: "https://github.com/mengxunlingxue/BTConsoleBridge/releases")!
        let latest = releases.appendingPathComponent("latest/download/update.json")
        let archive = releases.appendingPathComponent("download/v\(version)/BTConsoleBridge-\(version).zip")
        let bytes = Data("signed fixture archive".utf8)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let (envelope, key) = try manifest(version: version, build: 3, sha: sha, executable: digest)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseHTTPFixture.self]
        let client = GitHubUpdates(configuration: config)

        let taggedManifest = archive.deletingLastPathComponent().appendingPathComponent("update.json")
        let cdn = URL(string: "https://release-assets.githubusercontent.com/fixture/manifest")!
        ReleaseHTTPFixture.expect([
            .init(url: latest, status: 302, headers: ["Location": taggedManifest.absoluteString]),
            .init(url: taggedManifest, status: 302, headers: ["Location": cdn.absoluteString]),
            .init(url: cdn, body: envelope),
            .init(url: archive, body: bytes)
        ])
        let (signed, asset) = try await client.latest(publicKey: key)
        precondition(signed.version == version && asset == archive)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: target) }
        try await client.download(asset, to: target)
        try signed.verifyArchive(target)

        let otherTag = releases.appendingPathComponent("download/v9.9.9/update.json")
        ReleaseHTTPFixture.expect([
            .init(url: latest, status: 302, headers: ["Location": otherTag.absoluteString]),
            .init(url: otherTag, body: envelope)
        ])
        do {
            _ = try await client.latest(publicKey: key)
            preconditionFailure("Accepted a signed manifest under a different release tag")
        } catch let error as ReleaseUpdateError {
            precondition(error.localizedDescription.contains("标签"))
        }

        func failure(_ reply: ReleaseHTTPFixture.Reply, key expectedKey: Data) async throws -> String {
            ReleaseHTTPFixture.expect([reply])
            do {
                _ = try await client.latest(publicKey: expectedKey)
                preconditionFailure("Accepted an invalid release response")
            } catch let error as ReleaseUpdateError {
                return error.localizedDescription
            }
        }
        let wrongKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let signatureFailure = try await failure(.init(url: latest, body: envelope), key: wrongKey)
        precondition(signatureFailure.contains("签名"))

        func statusMessage(_ status: Int, _ headers: [String: String] = [:], body: String = "") async throws -> String {
            let message = try await failure(.init(url: latest, status: status, headers: headers, body: Data(body.utf8)), key: key)
            precondition(message.contains(String(status)))
            return message
        }
        let forbidden = try await statusMessage(403)
        let quotaRemaining = try await statusMessage(403, ["X-RateLimit-Remaining": "5"])
        let htmlBlock = try await statusMessage(403, body: "<html>Forbidden by proxy</html>")
        let quotaUsed = try await statusMessage(403, ["X-RateLimit-Remaining": "0"])
        let retryAfter = try await statusMessage(403, ["Retry-After": "60"])
        let secondary = try await statusMessage(403, body: #"{"message":"You have exceeded a secondary rate limit."}"#)
        let tooManyRequests = try await statusMessage(429)
        for message in [forbidden, quotaRemaining, htmlBlock] {
            precondition(message.contains("拒绝") && !message.contains("限流"))
        }
        for message in [quotaUsed, retryAfter, secondary, tooManyRequests] {
            precondition(message.contains("限流"))
        }

        try FileManager.default.removeItem(at: target)
        ReleaseHTTPFixture.expect([.init(url: archive, status: 403, body: Data("Forbidden".utf8))])
        do {
            try await client.download(asset, to: target)
            preconditionFailure("Saved a rejected download")
        } catch let error as ReleaseUpdateError {
            precondition(error.localizedDescription.contains("403"))
            precondition(!FileManager.default.fileExists(atPath: target.path))
        }
        ReleaseHTTPFixture.expect([])
        print("PASS: anonymous public release downloads, version-pinned ZIP, signature and distinct forbidden/rate-limit responses")
    }

    static func checkArchive(old: URL, new: URL) throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("BTConsoleReleaseChecks-" + UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        func temporaryDirectory(_ name: String) throws -> URL {
            let dir = base.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let apps = try temporaryDirectory("Applications")
        let target = apps.appendingPathComponent("BTConsoleBridge.app")
        try fm.copyItem(at: old, to: target)
        let older = try UpdateBundleVersion(target)
        let newer = try UpdateBundleVersion(new)
        let archive = base.appendingPathComponent("full.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", new.path, archive.path])
        let sha = try BridgeBundle.digest(archive)
        let exec = try BridgeBundle(new).digest
        let (envelope, key) = try manifest(version: newer.version, build: newer.build, sha: sha, executable: exec)
        let signed = try ReleaseManifest.verify(envelope, publicKey: key)
        func prepare(_ manifest: ReleaseManifest) throws -> BridgeInstallTransaction {
            let work = try temporaryDirectory(UUID().uuidString)
            return try UpdateArchive.prepare(manifest, zip: archive, work: work, destination: target) {
                try BridgeInstallTransaction.prepare(source: $0, destination: $1, expectedSHA256: $2, allowedDirectories: [apps])
            }
        }
        let mismatch = ReleaseManifest(product: signed.product, version: "999.0", build: newer.build + 1, archive: signed.archive,
                                      sha256: sha, executableSHA256: exec)
        denied { _ = try prepare(mismatch) }
        let rollback = try prepare(signed)
        try rollback.install()
        try rollback.rollback()
        let restored = try UpdateBundleVersion(target)
        precondition(restored.build == older.build)
        let current = try prepare(signed)
        try current.install()
        try current.commit()
        let updated = try UpdateBundleVersion(target)
        precondition(updated.build == newer.build)
        denied { _ = try prepare(signed) }
        let sameFolder = try fm.contentsOfDirectory(atPath: apps.path)
        precondition(sameFolder == ["BTConsoleBridge.app"])
        let write = try FileHandle(forWritingTo: archive)
        try write.write(contentsOf: Data([0xff])); try write.close()
        denied { _ = try prepare(signed) }
        print("PASS: signed update archive \(older.version) → \(newer.version), rollback and install, version mismatch, stale build, cleanup and changed ZIP")
    }
}
