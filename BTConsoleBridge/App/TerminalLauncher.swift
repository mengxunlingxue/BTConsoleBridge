import AppKit
import BridgeShared
import CoreServices
import UniformTypeIdentifiers

enum TerminalPreference: String, CaseIterable {
    case automatic, electerm, terminal, systemDefault

    static let defaultsKey = "preferredTerminalApplication"
    static let tcpDefaultsKey = "preferredTCPTerminalApplication"
    static let defaultPTY = Self.automatic
    static let defaultTCP = Self.systemDefault
}

struct TerminalApplications: Equatable {
    struct Handler: Equatable {
        let url: URL
        let bundleIdentifier: String?
    }

    var executableHandler: Handler?
    var commandHandler: Handler?
    var terminalURL: URL?
    var electermURL: URL?

    static func snapshot() -> Self {
        let workspace = NSWorkspace.shared
        // A terminal can register specifically for the shell role of Unix executables.
        // NSWorkspace's content-type query cannot request an individual role.
        let shell = LSCopyDefaultApplicationURLForContentType(UTType.unixExecutable.identifier as CFString,
                                                              .shell, nil)?.takeRetainedValue() as URL?
        let commandType = UTType(filenameExtension: "command")
        return Self(
            executableHandler: handler(at: shell ?? workspace.urlForApplication(toOpen: .unixExecutable)),
            commandHandler: handler(at: commandType.flatMap { workspace.urlForApplication(toOpen: $0) }),
            terminalURL: workspace.urlForApplication(withBundleIdentifier: TerminalApp.terminal.rawValue),
            electermURL: workspace.urlForApplication(withBundleIdentifier: TerminalApp.electerm.rawValue)
        )
    }

    private static func handler(at url: URL?) -> Handler? {
        guard let url else { return nil }
        return Handler(url: url, bundleIdentifier: Bundle(url: url)?.bundleIdentifier)
    }
}

enum TerminalApp: String {
    case terminal = "com.apple.Terminal"
    case iterm = "com.googlecode.iterm2"
    case ghostty = "com.mitchellh.ghostty"
    case electerm = "org.electerm.electerm"

    var name: String {
        switch self {
        case .terminal: return "Terminal.app"
        case .iterm: return "iTerm2"
        case .ghostty: return "Ghostty"
        case .electerm: return "electerm"
        }
    }
}

struct TerminalDestination {
    let app: TerminalApp
    let url: URL?
    var isFallback = false

    var defaultLabel: String {
        guard url != nil else { return "未找到可用终端" }
        if isFallback { return "回退至 macOS 终端" }
        return app == .terminal ? "macOS 终端" : app.name
    }
}

private struct TerminalLaunchError: LocalizedError {
    var errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

@MainActor
enum TerminalLauncher {
    static func systemDefaultLabel(for applications: TerminalApplications = .snapshot()) -> String {
        destination(for: .tcp, preference: .systemDefault, applications: applications).defaultLabel
    }

    static func applicationName(for config: DeviceConfig, preference: TerminalPreference,
                                applications: TerminalApplications = .snapshot()) -> String {
        destination(for: config.mode, preference: preference, applications: applications).app.name
    }

    static func destination(for mode: AccessMode, preference: TerminalPreference,
                            applications: TerminalApplications = .snapshot()) -> TerminalDestination {
        if preference == .terminal {
            return TerminalDestination(app: .terminal, url: applications.terminalURL)
        }
        if mode == .pty && (preference == .automatic || preference == .electerm) {
            let url = applications.electermURL
            if url != nil || preference == .electerm { return TerminalDestination(app: .electerm, url: url) }
        }

        // Ghostty's Make Default Terminal sets the executable association. A .command
        // document can still open in another app, even after the default terminal changes.
        for handler in [applications.executableHandler, applications.commandHandler] {
            guard let handler, let id = handler.bundleIdentifier, let app = TerminalApp(rawValue: id),
                  app == .terminal || app == .iterm || app == .ghostty else { continue }
            return TerminalDestination(app: app, url: handler.url)
        }
        return TerminalDestination(app: .terminal, url: applications.terminalURL, isFallback: true)
    }

