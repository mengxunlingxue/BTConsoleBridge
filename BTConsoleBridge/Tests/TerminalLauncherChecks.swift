import BridgeShared
import Foundation

@main private struct TerminalLauncherChecks {
    @MainActor static func main() throws {
        let config = DeviceConfig(address: "00:11:22:33:44:55", name: "Console", alias: "console-test", port: 7200)
        // The Python integration test runs the exact command in a disposable controlling terminal.
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--tcp",
           let port = UInt16(CommandLine.arguments[2]) {
            var endpoint = config
            endpoint.port = port
            print(try TerminalLauncher.command(for: endpoint))
            return
        }

        checkRouting()
        var serial = config
        serial.mode = .pty
        let path = URL(fileURLWithPath: "/private/tmp/person's local devices")
        let command = try TerminalLauncher.command(for: serial, devicesDirectory: path)
        precondition(command == "/usr/bin/screen -fn '/private/tmp/person'\\''s local devices/console-test' 9600")
        for invalidAlias in ["../../../dev/null", "hello;world", "line\nbreak", "-bad"] {
            serial.alias = invalidAlias
            precondition((try? TerminalLauncher.command(for: serial)) == nil)
        }
        print("PASS: system terminal associations, exact app selection, per-mode preferences, PTY path quoting and validation")
    }

    @MainActor private static func checkRouting() {
        precondition(TerminalPreference.defaultsKey == "preferredTerminalApplication")
        precondition(TerminalPreference.tcpDefaultsKey != TerminalPreference.defaultsKey)
        precondition(TerminalPreference.defaultPTY == .automatic && TerminalPreference.defaultTCP == .systemDefault)
        precondition(["automatic", "electerm", "terminal"].compactMap(TerminalPreference.init(rawValue:))
                     == [.automatic, .electerm, .terminal])

        typealias Handler = TerminalApplications.Handler
        func associated(_ app: TerminalApp, directory: String = "/Selected") -> Handler {
            Handler(url: URL(fileURLWithPath: directory).appendingPathComponent(app.name + ".app"),
                    bundleIdentifier: app.rawValue)
        }
        let terminal = associated(.terminal)
        let installedTerminal = associated(.terminal, directory: "/Installed")
        let iterm = associated(.iterm)
        let ghostty = associated(.ghostty)
        let electerm = associated(.electerm)
        let editor = Handler(url: URL(fileURLWithPath: "/Applications/TextEdit.app"), bundleIdentifier: "com.apple.TextEdit")
        var apps = TerminalApplications(terminalURL: installedTerminal.url, electermURL: electerm.url)
        func route(_ mode: AccessMode, _ preference: TerminalPreference) -> TerminalDestination {
            TerminalLauncher.destination(for: mode, preference: preference, applications: apps)
        }
        for mode in AccessMode.allCases {
            for app in [TerminalApp.terminal, .iterm, .ghostty] {
                let handler = associated(app)
                for command in [terminal, iterm, ghostty, nil] as [Handler?] {
                    apps.executableHandler = handler
                    apps.commandHandler = command
                    let target = route(mode, .systemDefault)
                    precondition(target.app == app && target.url == handler.url && !target.isFallback)
                    precondition(target.defaultLabel == (app == .terminal ? "macOS 终端" : app.name))
                }
                for missing in [editor, nil] as [Handler?] {
                    apps.executableHandler = missing
                    apps.commandHandler = handler
                    precondition(route(mode, .systemDefault).url == handler.url)
                }
            }
            for unhandled in [editor, electerm, nil] as [Handler?] {
                apps.executableHandler = unhandled
                apps.commandHandler = unhandled
                let fallback = route(mode, .systemDefault)
                precondition(fallback.isFallback && fallback.url == installedTerminal.url)
                precondition(fallback.defaultLabel == "回退至 macOS 终端")
            }
        }
        apps.commandHandler = terminal
        apps.executableHandler = terminal
        let beforeChange = apps
        apps.executableHandler = ghostty
        precondition(beforeChange != apps)
        precondition(TerminalLauncher.systemDefaultLabel(for: beforeChange) == "macOS 终端")
        precondition(TerminalLauncher.systemDefaultLabel(for: apps) == "Ghostty")
        precondition(route(.tcp, .terminal).url == installedTerminal.url)
        precondition(route(.pty, .terminal).url == installedTerminal.url)
        precondition(route(.pty, .automatic).url == electerm.url)
        precondition(route(.pty, .electerm).url == electerm.url)
        precondition(route(.tcp, .automatic).url == ghostty.url)
        precondition(route(.tcp, .electerm).url == ghostty.url)
        apps.electermURL = nil
        precondition(route(.pty, .automatic).url == ghostty.url)
        precondition(route(.pty, .electerm).app == .electerm && route(.pty, .electerm).url == nil)
        apps.commandHandler = nil
        apps.executableHandler = nil
        apps.terminalURL = nil
        precondition(route(.tcp, .systemDefault).url == nil)
        precondition(TerminalLauncher.systemDefaultLabel(for: apps) == "未找到可用终端")
    }
}
