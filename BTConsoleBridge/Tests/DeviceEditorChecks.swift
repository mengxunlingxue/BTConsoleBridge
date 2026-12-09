import BridgeShared
import ConfigurationCore
import SwiftUI

// The standalone runner compiles the same SwiftUI editor as the application.
typealias ViewState<Value> = SwiftUI.State<Value>

@main private enum DeviceEditorChecks {
    static func main() throws {
        let config = DeviceConfig(address: "10:20:30:40:50:60", name: "Console",
                                  alias: "console-original", port: 8173)
        let other = DeviceConfig(address: "11:21:31:41:51:61", name: "Other",
                                 alias: "other-console", port: 8184)
        let serial = DeviceConfig(address: "11:21:31:41:51:62", name: "Serial",
                                  alias: "serial-console", port: 8195, mode: .pty)
        for adding in [false, true] {
            let existing = adding ? [other, serial] : [config, other, serial]
            var draft = DeviceEditDraft(config: config)

            // Save the active PTY entry after leaving an invalid or edited TCP draft.
            draft.config.mode = .pty
            draft.config.alias = "console-edited"
            for port in ["", "65536", "8195"] {
                draft.portText = port
                let saved = try draft.configurationForSave(existing: existing)
                _ = try ConfigurationStore.validated(saved, others: existing)
                precondition(saved.mode == .pty && saved.port == config.port && saved.alias == "console-edited")
                precondition(draft.portText == port, "Saving the active mode discarded the other draft")
            }
            draft.config.alias = "OTHER-CONSOLE"
            precondition((try? draft.configurationForSave(existing: existing))?.alias == "OTHER-CONSOLE")
            draft.config.alias = serial.alias.uppercased()
            precondition((try? draft.configurationForSave(existing: existing)) == nil,
                         "An in-use active alias was accepted")
            draft.config.alias = "bad/name"
            precondition((try? draft.configurationForSave(existing: existing)) == nil,
                         "An invalid active alias was accepted")

            // TCP can take the port preset of a PTY device and keeps its own inactive alias.
            draft.config.mode = .tcp
            precondition(draft.portText == "8195")
            for alias in ["", "bad/name", "edited-alias"] {
                draft.config.alias = alias
                let saved = try draft.configurationForSave(existing: existing)
                _ = try ConfigurationStore.validated(saved, others: existing)
                precondition(saved.mode == .tcp && saved.alias == config.alias && saved.port == 8195)
                precondition(draft.config.alias == alias)
            }
            draft.portText = String(other.port)
            precondition((try? draft.configurationForSave(existing: existing)) == nil)
            draft.portText = "1023"
            precondition((try? draft.configurationForSave(existing: existing)) == nil)

            // A mode round-trip keeps both text buffers intact, including intermediate input.
            draft.config.mode = .pty
            precondition(draft.config.alias == "edited-alias")
            draft.config.mode = .tcp
            precondition(draft.portText == "1023")
            draft.portText = "8195"
            draft.retryText = "0"
            precondition((try? draft.configurationForSave(existing: existing)) == nil)
        }

        // Another device claiming a hidden preset while the form is open must not alter it.
        let newcomer = DeviceConfig(address: "12:22:32:42:52:62", name: "New", alias: config.alias.uppercased(),
                                   port: config.port)
        var fresh = DeviceEditDraft(config: config)
        fresh.config.mode = .pty
        fresh.config.alias = "mine"
        let pty = try fresh.configurationForSave(existing: [newcomer])
        _ = try ConfigurationStore.validated(pty, others: [newcomer])
        precondition(pty.alias == "mine" && pty.port == config.port)
        fresh.config.mode = .tcp
        fresh.portText = "8195"
        let tcp = try fresh.configurationForSave(existing: [newcomer])
        _ = try ConfigurationStore.validated(tcp, others: [newcomer])
        precondition(tcp.port == 8195 && tcp.alias == config.alias)

        // Unsaved-change tracking and per-field problems drive the discard prompt and inline messages.
        var tracked = DeviceEditDraft(config: config)
        precondition(!tracked.hasChanges && tracked.issues(existing: [config, other]).isEmpty)
        tracked.portText = "81730"
        precondition(tracked.hasChanges && Set(tracked.issues(existing: [config, other]).keys) == [.port])
        tracked.portText = String(config.port)
        precondition(!tracked.hasChanges, "Restoring the original text still counted as a change")
        tracked.retryText = "0"
        precondition(tracked.issues(existing: [])[.retry] != nil)
        tracked.config.autoReconnect = false
        precondition(tracked.issues(existing: [])[.retry] == nil, "A disabled interval was still validated")
        let saved = try tracked.configurationForSave(existing: [])
        precondition(saved.maxRetrySeconds == config.maxRetrySeconds)
        print("PASS: PTY/TCP add and edit, per-mode conflicts, inactive presets and draft round-trips")
    }
}
