import BridgeShared
import SwiftUI

struct HardwareProbeView: View {
    let config: DeviceConfig
    @ObservedObject var model: BridgeModel
    @ViewState private var mode = "link"
    @ViewState private var target = 1
    @ViewState private var isLoopbackReady = false

    private var report: ProbeReport? {
        if let latest = model.state?.probe, latest.address == config.address { return latest }
        return model.completedReports[config.address]
    }
    private var running: Bool { report != nil && report?.finished == nil }

    var body: some View {
        VStack(alignment: .leading) {
            Form {
                Section {
                    LabeledContent("设备", value: config.name)
                    LabeledContent("蓝牙地址", value: config.address)
                    Picker("测试项目", selection: $mode) {
                        Text("重复连接 RFCOMM").tag("link")
                        Text("物理回环与字节校验").tag("loopback")
                    }.disabled(running)
                    HStack {
                        Stepper("循环次数  \(target)", value: $target, in: 1...100)
                        Button("设为 100 次") { target = 100 }
                    }.disabled(running)
                    if model.state?.devices.first(where: { $0.config.address == config.address })?.desired == true {
                        Text("测试期间会暂停此设备的桥接。").font(.caption).foregroundStyle(.secondary)
                    }
                    if mode == "loopback" && !running {
                        Toggle("已断开生产设备并短接 TX/RX", isOn: $isLoopbackReady)
                        Text("回环测试会向线缆发送测试字节。").font(.caption).foregroundStyle(.secondary)
                    }
                    if !running && report == nil {
                        LabeledContent("测试状态", value: model.isOnline ? "无当前验证记录" : "桥接服务未连接")
                    }
                    if running {
                        Button("停止验证") { model.run(Command(.stopProbe, address: config.address)) }
                            .disabled(!model.isOnline || model.busy)
                    } else {
                        Button("开始验证") { model.run(Command(.startProbe, address: config.address, value: mode, count: target)) }
                            .disabled(!model.isOnline || model.busy || (mode == "loopback" && !isLoopbackReady)
                                      || (model.state?.probe != nil && model.state?.probe?.finished == nil))
                    }
                }
                if let report {
                    Section("最近一次验证") {
                        ProbeResultView(result: report, version: model.state?.version, deviceName: config.name)
                            .id(report.started)
                    }
                }
            }.formStyle(.grouped)
            if let message = model.notice {
                Text(message).foregroundStyle(.orange).padding(.horizontal).textSelection(.enabled)
            }
        }
        .onChange(of: report?.started, initial: true) { _, _ in
            isLoopbackReady = false
            if let report, running {
                mode = report.mode
                target = report.target
            }
        }
    }
}
