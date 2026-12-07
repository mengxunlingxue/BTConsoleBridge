import AppKit
import BridgeShared
import SwiftUI
import UniformTypeIdentifiers

struct HardwareReport: Codable {
    let appVersion: String?
    let deviceName: String
    let cableModel: String?
    let observedPairingPromptCount: Int?
    let pairingObservation: String
    let probe: ProbeReport
}

struct ProbeResultView: View {
    let result: ProbeReport
    let version: String?
    let deviceName: String
    @Environment(\.showsDiagnosticActions) private var showsDiagnosticActions
    @AppStorage private var hardware: String
    @AppStorage private var prompts: String
    @ViewState private var errorMessage: String?

    init(result: ProbeReport, version: String?, deviceName: String, annotated: HardwareReport? = nil) {
        self.result = result
        self.version = version
        self.deviceName = deviceName
        let key = "probeObservations." + result.address + "." + String(result.started.timeIntervalSinceReferenceDate.bitPattern)
        _hardware = AppStorage(wrappedValue: annotated?.cableModel ?? "", key + ".model")
        _prompts = AppStorage(wrappedValue: annotated?.observedPairingPromptCount.map(String.init) ?? "", key + ".prompts")
    }

    var body: some View {
        LabeledContent("记录时间", value: result.started.formatted(date: .abbreviated, time: .standard))
        LabeledContent("项目", value: result.mode == "loopback" ? "物理回环" : "RFCOMM 连接")
        LabeledContent("状态", value: result.finished == nil ? "进行中" : "已结束")
        LabeledContent("进度", value: "\(result.attempts) / \(result.target)")
        LabeledContent("打开通道 / 失败", value: "\(result.opened) / \(result.failures)")
        if result.mode == "loopback" { LabeledContent("回环校验成功", value: String(result.verified)) }
        if let note = result.note { Text(note).foregroundStyle(.secondary).textSelection(.enabled) }
        if result.finished != nil {
            TextField("线缆型号 / 芯片（选填）", text: $hardware)
            TextField("再次配对提示次数", text: $prompts, prompt: Text("未观察请留空"))
            if showsDiagnosticActions {
                Button("导出验证报告…", action: export)
                    .disabled(!prompts.isEmpty && (Int(prompts).map { $0 >= 0 } != true))
            }
        }
        if let errorMessage { Text(errorMessage).foregroundStyle(.orange) }
    }

    private func export() {
        errorMessage = nil
        let report = HardwareReport(appVersion: version, deviceName: deviceName,
                                    cableModel: hardware.isEmpty ? nil : hardware,
                                    observedPairingPromptCount: Int(prompts),
                                    pairingObservation: prompts.isEmpty ? "unobserved" : "manuallyObserved",
                                    probe: result)
        do {
            let timestamp = result.started.ISO8601Format().replacingOccurrences(of: ":", with: "-")
            try ReportExporter.save(report, filename: "BTConsole-\(timestamp)-\(result.address)-\(result.mode).json")
        } catch { errorMessage = error.localizedDescription }
    }
}

struct HistoricalProbeView: View {
    let report: HardwareReport

    var body: some View {
        Form {
            Section {
                LabeledContent("设备", value: report.deviceName)
                LabeledContent("蓝牙地址", value: report.probe.address)
                LabeledContent("系统", value: report.probe.system)
                ProbeResultView(result: report.probe, version: report.appVersion,
                                deviceName: report.deviceName, annotated: report)
            }
        }.formStyle(.grouped)
    }

    @MainActor
    static func choose() throws -> HardwareReport? {
        let panel = NSOpenPanel()
        panel.title = "打开硬件验证报告"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BTConsoleBridge/Reports", isDirectory: true)
        guard let url = ReportExporter.selectedURL(in: panel) else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 262_144
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw ServiceError("所选文件超过报告大小限制或为空。")
        }
        let decoder = JSONDecoder()
        if let report = try? decoder.decode(ProbeReport.self, from: data), report.finished != nil {
            return HardwareReport(appVersion: nil, deviceName: report.address, cableModel: nil,
                                  observedPairingPromptCount: nil, pairingObservation: "unobserved", probe: report)
        }
        decoder.dateDecodingStrategy = .iso8601
        if let annotated = try? decoder.decode(HardwareReport.self, from: data), annotated.probe.finished != nil {
            return annotated
        }
        throw ServiceError("请选择 BTConsole Bridge 保存的已完成硬件验证报告。")
    }
}
