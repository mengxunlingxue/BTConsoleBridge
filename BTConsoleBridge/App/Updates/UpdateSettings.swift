import SwiftUI

struct UpdateSettings: View {
    @ObservedObject var updater: BridgeUpdater

    var body: some View {
        Section("软件更新") {
            Toggle("启动时自动检查更新", isOn: $updater.checkOnLaunch)
            Toggle("桥接空闲时自动安装更新", isOn: $updater.installAutomatically)
            UpdateCheckControls(updater: updater)
        }
    }
}

struct UpdateCheckControls: View {
    @ObservedObject var updater: BridgeUpdater
    @ViewState private var confirmInstall = false

    var body: some View {
        Group {
            if !updater.status.isEmpty {
                Text(updater.status).font(.callout).textSelection(.enabled)
            }
            HStack {
                Button("检查更新") { updater.check() }
                if updater.hasUpdate {
                    Button("安装更新…") { confirmInstall = true }
                }
                if updater.busy { ProgressView().controlSize(.small) }
            }
            .disabled(updater.busy)
            .alert("安装更新并重新打开？", isPresented: $confirmInstall) {
                Button("取消", role: .cancel) {}
                Button("安装并重新打开") { updater.install() }
            } message: {
                Text("当前连接、配对或硬件验证会暂时中断。新版将使用已有设备配置。")
            }
            if let page = updater.manualDownloadPage {
                Link("打开 GitHub 发行页", destination: page)
            }
        }
    }
}
