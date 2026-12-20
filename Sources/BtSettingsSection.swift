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

    // 实验设置（默认值：uTP关、加密=优先但不强制、连接速率50、超时15/10）
    @AppStorage("bt.exp.utp") private var expUTP = false
    @AppStorage("bt.exp.encMode") private var expEncMode = 1
    @AppStorage("bt.exp.alwaysAddTrackers") private var expAlwaysTrackers = false
    @AppStorage("bt.exp.randomPort") private var expRandomPort = false
    @AppStorage("bt.exp.upnp") private var expUPnP = true
    @AppStorage("bt.exp.dht") private var expDHT = true
    @AppStorage("bt.exp.lsd") private var expLSD = false
    @AppStorage("bt.exp.connectionSpeed") private var expConnSpeed = 50
    @AppStorage("bt.exp.maxPeers") private var expMaxPeers = 0
    @AppStorage("bt.exp.peerConnectTimeout") private var expPeerConnectTimeout = 15
    @AppStorage("bt.exp.handshakeTimeout") private var expHandshakeTimeout = 10
    @AppStorage("bt.debug.priorityLog") private var expPriorityDebug = false

    var body: some View {
        Section {
            Toggle("启用磁力下载/流式播放（即时生效）", isOn: $btEnabled)
                .onChange(of: btEnabled) { on in
                    if on && !legalAck { showLegal = true }
                }
            if btEnabled {
                NavigationLink {
                    BtTaskListView(onRequestClose: onRequestCloseAll)
                } label: {
                    Label("磁力任务", systemImage: "bolt.circle")
                }
                Picker("缓存上限（启动/新增任务时检查清理）", selection: $cacheLimitGB) {
                    Text("3 GB").tag(3)
                    Text("5 GB").tag(5)
                    Text("10 GB").tag(10)
                }
                Picker("同时下载任务数（即时生效）", selection: $maxActive) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("3").tag(3)
                }
                .onChange(of: maxActive) { _ in BtBridge.applyRuntimeSettings() }
                Picker("连接上限（即时生效）", selection: $connectionsLimit) {
                    Text("200").tag(200)
                    Text("400").tag(400)
                }
                .onChange(of: connectionsLimit) { _ in BtBridge.applyRuntimeSettings() }
            }
        } header: {
            Text("磁力下载（BT）")
        } footer: {
            Text("【启用】即时生效：关闭后首页「磁力下载…」/浏览器磁力入口隐藏，禁止新增任务；已下载/播放中的任务不中断，缓存与任务记录保留。\n【缓存上限】统计 Documents/BtCache；仅在启动恢复或新增任务时检查，超出后按最久未播放的已完成任务逐个清理（正在下载/准备播放/未完成任务不清理；不删除视频库副本）。\n【同时下载任务数】即时生效：限制同时活跃下载/做种的种子任务数（1–3），其余由 libtorrent 队列等待；不是连接数。\n【连接上限】即时生效：整个 BT 会话所有任务的 peer 连接总数上限（200/400）；调高抗多任务但占资源，单任务实际还受「每任务 peer 上限」限制。\n仅提供协议能力，请确保内容来源合法；流式播放仅 App 前台有效。")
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
                Toggle("启用 uTP（TCP+uTP，即时生效）", isOn: $expUTP)
                    .onChange(of: expUTP) { _ in BtBridge.applyRuntimeSettings() }
                Picker("协议加密（即时生效）", selection: $expEncMode) {
                    Text("优先但不强制（默认）").tag(1)
                    Text("强制").tag(0)
                    Text("关闭").tag(2)
                }
                .onChange(of: expEncMode) { _ in BtBridge.applyRuntimeSettings() }
                Toggle("始终追加公共 tracker（仅之后新添加任务生效）", isOn: $expAlwaysTrackers)
                Toggle("随机监听端口（关闭=固定 6881；修改需重启 App）", isOn: $expRandomPort)
                Toggle("UPnP / NAT-PMP 入站映射（即时生效）", isOn: $expUPnP)
                    .onChange(of: expUPnP) { _ in BtBridge.applyRuntimeSettings() }
                Toggle("DHT（即时生效）", isOn: $expDHT)
                    .onChange(of: expDHT) { _ in BtBridge.applyRuntimeSettings() }
                Toggle("LSD 局域网发现（即时生效）", isOn: $expLSD)
                    .onChange(of: expLSD) { _ in BtBridge.applyRuntimeSettings() }
                Picker("连接速度 connection_speed（即时生效）", selection: $expConnSpeed) {
                    Text("30").tag(30)
                    Text("50（默认）").tag(50)
                    Text("100").tag(100)
                }
                .onChange(of: expConnSpeed) { _ in BtBridge.applyRuntimeSettings() }
                Picker("每任务 peer 上限（即时生效）", selection: $expMaxPeers) {
                    Text("默认（不限）").tag(0)
                    Text("100").tag(100)
                    Text("200").tag(200)
                }
                .onChange(of: expMaxPeers) { _ in BtBridge.applyRuntimeSettings() }
                Picker("peer 连接超时（秒，即时生效）", selection: $expPeerConnectTimeout) {
                    Text("15（默认）").tag(15)
                    Text("30").tag(30)
                    Text("45").tag(45)
                    Text("60").tag(60)
                }
                .onChange(of: expPeerConnectTimeout) { _ in BtBridge.applyRuntimeSettings() }
                Picker("握手超时（秒，即时生效）", selection: $expHandshakeTimeout) {
                    Text("10（默认）").tag(10)
                    Text("15").tag(15)
                    Text("20").tag(20)
                    Text("30").tag(30)
                }
                .onChange(of: expHandshakeTimeout) { _ in BtBridge.applyRuntimeSettings() }
                Toggle("优先级调度调试日志（排查用，默认关）", isOn: $expPriorityDebug)
            } header: {
                Text("实验设置（仅测试用）")
            } footer: {
                Text("默认组合：uTP 关、加密=优先但不强制、连接速率 50、每任务 peer 默认（不限，受全局连接上限约束）、连接超时 15s、握手超时 10s。\n【uTP】关=仅 TCP；开=额外用 UDP uTP（NAT 友好好但可能被移动网络 QoS 影响）。\n【协议加密】优先但不强制=兼容性与抗识别折中（默认）；强制=仅连加密 peer，更抗 DPI 但冷门种可能 peer 变少；关闭=不加密，兼容最好但明文可能被限速。\n【始终追加公共 tracker】仅新添加磁力时把 3 个公共 tracker 补进磁力（已有 tr= 也补）；不对已有任务追溯。\n【随机监听端口】仅启动时读取，修改需重启 App；固定 6881 更利 UPnP/端口转发，怀疑 6881 被封再开启。\n【UPnP/NAT-PMP、DHT、LSD】即时生效：依次为路由器自动映射入站端口、Trackerless 节点发现、局域网发现；路由器不支持 UPnP 或运营商 CGNAT 时映射可能无效。\n【connection_speed】每秒新建连接尝试次数（不是下载限速）；100 找 peer 快但弱网/老路由可能连接风暴，建议 50。\n【每任务 peer 上限】限制单任务并发 peer 连接（全局上限仍兜底）；100/200 即时生效；切回「默认」会立即恢复 libtorrent 默认（不限，仍受全局连接上限约束）。\n【连接/握手超时】仅作用于新连接尝试；调大能耐心等待慢 peer 完成建连/握手，但死 peer 会占用连接更久，可能增加「连接中」堆积，通常保持 15/10 即可。\n【优先级调度调试日志】默认关闭，只记录关键节点（moov 定位/调度窗口初始化/跳转/等待等）；开启后额外输出每次优先级窗口更新与探测忽略日志，用于排查边下边播调度问题。\n切换设置后无需重启（随机端口除外）；同一磁力对比建议不重启、稳定观察 2–3 分钟，主要看「已连 / 未choke / 种子」与平均速率，而不是瞬时的 peer 连接尝试数。")
            }
        }
    }
}
