import AppKit
import Foundation
import UniformTypeIdentifiers

extension Notification.Name {
    static let bridgeReportPanelDidClose = Notification.Name("BTConsoleBridge.reportPanelDidClose")
}

@MainActor
enum ReportExporter {
    static func selectedURL(in panel: NSSavePanel) -> URL? {
        NSApp.activate()
        let response = panel.runModal()
        // Allow the caller to apply its new route or error before restoring the menu bar popover.
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .bridgeReportPanelDidClose, object: nil)
        }
        return response == .OK ? panel.url : nil
    }

    static func save<T: Encodable>(_ report: T, filename: String) throws {
        let panel = NSSavePanel()
        panel.title = "导出报告"
        panel.nameFieldStringValue = filename
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        guard let url = selectedURL(in: panel) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(report).write(to: url, options: .atomic)
    }
}
