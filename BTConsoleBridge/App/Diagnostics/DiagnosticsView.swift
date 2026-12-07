import BridgeShared
import SwiftUI

struct DiagnosticsView: View {
    @ObservedObject var model: BridgeModel
    let navigate: (PanelDestination) -> Void
    @Environment(\.showsDiagnosticActions) private var showsDiagnosticActions
    @ViewState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsDiagnosticActions {
                HStack {
                    Button("打开验证报告…") {
                        error = nil
                        do {
                            if let report = try HistoricalProbeView.choose() { navigate(.historical(report)) }
                        } catch { self.error = error.localizedDescription }
                    }
                    Button("导出日志…") {
                        guard let state = model.state else { return }
                        error = nil
                        do {
                            try ReportExporter.save(DiagnosticReport(generated: Date(), version: state.version,
                                                                     system: ProcessInfo.processInfo.operatingSystemVersionString,
                                                                     events: state.logs), filename: "BTConsole-Diagnostics.json")
                        } catch { self.error = error.localizedDescription }
                    }.disabled(!model.isOnline)
                    Spacer()
                }.padding(.horizontal).padding(.vertical, 10)
                Divider()
            }
            if let entries = model.state?.logs, !entries.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(Array(entries.enumerated().reversed()), id: \.offset) { _, entry in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Text(entry.date.formatted(date: .abbreviated, time: .standard))
                                    if let address = entry.address { Text(address) }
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

private struct DiagnosticReport: Codable {
    let generated: Date
    let version: String
    let system: String
    let events: [LogEntry]
}
