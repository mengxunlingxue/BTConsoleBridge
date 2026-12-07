import AppKit
import InstallerCore
import SwiftUI

@MainActor
final class BridgeUpdater: ObservableObject {
    static let shared = BridgeUpdater()
    @Published var checkOnLaunch: Bool {
        didSet { preferences.set(checkOnLaunch, forKey: Self.checkKey) }
    }
    @Published var installAutomatically: Bool {
        didSet {
            preferences.set(installAutomatically, forKey: Self.installKey)
            if !installAutomatically { automaticDownload?.cancel() }
            scheduleInstallation()
        }
    }
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var hasUpdate = false
    @Published private(set) var manualDownloadPage: URL?

    private static let checkKey = "checkForUpdatesOnLaunch"
    private static let installKey = "installUpdatesAutomatically"
    private let releases: GitHubUpdates
    private let preferences: UserDefaults
    private let bundle: Bundle
    private weak var bridge: BridgeModel?
    private var candidate: (ReleaseManifest, URL)?
    private var pending: Task<Void, Never>?
    private var automaticDownload: Task<Void, Never>?

    init(preferences: UserDefaults = .standard, bundle: Bundle = .main) {
        self.preferences = preferences
        self.bundle = bundle
        self.releases = GitHubUpdates(bundle: bundle)
        preferences.register(defaults: [Self.checkKey: true, Self.installKey: false])
        checkOnLaunch = preferences.bool(forKey: Self.checkKey)
        installAutomatically = preferences.bool(forKey: Self.installKey)
    }

    func start(bridge: BridgeModel) {
        self.bridge = bridge
        if checkOnLaunch { check() }
    }

    func check() {
        guard !busy else { return }
        pending?.cancel()
        candidate = nil
        manualDownloadPage = nil
        hasUpdate = false
        status = "正在检查更新…"
        busy = true
        Task {
            defer { busy = false; scheduleInstallation() }
            do {
                guard let key = (bundle.object(forInfoDictionaryKey: "BTConsoleUpdatePublicKey") as? String)
                    .flatMap({ Data(base64Encoded: $0) }), key.count == 32 else {
                    throw ReleaseUpdateError("此构建缺少有效的更新公钥。")
                }
                let found = try await releases.latest(publicKey: key)
                let installed = try UpdateBundleVersion(bundle.bundleURL)
                if found.0.isNewer(than: installed.version, build: installed.build) {
                    candidate = found
                    hasUpdate = true
                    status = installAutomatically ? "发现更新，等待桥接空闲后安装。" : "有可用更新。"
                } else { status = "已是最新版本。" }
            } catch {
                status = error.localizedDescription
                manualDownloadPage = releases.releasesPage
            }
        }
    }

    private func scheduleInstallation() {
        pending?.cancel()
        pending = nil
        guard installAutomatically, !busy, hasUpdate else { return }
        pending = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.installAutomatically, self.hasUpdate else { return }
                if self.bridge?.idleForAutomaticUpdate == true {
                    self.install(automatic: true)
                    return
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    func install(automatic: Bool = false) {
        guard !busy, let bridge, let (manifest, asset) = candidate else { return }
        busy = true
        manualDownloadPage = nil
        pending?.cancel()
        pending = nil
        status = "正在下载并校验更新…"
        let installation = Task {
            defer { busy = false; automaticDownload = nil }
            let files = FileManager.default
            let folder = files.temporaryDirectory.appendingPathComponent("BTConsoleUpdate-" + UUID().uuidString)
            do {
                try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? files.removeItem(at: folder) }
                let archive = folder.appendingPathComponent(manifest.archive)
                try await releases.download(asset, to: archive)
                try Task.checkCancellation()
                let target = bundle.bundleURL.standardizedFileURL
                let transaction = try await Task.detached(priority: .utility) {
                    try UpdateArchive.prepare(manifest, zip: archive, work: folder, destination: target)
                }.value
                try Task.checkCancellation()
                if automatic && (!installAutomatically || !bridge.idleForAutomaticUpdate) {
                    status = "更新已就绪，等待安装。"
                    busy = false
                    scheduleInstallation()
                    return
                }
                automaticDownload = nil
                status = "正在安装更新…"
                try await bridge.applyManagedUpdate(onlyWhenIdle: automatic) { restoreAgent in
                    do {
                        try transaction.install()
                        let launch = NSWorkspace.OpenConfiguration()
                        launch.createsNewApplicationInstance = true
                        launch.allowsRunningApplicationSubstitution = false
                        if restoreAgent { launch.arguments = ["--restore-agent-after-update"] }
                        let started = try await NSWorkspace.shared.openApplication(at: target, configuration: launch)
                        guard started.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                            throw ReleaseUpdateError("未能从安装位置启动新版。")
                        }
                    } catch {
                        try transaction.rollback()
                        throw error
                    }
                    // A cleanup failure leaves the validated, running new bundle and its backup intact.
                    do { try transaction.commit() }
                    catch { NSLog("BTConsole Bridge update cleanup: %@", error.localizedDescription) }
                }
                try? files.removeItem(at: folder)
                NSApp.terminate(nil)
            } catch {
                status = Task.isCancelled ? "自动安装已取消。" : error.localizedDescription
                if !Task.isCancelled { manualDownloadPage = releases.releasesPage }
                if automatic && (!bridge.idleForAutomaticUpdate || Task.isCancelled) {
                    busy = false
                    scheduleInstallation()
                }
            }
        }
        if automatic { automaticDownload = installation }
    }
}
