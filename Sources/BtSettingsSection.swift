import SwiftUI

/// 设置 → 磁力下载（BT）
struct BtSettingsSection: View {
    var onRequestCloseAll: (() -> Void)? = nil
    @AppStorage("bt.enabled") private var btEnabled = true
    @AppStorage("bt.cacheLimitGB") private var cacheLimitGB = 5
    @AppStorage("bt.maxActive") private var maxActive = 1
    @AppStorage("bt.connectionsLimit") private var connectionsLimit = 200
    @AppStorage("bt.legalAck") private var legalAck = false
    @State private var showLegal = false

    var body: some View {
        Section {
            Toggle("启用磁力下载/流式播放", isOn: $btEnabled)
                .onChange(of: btEnabled) { on in
                    if on && !legalAck { showLegal = true }
                }
            if btEnabled {
                NavigationLink {
                    BtTaskListView(onRequestClose: onRequestCloseAll)
                } label: {
                    Label("磁力任务", systemImage: "bolt.circle")
                }
                Picker("缓存上限", selection: $cacheLimitGB) {
                    Text("3 GB").tag(3)
                    Text("5 GB").tag(5)
                    Text("10 GB").tag(10)
                }
                Picker("同时下载任务数", selection: $maxActive) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("3").tag(3)
                }
                .onChange(of: maxActive) { _ in BtBridge.applyRuntimeSettings() }
                Picker("连接上限", selection: $connectionsLimit) {
                    Text("200").tag(200)
                    Text("400").tag(400)
                }
                .onChange(of: connectionsLimit) { _ in BtBridge.applyRuntimeSettings() }
            }
        } header: {
            Text("磁力下载（BT）")
        } footer: {
            Text("默认只下载勾选的文件（自动勾选最大的视频文件）；缓存超出上限时自动清理最久未播放的已完成任务；流式播放仅在 App 前台有效。关闭后首页「磁力下载…」入口隐藏，已在下载的任务不中断，但不能新增任务；重新开启后恢复。仅提供协议能力，请确保内容来源合法。")
        }
        .alert("使用提示", isPresented: $showLegal) {
            Button("我已知晓") { legalAck = true }
        } message: {
            Text("磁力下载仅提供协议能力，请确保你下载/观看的内容来源合法。")
        }
        .onAppear {
            if btEnabled && !legalAck { showLegal = true }
        }
    }
}