    static func command(for config: DeviceConfig, devicesDirectory: URL = defaultDevicesDirectory) throws -> String {
        switch config.mode {
        case .pty:
            let path = try serialPath(config, devicesDirectory).path
            return "/usr/bin/screen -fn " + quote(path) + " 9600"
        case .tcp:
            guard config.port >= 1024 else { throw TerminalLaunchError("本机 TCP 端口须为 1024 至 65535。") }
            // ISIG reserves Ctrl+] for exiting nc. Other console control bytes, including Ctrl+C and CR,
            // are forwarded. Restore the calling terminal also when the peer closes or nc fails.
            let script = [
                "saved=$(/bin/stty -g) || exit 1",
                "trap '/bin/stty \"$saved\"' EXIT",
                "trap 'exit 130' INT",
                "trap 'exit 1' HUP TERM",
                "printf '%s\\n' 'Raw TCP · Ctrl+] 退出连接'",
                "/bin/stty raw -echo isig intr '^]' quit undef susp undef dsusp undef || exit 1",
                "/usr/bin/nc -4 -n 127.0.0.1 \"$1\""
            ].joined(separator: "; ")
            return "/bin/sh -c " + quote(script) + " btconsole " + String(config.port)
        }
    }

    static func open(_ config: DeviceConfig, preference: TerminalPreference,
                     devicesDirectory: URL = defaultDevicesDirectory, applications: TerminalApplications = .snapshot()) async throws {
        let target = destination(for: config.mode, preference: preference, applications: applications)
        if config.mode == .pty {
            let path = try serialPath(config, devicesDirectory)
            let attributes = try? FileManager.default.attributesOfItem(atPath: path.resolvingSymlinksInPath().path)
            guard attributes?[.type] as? FileAttributeType == .typeCharacterSpecial else {
                throw TerminalLaunchError("虚拟串口尚未就绪，请检查本地入口并在蓝牙连接后重试。")
            }
            if target.app == .electerm {
                guard let app = target.url, let executable = Bundle(url: app)?.executableURL else {
                    throw TerminalLaunchError("未找到 electerm。请安装 electerm，或在设置中选择系统终端。")
                }
                let options = ["title": config.name, "path": path.path]
                let json = try JSONEncoder().encode(options)
                let process = Process()
                process.executableURL = executable
                process.arguments = ["-tp", "serial", "-opts", String(decoding: json, as: UTF8.self)]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                // A second CLI invocation forwards the tab and exits. The first instance remains
                // running. Give early launch failures a chance to surface without waiting for it.
                try? await Task.sleep(for: .milliseconds(800))
                if !process.isRunning, process.terminationStatus != 0 {
                    throw TerminalLaunchError("electerm 启动失败（退出码 \(process.terminationStatus)）。")
                }
                return
            }
        }
        let command = try command(for: config, devicesDirectory: devicesDirectory)
        guard let terminal = target.url else {
            throw TerminalLaunchError("未找到可用终端，请检查终端设置。")
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("BTConsole-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("BTConsole.command")
        do {
            let instructions = config.mode == .pty ? "printf '%s\\n' '虚拟串口 · 按 Ctrl+A，然后按 K、Y 退出连接'\n" : ""
            // Terminal opens a .command document in its own shell. Remove our private launcher
            // before connecting so a session can never leave behind a reusable command file.
            let contents = "#!/bin/sh\n/bin/rm -f \"$0\"\n/bin/rmdir \"${0%/*}\"\n" + instructions + command + "\n"
            try Data(contents.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            let launch = NSWorkspace.OpenConfiguration()
            launch.allowsRunningApplicationSubstitution = false
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: launch)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    nonisolated private static var defaultDevicesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".btconsole/devices", isDirectory: true)
    }

    private static func serialPath(_ config: DeviceConfig, _ directory: URL) throws -> URL {
        guard config.hasValidAlias else {
            throw TerminalLaunchError("虚拟串口路径别名无效，请检查设备配置。")
        }
        return directory.appendingPathComponent(config.alias)
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
