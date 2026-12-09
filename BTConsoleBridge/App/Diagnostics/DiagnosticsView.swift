import BridgeShared
import SwiftUI

struct DiagnosticsView: View {
    @ObservedObject var model: BridgeModel
    let navigate: (PanelDestination) -> Void
    @Environment(\.showsDiagnosticActions) private var showsDiagnosticActions
    @ViewState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button("导出诊断报告…") {
                    error = nil
                    do { try DiagnosticExport.save(model) } catch { self.error = error.localizedDescription }
                }.disabled(!model.isOnline)
                // Reading an old probe report is a support tool. Option reveals it.
                if showsDiagnosticActions {
                    Button("打开验证报告…") {
                        error = nil
                        do {
                            if let report = try HistoricalProbeView.choose() { navigate(.historical(report)) }
                        } catch { self.error = error.localizedDescription }
                    }
                }
                Spacer()
            }.padding(.horizontal).padding(.vertical, 10)
            Divider()
            if let entries = model.state?.logs, !entries.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(Array(entries.enumerated().reversed()), id: \.offset) { _, entry in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Text(entry.date.formatted(date: .abbreviated, time: .standard))
                                    if let address = entry.address {
                                        if let name = model.deviceName(for: address) {
                                            Text(verbatim: name).font(.caption.weight(.medium)).foregroundStyle(.primary)
                                                .help(address)
                                        } else {
                                            Text(verbatim: address)
                                        }
                                    }
                                }.font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                                Text(entry.message).font(.callout)
                            }
                            Divider()
                        }
                    }.padding().textSelection(.enabled)
                }
            } else {
                ContentUnavailableView(model.isOnline ? "暂无诊断事件" : "桥接服务未连接", systemImage: "list.bullet.rectangle")
            }
            Divider()
            if let error {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled).padding(10)
            } else {
                Text("日志记录连接状态和错误。通信内容和配对 PIN 不写入日志。")
                    .font(.caption).foregroundStyle(.secondary).padding(10)
            }
        }
    }
}

@MainActor
enum DiagnosticExport {
    /// Shared by the diagnostics page and the footer's "More" menu.
    static func save(_ model: BridgeModel) throws {
        guard let state = model.state else { throw ServiceError("桥接服务未连接，暂时无法导出诊断报告。") }
        let stamp = Date().formatted(.iso8601.year().month().day())
        try ReportExporter.save(DiagnosticReport(generated: Date(), version: state.version,
                                                 system: ProcessInfo.processInfo.operatingSystemVersionString,
                                                 events: state.logs),
                                filename: "BTConsole-Diagnostics-" + stamp + ".json")
    }
}

private struct DiagnosticReport: Codable {
    let generated: Date
    let version: String
    let system: String
    let events: [LogEntry]
}
