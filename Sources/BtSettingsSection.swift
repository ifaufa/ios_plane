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

    // 实验设置（默认值保持原组合）
    @AppStorage("bt.exp.utp") private var expUTP = false
    @AppStorage("bt.exp.encMode") private var expEncMode = 0
    @AppStorage("bt.exp.alwaysAddTrackers") private var expAlwaysTrackers = false
    @AppStorage("bt.exp.randomPort") private var expRandomPort = false
    @AppStorage("bt.exp.upnp") private var expUPnP = true
    @AppStorage("bt.exp.dht") private var expDHT = true
    @AppStorage("bt.exp.lsd") private var expLSD = false
    @AppStorage("bt.exp.connectionSpeed") private var expConnSpeed = 50
    @AppStorage("bt.exp.maxPeers") private var expMaxPeers = 0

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

        if btEnabled {
            Section {
                Toggle("启用 uTP（TCP+uTP）", isOn: $expUTP)
                    .onChange(of: expUTP) { _ in BtBridge.applyRuntimeSettings() }
                Picker("协议加密", selection: $expEncMode) {
                    Text("强制（默认）").tag(0)
                    Text("优先但不强制").tag(1)
                    Text("关闭").tag(2)
                }
                .onChange(of: expEncMode) { _ in BtBridge.applyRuntimeSettings() }
                Toggle("始终追加公共 tracker（磁力自带 tr= 时也补）", isOn: $expAlwaysTrackers)
                Toggle("随机监听端口（关闭=固定 6881）", isOn: $expRandomPort)
                Toggle("UPnP / NAT-PMP 入站映射", isOn: $expUPnP)
                    .onChange(of: expUPnP) { _ in BtBridge.applyRuntimeSettings() }
                Toggle("DHT", isOn: $expDHT)
                    .onChange(of: expDHT) { _ in BtBridge.applyRuntimeSettings() }
                Toggle("LSD（局域网发现）", isOn: $expLSD)
                    .onChange(of: expLSD) { _ in BtBridge.applyRuntimeSettings() }
                Picker("连接速度（connection_speed）", selection: $expConnSpeed) {
                    Text("30").tag(30)
                    Text("50（默认）").tag(50)
                    Text("100").tag(100)
                }
                .onChange(of: expConnSpeed) { _ in BtBridge.applyRuntimeSettings() }
                Picker("每任务 peer 上限", selection: $expMaxPeers) {
                    Text("默认").tag(0)
                    Text("100").tag(100)
                    Text("200").tag(200)
                }
                .onChange(of: expMaxPeers) { _ in BtBridge.applyRuntimeSettings() }
            } header: {
                Text("实验设置（仅测试用）")
            } footer: {
                Text("默认值保持原有组合。uTP、加密、UPnP、DHT、LSD、连接速度、每任务 peer 上限切换后即时应用到当前会话并写日志；监听端口改动需重启 App 后生效；「始终追加公共 tracker」对之后新添加的磁力生效。建议用同一磁力分别测试 2–3 分钟，对比日志中的 peers / 已连 / 种子 / 下行速率。")
            }
        }
    }
}
