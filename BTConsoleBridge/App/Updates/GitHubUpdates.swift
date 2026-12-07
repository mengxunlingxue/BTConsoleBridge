import CryptoKit
import Foundation

struct ReleaseUpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ReleaseManifest: Decodable {
    let product: String
    let version: String
    let build: Int
    let archive: String
    let sha256: String
    let executableSHA256: String

    private struct Envelope: Decodable { let payload: Data; let signature: Data }

    static func verify(_ data: Data, publicKey: Data) throws -> Self {
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        guard key.isValidSignature(envelope.signature, for: envelope.payload) else {
            throw ReleaseUpdateError("更新清单的签名无效。")
        }
        let update = try JSONDecoder().decode(Self.self, from: envelope.payload)
        guard update.product == "com.btconsole.BTConsoleBridge", update.build > 0,
              update.version.range(of: #"\A[0-9]+(\.[0-9]+){1,3}\z"#, options: .regularExpression) != nil,
              update.archive == "BTConsoleBridge-\(update.version).zip",
              [update.sha256, update.executableSHA256].allSatisfy({
                  $0.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil
              }) else { throw ReleaseUpdateError("签名清单中的产品、版本或校验信息无效。") }
        return update
    }

    func isNewer(than version: String, build current: Int) -> Bool {
        build > current && self.version.compare(version, options: .numeric) != .orderedAscending
    }

    func verifyArchive(_ file: URL) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var digest = SHA256()
        while let block = try input.read(upToCount: 256 * 1024), !block.isEmpty { digest.update(data: block) }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw ReleaseUpdateError("下载的更新包未通过 SHA-256 校验。")
        }
    }
}

// Each download has its own delegate. For the latest manifest, remember the tag
// in GitHub's redirect so it can be compared with the signed version.
private final class ReleaseRedirects: NSObject, URLSessionTaskDelegate {
    private let lock = NSLock()
    private var taggedPath: String?
    var manifestPath: String? { lock.withLock { taggedPath } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme == "https", let host = url.host?.lowercased(),
              host == "github.com" || host.hasSuffix(".githubusercontent.com")
        else { completionHandler(nil); return }
        if host == "github.com", url.lastPathComponent == "update.json",
           url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "download" {
            lock.withLock { taggedPath = url.path }
        }
        completionHandler(request)
    }
}

struct GitHubUpdates {
    let releasesPage: URL
    private let session: URLSession

    init(bundle: Bundle = .main, configuration: URLSessionConfiguration = .ephemeral) {
        let repository = bundle.object(forInfoDictionaryKey: "BTConsoleUpdateRepository") as? String
            ?? "mengxunlingxue/BTConsoleBridge"
        releasesPage = URL(string: "https://github.com")!.appendingPathComponent(repository + "/releases")
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        session = URLSession(configuration: configuration)
    }

    private func request(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("BTConsoleBridge", forHTTPHeaderField: "User-Agent")
        return req
    }

    private func validate(_ response: URLResponse, file: URL) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ReleaseUpdateError("未收到有效的 HTTP 响应。")
        }
        let status = http.statusCode
        switch status {
        case 200: return
        case 404: throw ReleaseUpdateError("GitHub 上找不到公开发行版或对应的更新文件。")
        case 403, 429:
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
            let exhausted = http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
            guard status == 429 || exhausted || retryAfter != nil || isRateLimitMessage(file) else {
                throw ReleaseUpdateError("更新下载请求被拒绝（HTTP 403）。可从 GitHub 发行页手动下载。")
            }
            let seconds = retryAfter.flatMap(TimeInterval.init)
            let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init)
            let retryDate = seconds.map { Date(timeIntervalSinceNow: $0) } ?? reset.map(Date.init(timeIntervalSince1970:))
            if let retryDate, retryDate.timeIntervalSinceNow > 0 {
                throw ReleaseUpdateError("更新请求已被限流（HTTP \(status)），请在 \(retryDate.formatted(date: .abbreviated, time: .standard)) 后重试。")
            }
            throw ReleaseUpdateError("更新请求已被限流（HTTP \(status)），请稍后重试。")
        default: throw ReleaseUpdateError("GitHub 更新服务响应异常（HTTP \(status)）。")
        }
    }

    private func isRateLimitMessage(_ file: URL) -> Bool {
        struct ErrorBody: Decodable { let message: String }
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024,
              let data = try? Data(contentsOf: file),
              let body = try? JSONDecoder().decode(ErrorBody.self, from: data) else { return false }
        let message = body.message.lowercased()
        return message.contains("api rate limit exceeded") || message.contains("secondary rate limit")
    }

    func latest(publicKey: Data) async throws -> (ReleaseManifest, URL) {
        let latest = releasesPage.appendingPathComponent("latest/download/update.json")
        let redirects = ReleaseRedirects()
        let (file, response) = try await session.download(for: request(latest), delegate: redirects)
        defer { try? FileManager.default.removeItem(at: file) }
        try validate(response, file: file)
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1024 * 1024 else {
            throw ReleaseUpdateError("更新清单超出可读取范围。")
        }
        let signed = try ReleaseManifest.verify(Data(contentsOf: file), publicKey: publicKey)
        let tag = releasesPage.appendingPathComponent("download/v" + signed.version)
        if let path = redirects.manifestPath, path != tag.appendingPathComponent("update.json").path {
            throw ReleaseUpdateError("发布标签与签名清单中的版本不一致。")
        }
        return (signed, tag.appendingPathComponent(signed.archive))
    }

    func download(_ asset: URL, to target: URL) async throws {
        let (temp, response) = try await session.download(for: request(asset), delegate: ReleaseRedirects())
        defer { try? FileManager.default.removeItem(at: temp) }
        try validate(response, file: temp)
        try FileManager.default.moveItem(at: temp, to: target)
    }
}
