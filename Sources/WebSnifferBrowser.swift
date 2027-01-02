import SwiftUI
import UIKit
import WebKit
import Combine
import AVFoundation

// MARK: - 候选

/// 一次合并操作的结果回执
struct AddSummary {
    var added = 0          // 新增条数
    var duplicated = 0     // URL 已存在条数
    var titleUpdated = 0   // 其中标题被更新的条数

    var hasVisibleChange: Bool { added > 0 || titleUpdated > 0 }

    var feedback: String {
        if added == 0 && titleUpdated == 0 {
            return duplicated > 0 ? "全部重复，无变化（\(duplicated) 条）" : "没有发现 m3u8 链接"
        }
        var parts: [String] = []
        if added > 0 { parts.append("新增 \(added) 条") }
        if duplicated > 0 { parts.append("重复 \(duplicated) 条") }
        if titleUpdated > 0 { parts.append("更新标题 \(titleUpdated) 条") }
        return parts.joined(separator: "，")
    }
}

struct Candidate: Identifiable, Equatable {
    enum Source: String, CaseIterable {
        case network = "网络"
        case page = "页面"
        case selection = "选中"
        case manual = "手动"
        case clipboard = "剪贴板"
    }

    enum State: Equatable {
        case checking
        case available
        case invalid(String)
        case unreachable(String)
    }

    let id: String
    var url: URL
    var title: String
    var sources: Set<Source>
    var state: State = .checking
    var info: M3U8Info?
    var selected = false
    /// 编辑中的地址（提交后才写回 url）
    var urlDraft: String
    /// 标题是否被用户手动改过（改过则地址变更时不覆盖标题）
    var titleEditedByUser = false
    /// 首次发现时间（用于展示先后顺序）
    var firstSeenAt: Date = Date()
    /// 是否已加入下载队列（灰显，避免重复添加）
    var addedToDownloads = false
    /// 是否为字幕候选（.vtt/.srt/.ass 或 HLS 字幕轨）
    var isSubtitle = false
    /// 字幕语言（来自 m3u8 的 LANGUAGE 或文件名推断）
    var subtitleLanguage: String?
    /// 发现该候选时的来源页面地址（用作 Referer）
    var sourcePageURL: String? = nil
    /// 浏览器检测成功时捕获的请求上下文（供下载阶段复用）
    var httpContext: BrowserHTTPContext? = nil
    /// 自动发现但尚未验证可用（HLS）的候选默认折叠
    var isAutoHidden: Bool = false
    /// 归一化媒体路径（host+path，忽略签名 query），用于自动候选去重
    var mediaKey: String? = nil
    /// 自动发现来源（jwplayer/media-element/performance 等）
    var discoverySource: String? = nil
    /// 来源优先级（越大越可信）
    var sourcePriority: Int = 0
    /// 主列表候选：用户手动选择的变体 URL；nil 表示默认最高带宽
    var selectedVariantURL: String? = nil

    init(id: String, url: URL, title: String? = nil, sources: Set<Source>, firstSeenAt: Date = Date()) {
        self.id = id
        self.url = url
        self.title = title ?? LinkParser.defaultTitle(for: url)
        self.sources = sources
        self.urlDraft = url.absoluteString
        self.firstSeenAt = firstSeenAt
    }

    /// 来源文案（按固定顺序拼接）
    var sourcesText: String {
        Source.allCases.filter { sources.contains($0) }.map { $0.rawValue }.joined(separator: "/")
    }

    /// 获取时间文案（当天只显示时分秒）
    var seenTimeText: String {
        let formatter = DateFormatter()
        let calendar = Calendar.current
        if calendar.isDateInToday(firstSeenAt) {
            formatter.dateFormat = "HH:mm:ss"
        } else {
            formatter.dateFormat = "MM-dd HH:mm"
        }
        return formatter.string(from: firstSeenAt)
    }

    /// 校验编辑中的地址
    var draftError: String? {
        let trimmed = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "地址不能为空" }
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              (parsed.host ?? "").isEmpty == false else {
            return "请输入完整的 http/https 地址"
        }
        return nil
    }

    var draftURL: URL? {
        guard draftError == nil else { return nil }
        return URL(string: urlDraft.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 地址是否与当前生效地址不同
    var hasDraftChange: Bool {
        urlDraft.trimmingCharacters(in: .whitespacesAndNewlines) != url.absoluteString
    }

    /// 来源页签标题（多页签时用于区分候选来源）
    var sourceTabTitle: String?

    var subtitle: String {
        switch state {
        case .checking:
            return "检查中…"
        case .invalid(let reason):
            return "不可用：\(reason)"
        case .unreachable(let reason):
            return "无法访问：\(reason)"
        case .available:
            guard let info else { return "可用" }
            if info.isMaster {
                if let selected = selectedVariantURL,
                   let hit = info.variants.first(where: { $0.url == selected }) {
                    return "主列表 · \(info.variants.count) 个码率 · 已选 \(Self.variantLabel(hit))"
                }
                let best = info.variants.max { ($0.bandwidth ?? 0) < ($1.bandwidth ?? 0) }
                let res = best?.resolution ?? "未知"
                return "主列表 · \(info.variants.count) 个码率 · 默认最高 \(res)"
            }
            var parts = ["\(info.segmentCount) 段"]
            if info.duration > 0 {
                parts.append(Self.durationText(info.duration))
            }
            if info.drm { parts.append("DRM 不支持") }
            else if info.encrypted { parts.append("已加密(AES-128)") }
            return parts.joined(separator: " · ")
        }
    }

    /// 实际生效的主列表变体：手动选择优先，否则默认最高带宽（保持旧行为）
    var resolvedMasterVariant: M3U8Variant? {
        guard let info, info.isMaster, !info.variants.isEmpty else { return nil }
        if let selected = selectedVariantURL,
           let hit = info.variants.first(where: { $0.url == selected }) {
            return hit
        }
        return info.variants.max { ($0.bandwidth ?? 0) < ($1.bandwidth ?? 0) }
    }

    /// 供码率选择菜单展示：带宽降序，缺失时按分辨率降序并保持原始顺序
    var sortedMasterVariants: [M3U8Variant] {
        guard let info, info.isMaster else { return [] }
        return info.variants.enumerated().sorted { lhs, rhs in
            let lb = lhs.element.bandwidth ?? -1
            let rb = rhs.element.bandwidth ?? -1
            if lb != rb { return lb > rb }
            let lr = Self.resolutionRank(lhs.element.resolution)
            let rr = Self.resolutionRank(rhs.element.resolution)
            if lr != rr { return lr > rr }
            return lhs.offset < rhs.offset
        }.map { $0.element }
    }

    var selectedVariantIsManual: Bool {
        guard let info, info.isMaster, let selected = selectedVariantURL else { return false }
        return info.variants.contains(where: { $0.url == selected })
    }

    static func variantLabel(_ variant: M3U8Variant) -> String {
        var parts: [String] = []
        let resolution = (variant.resolution ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        parts.append(resolution.isEmpty ? "未知分辨率" : resolution)
        if let bandwidth = variant.bandwidth, bandwidth > 0 {
            if bandwidth >= 1_000_000 {
                parts.append(String(format: "%.1f Mbps", Double(bandwidth) / 1_000_000))
            } else {
                parts.append(String(format: "%.0f kbps", Double(bandwidth) / 1000))
            }
        } else {
            parts.append("未知码率")
        }
        return parts.joined(separator: " · ")
    }

    private static func resolutionRank(_ resolution: String?) -> Int {
        guard let resolution, !resolution.isEmpty else { return 0 }
        let parts = resolution.lowercased().split(whereSeparator: { $0 == "x" || $0 == "*" })
        if parts.count >= 2, let w = Int(parts[0]), let h = Int(parts[1]) { return w * h }
        if let h = Int(parts[0]) { return h * h * 2 }
        return 0
    }

    var isSelectable: Bool {
        guard !addedToDownloads else { return false }
        if case .available = state { return true }
        return false
    }

    var isUnreachable: Bool {
        if case .unreachable = state { return true }
        return false
    }

    var readySubtitle: String { state == .checking ? "检查中…" : subtitle }

    static func durationText(_ seconds: Double) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        return h > 0 ? "约 \(h) 小时 \(m) 分" : "约 \(m) 分"
    }
}

// MARK: - 浏览器模型

final class BrowserModel: NSObject, ObservableObject {
    @Published var candidates: [Candidate] = []
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var currentURL: String = ""
    @Published var pageTitle: String = ""
    /// 检测到 MSE/blob 等无法直接下载的播放形态时的诊断提示
    @Published var mediaHint: String?

    /// 兜底 WebView（无活跃页签时避免 nil）
    private let placeholderWebView = WKWebView(frame: .zero)
    /// 当前活跃页签的 WebView（计算属性：结构上保证与页签同步）
    var webView: WKWebView { tabs.activeWebView ?? placeholderWebView }
    /// 页签引擎（多页签 + 内存休眠）
    let tabs = BrowserTabsEngine()
    private var pollTimer: Timer?
    private var observations: [NSKeyValueObservation] = []
    private var isTornDown = false
    private var cancellables: Set<AnyCancellable> = []
    private var pendingTabsNotify = false
    private var memoryTimer: Timer?

    // MARK: - 历史记录

    struct HistoryEntry: Codable, Identifiable, Equatable {
        var id: UUID = UUID()
        var title: String
        var url: String
        var visitedAt: Date = Date()
    }

    @Published var history: [HistoryEntry] = []

    private static let historyKey = "browser.history.v1"
    private static let historyLimit = 200

    private func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: Self.historyKey) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let list = try? decoder.decode([HistoryEntry].self, from: data) {
            history = list
        }
    }

    private func saveHistory() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(history) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }

    /// 汇总某站点规则（兼容 www / 无 www）
    func overlayRulesForHost(_ host: String) -> [String] {
        guard !host.isEmpty else { return [] }
        var hosts = [host]
        if host.lowercased().hasPrefix("www.") {
            hosts.append(String(host.dropFirst(4)))
        } else {
            hosts.append("www." + host)
        }
        var result: [String] = []
        for h in hosts {
            for rule in OverlayRulesStore.rules(for: h) where !result.contains(rule) {
                result.append(rule)
            }
        }
        return result
    }

    /// 套用该站点的点选屏蔽规则（页面加载完成后的兜底；正常已由 documentStart + 按需请求提前生效）
    func applyOverlayRules(for view: WKWebView, host: String) {
        guard !host.isEmpty else { return }
        let rules = overlayRulesForHost(host)
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let text = String(data: data, encoding: .utf8) else { return }
        view.evaluateJavaScript("window.__hgOverlaySetRules && window.__hgOverlaySetRules(\(text));")
        if !rules.isEmpty {
            DiagnosticsLog.write("[悬浮窗] 本站规则 " + String(rules.count) + " 条 @" + host)
        }
    }

    /// 响应页面脚本请求：按当前 host 回传最新规则（尽早生效，不等 didFinish）
    private func respondOverlayRules(host: String, to view: WKWebView) {
        let rules = overlayRulesForHost(host)
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let rulesText = String(data: data, encoding: .utf8),
              let hostData = try? JSONSerialization.data(withJSONObject: [host]),
              let hostArrayText = String(data: hostData, encoding: .utf8) else { return }
        let js = "window.__hgOverlaySetRulesForHost && window.__hgOverlaySetRulesForHost((\(hostArrayText))[0], \(rulesText));"
        DispatchQueue.main.async {
            view.evaluateJavaScript(js)
            // 子 frame 加载后请求规则时，同步当前点选状态（主 frame 会再广播给所有子 frame）
            if self.overlayPicking {
                view.evaluateJavaScript("window.__hgSetPick && window.__hgSetPick(true)")
            }
        }
    }

    func recordVisit(_ url: URL, title: String?) {
        // 隐私页签（默认打开网址）不写入历史
        if tabs.activeTab?.isPrivate == true { return }
        let text = url.absoluteString
        guard !text.isEmpty, !text.hasPrefix("about:") else { return }
        let name = (title?.isEmpty == false ? title! : (url.host ?? text))
        history.removeAll { $0.url == text }
        history.insert(HistoryEntry(title: name, url: text), at: 0)
        if history.count > Self.historyLimit {
            history = Array(history.prefix(Self.historyLimit))
        }
        saveHistory()
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
        DiagnosticsLog.write("[浏览器] 已清空历史记录")
    }

    func removeHistory(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) where history.indices.contains(index) {
            history.remove(at: index)
        }
        saveHistory()
    }

    override init() {
        super.init()

        tabs.makeWebView = { [weak self] id in
            self?.makeTabWebView(id: id) ?? WKWebView(frame: .zero)
        }
        tabs.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async { self.objectWillChange.send() }
        }.store(in: &cancellables)
        _ = tabs.bootstrap()
        loadHistory()

        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pollResourceEntries()
        }
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tabs.evaluateMemory() }
        }
    }

    /// 为某个页签创建独立 WebView（配置、钩子、代理、观察者）
    func makeTabWebView(id: UUID) -> WKWebView {
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: Self.hookScript,
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
        config.userContentController = controller
        AdBlocker.shared.installScript(on: controller)

        let view = WKWebView(frame: .zero, configuration: config)
        AdBlocker.shared.installRules(on: controller)
        controller.add(self, name: "adblock")
        controller.add(self, name: "tablink")
        controller.addUserScript(WKUserScript(source: Self.linkScript,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        controller.add(self, name: "sniff")
        controller.add(self, name: "media")
        controller.add(self, name: "followPick")
        controller.add(self, name: "overlayPick")
        controller.add(self, name: "overlayFixedList")
        controller.add(self, name: "overlayRulesRequest")

        let overlay = BrowserOverlayBlocker.script(rulesByHost: OverlayRulesStore.all)
        controller.addUserScript(WKUserScript(source: overlay,
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        let defaultUA = RequestSettings.defaultProfile?.userAgent ?? ""
        view.customUserAgent = defaultUA.isEmpty ? nil : defaultUA

        observations.append(view.observe(\.estimatedProgress, options: [.new]) { [weak self] sender, _ in
            DispatchQueue.main.async {
                guard let self, sender === self.webView else { return }
                self.progress = sender.estimatedProgress
            }
        })
        observations.append(view.observe(\.isLoading, options: [.new]) { [weak self] sender, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if let tab = self.tabs.tabs.first(where: { $0.webView === sender }) {
                    tab.isLoading = sender.isLoading
                }
                guard sender === self.webView else { return }
                self.isLoading = sender.isLoading
            }
        })
        observations.append(view.observe(\.url, options: [.new]) { [weak self] sender, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let tab = self.tabs.tabs.first(where: { $0.webView === sender }) else { return }
                tab.url = sender.url
                self.tabs.noteURL(sender.url, tabID: tab.id)
                guard sender === self.webView else { return }
                self.currentURL = sender.url?.absoluteString ?? ""
            }
        })
        observations.append(view.observe(\.title, options: [.new]) { [weak self] sender, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let tab = self.tabs.tabs.first(where: { $0.webView === sender }) else { return }
                let text = sender.title ?? ""
                if !text.isEmpty { tab.title = text }
                guard sender === self.webView else { return }
                self.pageTitle = text
            }
        })
        return view
    }

    deinit {
        pollTimer?.invalidate()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "sniff")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "media")
        webView.stopLoading()
    }

    /// 关闭浏览器时彻底停止网页播放并断开引用环，避免"关掉界面声音还在"
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true

        pollTimer?.invalidate()
        pollTimer = nil

        // 所有页签一起收尾（停播、断引用、清空页面）
        for tab in tabs.tabs {
            guard let view = tab.webView else { continue }
            view.stopLoading()
            view.pauseAllMediaPlayback(completionHandler: nil)
            view.evaluateJavaScript("""
            (function(){
              try {
                var media = document.querySelectorAll('video,audio');
                for (var i = 0; i < media.length; i++) {
                  try { media[i].pause(); media[i].removeAttribute('src'); media[i].load(); } catch (e) {}
                }
              } catch (e) {}
            })();
            """, completionHandler: nil)
            view.configuration.userContentController.removeScriptMessageHandler(forName: "sniff")
            view.configuration.userContentController.removeScriptMessageHandler(forName: "media")
            view.configuration.userContentController.removeScriptMessageHandler(forName: "overlayFixedList")
            view.configuration.userContentController.removeScriptMessageHandler(forName: "adblock")
        }
        tabs.teardownAll()

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: 导航

    /// 自动补的 https 失败时，回退用的 http 地址
    var pendingHTTPFallback: URL?

    /// 选剧模式：页面点击卡片后回传（JSON 字符串）
    var onFollowPick: ((String) -> Void)?
    /// 当前是否处于"点选屏蔽"状态
    var overlayPicking = false
    /// 点选屏蔽回传（JSON：{chain:[...]}）
    var onOverlayPick: ((String) -> Void)?
    /// 层叠列表回传（JSON：{id, items:[...]}，所有 frame 汇总）
    var onOverlayFixedList: ((String) -> Void)?
    /// 捕获页面/弹窗中的磁力链接（交给视图层确认后加入 BT 下载）
    var onMagnetLink: ((String) -> Void)?

    func load(_ url: URL, fallbackHTTP: Bool = false) {
        if url.scheme?.lowercased() == "magnet" {
            let raw = url.absoluteString
            DispatchQueue.main.async { [weak self] in self?.onMagnetLink?(raw) }
            return
        }
        mediaHint = nil
        // 无页签 → 自动建一个；休眠页签 → 先唤醒（保证导航目标正确）
        if tabs.activeTab == nil {
            _ = tabs.newTab(url: url)
            return
        }
        if let active = tabs.activeTab, active.webView == nil {
            tabs.wake(active)
        }
        var request = URLRequest(url: url)
        // 按域名匹配对应规则（精确 > 后缀通配 > 全局默认）
        for (key, value) in RequestSettings.headers(for: url) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        pendingHTTPFallback = nil
        if fallbackHTTP,
           url.scheme?.lowercased() == "https",
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.scheme = "http"
            pendingHTTPFallback = components.url
        }
        webView.load(request)
    }

    func goBack() { if webView.canGoBack { webView.goBack() } else { tabs.goBack() } }
    func goForward() { if webView.canGoForward { webView.goForward() } else { tabs.goForward() } }
    func reload() { webView.reload() }

    // MARK: 候选管理

    func addManual(_ url: URL) {
        addCandidates([LinkParser.Entry(title: nil, url: url.absoluteString)], source: .manual, inspect: true)
    }

    @discardableResult
    /// 应用编辑后的地址：去重 → 重置状态 → 重新检测
    func commitCandidateURL(id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id }),
              let newURL = candidates[index].draftURL else { return }

        if let dupIndex = candidates.firstIndex(where: { $0.id != id && $0.url.absoluteString == newURL.absoluteString }) {
            candidates[dupIndex].selected = candidates[dupIndex].selected || candidates[index].selected
            candidates.remove(at: index)
            DiagnosticsLog.write("[候选] 地址修改后与已有项重复，已合并")
            return
        }

        candidates[index].url = newURL
        candidates[index].urlDraft = newURL.absoluteString
        candidates[index].sources.insert(.manual)
        if !candidates[index].titleEditedByUser {
            candidates[index].title = LinkParser.defaultTitle(for: newURL)
        }
        candidates[index].state = .checking
        candidates[index].info = nil
        candidates[index].selectedVariantURL = nil
        DiagnosticsLog.write("[候选] 地址已修改 → 重新检测 \(newURL.absoluteString)")

        let sourcePage = candidates[index].sourcePageURL ?? activeTabURL()
        Task { [weak self] in
            guard let self else { return }
            let context = await self.captureHTTPContext(for: newURL, sourcePageURL: sourcePage)
            let result = await M3U8Inspector.inspect(newURL, context: context)
            DispatchQueue.main.async {
                guard let target = self.candidates.firstIndex(where: { $0.url == newURL }) else { return }
                self.candidates[target].httpContext = context
                switch result {
                case .available(let info):
                    self.candidates[target].state = .available
                    self.candidates[target].info = info
                    self.candidates[target].isAutoHidden = false
                    self.mediaHint = nil
                case .invalid(let message):
                    self.candidates[target].state = .invalid(message)
                case .unreachable(let message):
                    self.candidates[target].state = .unreachable(message)
                }
            }
        }
    }
    func addCandidates(_ entries: [LinkParser.Entry], source: Candidate.Source, inspect: Bool,
                       sourcePageURL: String? = nil,
                       silent: Bool = false,
                       priority: Int = 0,
                       sourceTag: String? = nil) -> AddSummary {
        var summary = AddSummary()
        var changed = false
        let fallbackSourcePage = sourcePageURL ?? activeTabURL()

        for entry in entries {
            let trimmed = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            let id = url.absoluteString
            let mediaKey = DownloadSourceInfo.mediaKey(for: url)

            if let index = candidates.firstIndex(where: { $0.id == id }) {
                summary.duplicated += 1

                if !candidates[index].sources.contains(source) {
                    candidates[index].sources.insert(source)
                    changed = true
                }
                if candidates[index].sourcePageURL == nil, let page = fallbackSourcePage, !page.isEmpty {
                    candidates[index].sourcePageURL = page
                    changed = true
                }
                if !silent, candidates[index].isAutoHidden {
                    candidates[index].isAutoHidden = false
                    changed = true
                }

                // 新标题覆盖旧标题；页面/网络来的条目没有标题，不会覆盖用户自定义的
                if let newTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !newTitle.isEmpty,
                   newTitle != candidates[index].title {
                    candidates[index].title = newTitle
                    summary.titleUpdated += 1
                    changed = true
                }
                continue
            }

            if silent, let key = mediaKey,
               candidates.contains(where: { $0.mediaKey == key && $0.sources.contains(.network) }) {
                summary.duplicated += 1
                continue
            }

            var candidate = Candidate(id: id, url: url, title: entry.title, sources: [source])
            candidate.sourcePageURL = fallbackSourcePage
            candidate.isAutoHidden = silent
            candidate.mediaKey = mediaKey
            candidate.discoverySource = sourceTag
            candidate.sourcePriority = priority
            candidates.append(candidate)
            summary.added += 1
            changed = true
            if inspect { startInspect(id) }
        }

        if summary.added > 0 {
            tagCandidatesWithActiveTab()
            DiagnosticsLog.write("[候选] 来源页签=" + activeTabTag() + " 新增=" + String(summary.added) + " 条")
        }
        if changed { scheduleSortCandidates() }
        return summary
    }

    /// 当前页签的标签（标题 → 域名 → "页签 N"）
    func activeTabTag() -> String {
        if let tab = tabs.activeTab {
            let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, title != "新页签" { return title }
            if let host = tab.url?.host, !host.isEmpty { return host }
        }
        let index = (tabs.tabs.firstIndex { $0.id == tabs.activeID } ?? 0) + 1
        return "页签 " + String(index)
    }

    /// 当前活跃页签地址（用于候选来源 Referer）
    private func activeTabURL() -> String? {
        if let url = tabs.activeTab?.url?.absoluteString, !url.isEmpty { return url }
        if let url = webView.url?.absoluteString, !url.isEmpty { return url }
        return nil
    }

    /// 自动候选来源优先级（JWPlayer/媒体元素优先于普通网络资源）
    static func discoveryPriority(_ source: String) -> Int {
        if source == "jwplayer" || source == "jwplayer-config" || source == "jwplayer-playlist" {
            return 100
        }
        if source.hasPrefix("jwplayer") { return 95 }
        if source == "media-element" { return 80 }
        if source == "meta" { return 60 }
        if source.hasPrefix("fetch-resp") || source.hasPrefix("xhr-resp") || source.contains("body-hls") {
            return 50
        }
        if source == "performance-video" { return 30 }
        if source == "performance" { return 20 }
        return 15
    }

    /// 给还没有来源标签的候选补上当前页签
    func tagCandidatesWithActiveTab() {
        let tag = activeTabTag()
        for index in candidates.indices where (candidates[index].sourceTabTitle ?? "").isEmpty {
            candidates[index].sourceTabTitle = tag
        }
    }

    /// 是否字幕文件地址
    static func isSubtitleURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        let bare = lower.components(separatedBy: "?").first ?? lower
        return bare.hasSuffix(".vtt") || bare.hasSuffix(".srt")
            || bare.hasSuffix(".ass") || bare.hasSuffix(".ssa")
    }

    /// 从文件名/路径猜测语言
    static func guessLanguage(from url: URL) -> String? {
        let text = (url.lastPathComponent + " " + url.path).lowercased()
        if text.contains("zh-hans") || text.contains("chs") || text.contains("zh-cn") || text.contains("简体") {
            return "简体中文"
        }
        if text.contains("zh-hant") || text.contains("cht") || text.contains("zh-tw") || text.contains("繁體") {
            return "繁體中文"
        }
        if text.contains("_zh") || text.contains("-zh") || text.contains(".zh.") || text.contains("中文") {
            return "中文"
        }
        if text.contains("_en") || text.contains("-en") || text.contains(".en.") || text.contains("english") {
            return "English"
        }
        if text.contains("_ja") || text.contains("-ja") || text.contains("japanese") {
            return "日本語"
        }
        if text.contains("_ko") || text.contains("-ko") || text.contains("korean") {
            return "한국어"
        }
        return nil
    }

    /// 字幕候选（不参与 m3u8 探测，直接标为可用）
    func addSubtitleCandidates(_ items: [(url: URL, name: String?, language: String?)],
                               source: Candidate.Source) {
        var changed = false
        for item in items {
            let id = item.url.absoluteString
            if let index = candidates.firstIndex(where: { $0.id == id }) {
                if !candidates[index].sources.contains(source) {
                    candidates[index].sources.insert(source)
                    changed = true
                }
                continue
            }
            var candidate = Candidate(id: id, url: item.url, title: item.name, sources: [source])
            candidate.isSubtitle = true
            candidate.subtitleLanguage = item.language ?? Self.guessLanguage(from: item.url)
            candidate.state = .available
            candidates.append(candidate)
            changed = true
            DiagnosticsLog.write("[字幕] 发现字幕 " + (candidate.subtitleLanguage ?? "-") + " " + id)
        }
        if changed { scheduleSortCandidates() }
    }

    // MARK: - 批量标题（前缀/后缀）

    private var titleAffixBackup: [String: String] = [:]

    var canUndoTitleAffix: Bool { !titleAffixBackup.isEmpty }

    struct TitleTemplate {
        var prefix = ""
        var middle = "{原名}"
        var suffix = ""
        var useReplace = false
        var find = ""
        var replace = ""
        var numberStart = 1

        static let variableTokens = ["{原名}", "{集数}", "{序号}", "{域名}"]

        var middleHasVariable: Bool {
            Self.variableTokens.contains { middle.contains($0) }
        }
    }

    /// 计算某条候选套用模板后的标题（预览与真正应用共用同一套逻辑）
    func titleTemplateResult(for candidate: Candidate, number: Int, template: TitleTemplate) -> String {
        var base = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = candidate.url.host ?? "未命名" }
        if template.useReplace, !template.find.isEmpty {
            base = base.replacingOccurrences(of: template.find, with: template.replace)
        }
        let episode = EpisodeIndex.parse(candidate.title).episode
        var middle = template.middle.isEmpty ? "{原名}" : template.middle
        middle = middle.replacingOccurrences(of: "{原名}", with: base)
        middle = middle.replacingOccurrences(of: "{集数}", with: episode.map { String(format: "%02d", $0) } ?? "")
        middle = middle.replacingOccurrences(of: "{序号}", with: String(number))
        middle = middle.replacingOccurrences(of: "{域名}", with: candidate.url.host ?? "")
        return (template.prefix + middle + template.suffix)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 按模板批量修改标题；返回实际修改的条数
    @discardableResult
    func applyTitleTemplate(_ template: TitleTemplate, onlySelected: Bool) -> Int {
        titleAffixBackup.removeAll()
        var changed = 0
        var number = template.numberStart
        for index in candidates.indices {
            guard candidates[index].isSelectable else { continue }
            if onlySelected && !candidates[index].selected { continue }
            let newTitle = titleTemplateResult(for: candidates[index], number: number, template: template)
            number += 1
            guard !newTitle.isEmpty, newTitle != candidates[index].title else { continue }

            titleAffixBackup[candidates[index].id] = candidates[index].title
            candidates[index].title = newTitle
            candidates[index].titleEditedByUser = true
            changed += 1
        }
        DiagnosticsLog.write("[候选] 批量标题 前缀=" + template.prefix
                             + " 中间=" + template.middle
                             + " 后缀=" + template.suffix
                             + (template.useReplace ? " 替换「" + template.find + "」→「" + template.replace + "」" : "")
                             + " 起始=" + String(template.numberStart)
                             + " 范围=" + (onlySelected ? "已勾选" : "全部未加入")
                             + " 修改=" + String(changed) + " 条")
        return changed
    }

    func undoTitleAffix() {
        guard !titleAffixBackup.isEmpty else { return }
        for (id, oldTitle) in titleAffixBackup {
            if let index = candidates.firstIndex(where: { $0.id == id }) {
                candidates[index].title = oldTitle
            }
        }
        DiagnosticsLog.write("[候选] 撤销批量标题 " + String(titleAffixBackup.count) + " 条")
        titleAffixBackup.removeAll()
    }

    func toggle(_ id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id }) else { return }
        candidates[index].selected.toggle()
    }

    func selectAllAvailable() {
        for index in candidates.indices where candidates[index].isSelectable {
            candidates[index].selected = true
        }
    }

    /// 按候选 id 批量选中/取消（供"全选当前筛选结果"使用）
    func select(ids: [String]) {
        let set = Set(ids)
        for index in candidates.indices where set.contains(candidates[index].id) {
            guard candidates[index].isSelectable else { continue }
            candidates[index].selected = true
        }
    }

    func clearSelection(ids: [String]) {
        let set = Set(ids)
        for index in candidates.indices where set.contains(candidates[index].id) {
            candidates[index].selected = false
        }
    }
    func clearSelection() {
        for index in candidates.indices { candidates[index].selected = false }
    }

    /// 清空候选：传 nil 清空全部；传来源则只摘掉该来源（条目若还有其他来源则保留）
    func clearCandidates(source: Candidate.Source? = nil) {
        guard let source else {
            DiagnosticsLog.write("[浏览器] 清空全部候选 \(candidates.count) 条")
            candidates.removeAll()
            return
        }
        let before = candidates.count
        for index in candidates.indices {
            candidates[index].sources.remove(source)
            candidates[index].selected = false
        }
        candidates.removeAll { $0.sources.isEmpty }
        DiagnosticsLog.write("[浏览器] 清空候选 来源=\(source.rawValue) \(before)→\(candidates.count) 条")
    }

    /// 标记已加入下载队列（灰显，避免重复添加）
    func markAdded(urls: [String]) {
        let set = Set(urls)
        for index in candidates.indices {
            var matched = set.contains(candidates[index].id)
            if !matched, let info = candidates[index].info, info.isMaster,
               info.variants.contains(where: { set.contains($0.url) }) {
                matched = true
            }
            if matched {
                candidates[index].addedToDownloads = true
                candidates[index].selected = false
            }
        }
    }

    var selectedCount: Int { candidates.filter { $0.selected }.count }

    var availableCount: Int { candidates.filter { $0.isSelectable }.count }

    /// 把已选候选交给下载队列，返回实际提交的地址
    func submitSelected() -> [(url: URL, title: String, httpContext: BrowserHTTPContext?)] {
        var result: [(url: URL, title: String, httpContext: BrowserHTTPContext?)] = []
        for candidate in candidates where candidate.selected && candidate.isSelectable {
            result.append(downloadPayload(for: candidate))
        }
        return result
    }

    /// 单条强制添加（仅用于 .unreachable 候选的“仍然添加”，不参与全选可用）
    func submitForce(id: String) -> [(url: URL, title: String, httpContext: BrowserHTTPContext?)] {
        guard let candidate = candidates.first(where: { $0.id == id }),
              !candidate.addedToDownloads else { return [] }
        return [downloadPayload(for: candidate)]
    }

    private func downloadPayload(for candidate: Candidate) -> (url: URL, title: String, httpContext: BrowserHTTPContext?) {
        var target = candidate.url
        var title = candidate.title
        if let variant = candidate.resolvedMasterVariant,
           let variantURL = URL(string: variant.url) {
            target = variantURL
            if let resolution = variant.resolution, !resolution.isEmpty { title += " \(resolution)" }
        }
        return (url: target, title: title, httpContext: candidate.httpContext)
    }

    // MARK: 页面提取

    func extractFromPage(completion: ((AddSummary, Bool, String) -> Void)? = nil) {
        let script = #"""
        (function(){
          try {
            var baseHref = location.href;
            var urls = {};
            var media = {};
            function add(u){ if (u && typeof u === 'string' && u.indexOf('http') === 0) { urls[u] = 1; } }
            function addMedia(u){
              try {
                if (!u || typeof u !== 'string') return;
                u = u.trim();
                if (!u || u.indexOf('blob:') === 0 || u.indexOf('data:') === 0) return;
                var abs = new URL(u, baseHref).href;
                if (!(abs.indexOf('http://') === 0 || abs.indexOf('https://') === 0)) return;
                media[abs] = baseHref;
              } catch(e){}
            }
            function scanJW(doc){
              try {
                var w = doc.defaultView;
                if (!w || !w.jwplayer) return;
                var jw = w.jwplayer;
                var players = [];
                try { var p0 = jw(); if (p0) players.push(p0); } catch(e){}
                var seenIds = {};
                var nodes = doc.querySelectorAll('[id]');
                var count = 0;
                for (var i=0; i<nodes.length && count < 8; i++) {
                  var id = nodes[i].id || '';
                  if (!id || seenIds[id]) continue;
                  var low = id.toLowerCase();
                  if (low.indexOf('player') < 0 && low.indexOf('video') < 0) continue;
                  seenIds[id] = 1; count++;
                  try { var p = jw(id); if (p) players.push(p); } catch(e){}
                }
                for (var j=0; j<players.length; j++) {
                  var pl = players[j];
                  try { var item = pl.getPlaylistItem && pl.getPlaylistItem(); if (item) { addMedia(item.file); var s1=item.sources||[]; for (var a=0;a<s1.length;a++) addMedia(s1[a].file || s1[a].src); } } catch(e){}
                  try { var cfg = pl.getConfig && pl.getConfig(); if (cfg) { addMedia(cfg.file); var s2=cfg.sources||[]; for (var b=0;b<s2.length;b++) addMedia(s2[b].file || s2[b].src); } } catch(e){}
                  try { var list = pl.getPlaylist && pl.getPlaylist(); if (list) { for (var c=0;c<list.length;c++) { addMedia(list[c].file); var s3=list[c].sources||[]; for (var d=0;d<s3.length;d++) addMedia(s3[d].file || s3[d].src); } } } catch(e){}
                }
              } catch(e){}
            }
            function scanDoc(doc, baseURL){
              try {
                if (baseURL) baseHref = baseURL;
                var links = doc.querySelectorAll('a[href]');
                for (var i=0;i<links.length;i++) {
                  add(links[i].href);
                  var href = links[i].getAttribute('href') || '';
                  if (/\.(m3u8|mp4)(\?|$)/i.test(href)) addMedia(href);
                }
                var nodes = doc.querySelectorAll('video, source');
                for (var j=0;j<nodes.length;j++) {
                  var n = nodes[j];
                  add(n.src); add(n.currentSrc);
                  addMedia(n.currentSrc);
                  addMedia(n.getAttribute && n.getAttribute('src'));
                  var ds = n.getAttribute && (n.getAttribute('data-src') || n.getAttribute('data-url'));
                  if (ds) addMedia(ds);
                }
                var metas = doc.querySelectorAll('meta[property="og:video"], meta[property="og:video:url"], meta[property="og:video:secure_url"], meta[name="twitter:player:stream"]');
                for (var k=0;k<metas.length;k++) if (metas[k].content) addMedia(metas[k].content);
                var scripts = doc.querySelectorAll('script:not([src])');
                var scriptSeen = 0;
                for (var s=0;s<scripts.length;s++) {
                  var txt = scripts[s].textContent || '';
                  if (!txt || txt.length > 500000) continue;
                  var re = /["']([^"']+\.(?:m3u8|mp4)(?:\?[^"']*)?)["']/gi;
                  var m;
                  while ((m = re.exec(txt)) !== null && scriptSeen < 20) {
                    addMedia(m[1]); scriptSeen++;
                  }
                }
                scanJW(doc);
                var frames = doc.querySelectorAll('iframe');
                for (var f=0;f<frames.length;f++) {
                  try {
                    var fd = frames[f].contentDocument;
                    if (fd) scanDoc(fd, frames[f].contentWindow.location.href);
                  } catch(e){}
                }
              } catch(e){}
            }
            scanDoc(document, location.href);
            baseHref = location.href;
            var live = window.getSelection ? String(window.getSelection()) : '';
            var cached = window.__planeSelection || '';
            // 实时选区优先级最高；点按钮时选区可能已被系统清空，回退到复制/选中时缓存的内容
            var sel = (live && live.trim().length > 0) ? live : cached;
            return JSON.stringify({ urls: Object.keys(urls), media: Object.keys(media), mediaFrames: media, selection: sel, usedCache: !(live && live.trim().length > 0) });
          } catch (e) { return JSON.stringify({ urls: [], media: [], mediaFrames: {}, selection: '' }); }
        })();
        """#
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self else { return }
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { completion?(AddSummary(), false, ""); return }

            let pageURLs = (object["urls"] as? [String] ?? []).filter { $0.lowercased().contains(".m3u8") }
            let mediaURLs = object["media"] as? [String] ?? []
            let mediaFrames = object["mediaFrames"] as? [String: String] ?? [:]
            var seenURLs = Set<String>()
            var candidateItems: [(url: String, sourcePage: String?)] = []
            for raw in mediaURLs + pageURLs {
                let lower = raw.lowercased()
                guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { continue }
                if seenURLs.insert(raw).inserted {
                    candidateItems.append((raw, mediaFrames[raw]))
                    if candidateItems.count >= 60 { break }
                }
            }
            let selection = object["selection"] as? String ?? ""
            let usedCache = (object["usedCache"] as? Bool) ?? false
            let selectionEntries = LinkParser.parse(selection).filter { $0.url.lowercased().contains(".m3u8") }
            let preview = String(selection.prefix(30))

            DispatchQueue.main.async {
                var pageSummary = AddSummary()
                for item in candidateItems {
                    let summary = self.addCandidates([LinkParser.Entry(title: nil, url: item.url)],
                                                     source: .page,
                                                     inspect: true,
                                                     sourcePageURL: item.sourcePage)
                    pageSummary.added += summary.added
                    pageSummary.duplicated += summary.duplicated
                    pageSummary.titleUpdated += summary.titleUpdated
                }
                let selectionSummary = self.addCandidates(selectionEntries, source: .selection, inspect: true)
                var total = AddSummary()
                total.added = pageSummary.added + selectionSummary.added
                total.duplicated = pageSummary.duplicated + selectionSummary.duplicated
                total.titleUpdated = pageSummary.titleUpdated + selectionSummary.titleUpdated
                completion?(total, usedCache, preview)
            }
        }
    }

    /// 从系统剪贴板提取 m3u8（会触发系统"允许粘贴"提示）
    func addFromClipboard() -> AddSummary {
        let text = UIPasteboard.general.string ?? ""
        guard !text.isEmpty else { return AddSummary() }
        let entries = LinkParser.parse(text).filter { $0.url.lowercased().contains(".m3u8") }
        guard !entries.isEmpty else { return AddSummary() }
        return addCandidates(entries, source: .clipboard, inspect: true)
    }

    static func extractLinks(from text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "https?://[^\\s\"'<>，。、）】\\]]+", options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            guard let r = Range(match.range, in: text) else { return nil }
            return String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;)]}）"))
        }
    }

    // MARK: 私有

    private var sortScheduled = false

    /// 候选排序合并：短时间内多次入库只排一次，避免频繁排序
    func scheduleSortCandidates() {
        guard !sortScheduled else { return }
        sortScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.sortScheduled = false
            self.sortCandidates()
        }
    }

    private func sortCandidates() {
        // 按「首次发现时间」排序（获取顺序，旧 → 新），时间相同再按标题
        candidates.sort { lhs, rhs in
            if lhs.firstSeenAt == rhs.firstSeenAt { return lhs.title < rhs.title }
            return lhs.firstSeenAt < rhs.firstSeenAt
        }
        }

    private func startInspect(_ id: String) {
        guard let candidate = candidates.first(where: { $0.id == id }) else { return }
        let url = candidate.url
        let sourcePage = candidate.sourcePageURL ?? activeTabURL()
        if candidate.sourcePageURL == nil, let sourcePage,
           let index = candidates.firstIndex(where: { $0.id == id }) {
            candidates[index].sourcePageURL = sourcePage
        }
        Task { [weak self] in
            guard let self else { return }
            let context = await self.captureHTTPContext(for: url, sourcePageURL: sourcePage)
            let result = await M3U8Inspector.inspect(url, context: context)
            DispatchQueue.main.async {
                guard let index = self.candidates.firstIndex(where: { $0.id == id }) else { return }
                self.candidates[index].httpContext = context
                self.apply(result, to: id)
            }
        }
    }

    /// 手动重试检测某个候选（重新抓取浏览器上下文）
    func reinspectCandidate(id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id }) else { return }
        candidates[index].state = .checking
        candidates[index].info = nil
        candidates[index].selectedVariantURL = nil
        DiagnosticsLog.write("[候选] 手动重试检测 \(candidates[index].url.absoluteString)")
        startInspect(id)
    }

    /// 捕获当前页签的浏览器上下文（Referer/UA/Cookies）
    func captureHTTPContext(for url: URL, sourcePageURL: String?) async -> BrowserHTTPContext {
        var context = BrowserHTTPContext(sourcePageURL: sourcePageURL,
                                         userAgent: nil,
                                         cookies: [],
                                         capturedAt: Date().timeIntervalSince1970)
        let customUA: String? = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume(returning: self.webView.customUserAgent)
            }
        }
        if let customUA, !customUA.isEmpty {
            context.userAgent = customUA
        }
        let cookieRecords: [CookieRecord] = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                let store = self.webView.configuration.websiteDataStore.httpCookieStore
                store.getAllCookies { cookies in
                    continuation.resume(returning: cookies.map { CookieRecord(cookie: $0) })
                }
            }
        }
        context.cookies = cookieRecords
        let topURL: String? = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                let value = self.tabs.activeTab?.url?.absoluteString
                continuation.resume(returning: (value?.isEmpty == false) ? value : nil)
            }
        }
        context.topPageURL = topURL ?? sourcePageURL
        if context.userAgent == nil || context.userAgent?.isEmpty == true {
            let ua: String? = await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    self.webView.evaluateJavaScript("navigator.userAgent") { result, _ in
                        continuation.resume(returning: result as? String)
                    }
                }
            }
            if let ua, !ua.isEmpty { context.userAgent = ua }
        }
        return context
    }

    private func apply(_ result: M3U8InspectResult, to id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .available(let info):
            candidates[index].info = info
            candidates[index].state = info.drm ? .invalid("受 DRM 保护") : .available
            candidates[index].isAutoHidden = false
            if info.drm { candidates[index].selected = false }
            mediaHint = nil
            if !info.subtitles.isEmpty {
                let base = candidates[index].url
                let items = info.subtitles.compactMap { sub -> (url: URL, name: String?, language: String?)? in
                    let resolved = URL(string: sub.url, relativeTo: base)?.absoluteString ?? sub.url
                    guard let url = URL(string: resolved) else { return nil }
                    return (url, sub.name, sub.language)
                }
                addSubtitleCandidates(items, source: .network)
            }
        case .invalid(let reason):
            candidates[index].state = .invalid(reason)
        case .unreachable(let reason):
            candidates[index].state = .unreachable(reason)
        }
        sortCandidates()
    }

    private func pollResourceEntries() {
        let script = """
        (function(){
          try {
            return JSON.stringify(performance.getEntriesByType('resource')
              .map(function(e){ return e.name; })
              .filter(function(u){ return /\\.(m3u8|vtt|srt|ass|ssa)(\\?|$)/i.test(u); }));
          } catch (e) { return '[]'; }
        })();
        """
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self,
                  let json = result as? String,
                  let data = json.data(using: .utf8),
                  let urls = try? JSONDecoder().decode([String].self, from: data),
                  !urls.isEmpty else { return }
            DispatchQueue.main.async {
                let subtitleURLs = urls.filter { Self.isSubtitleURL($0) }
                let videoURLs = urls.filter { !Self.isSubtitleURL($0) }
                if !videoURLs.isEmpty {
                    self.addCandidates(videoURLs.map { LinkParser.Entry(title: nil, url: $0) },
                                       source: .network, inspect: true)
                }
                if !subtitleURLs.isEmpty {
                    let items = subtitleURLs.compactMap { text -> (url: URL, name: String?, language: String?)? in
                        guard let url = URL(string: text) else { return nil }
                        return (url, nil, nil)
                    }
                    self.addSubtitleCandidates(items, source: .network)
                }
            }
        }
    }

    /// 长按链接 → 在新页签打开
    static let linkScript = """
    (function(){
      try {
        var timer = null;
        document.addEventListener('touchstart', function(e){
          var el = e.target;
          while (el && el.tagName !== 'A') { el = el.parentNode; }
          if (!el || !el.href) { return; }
          var href = el.href;
          timer = setTimeout(function(){
            try { window.webkit.messageHandlers.tablink.postMessage(href); } catch (err) {}
            timer = null;
          }, 650);
        }, true);
        document.addEventListener('touchend', function(){ if (timer) { clearTimeout(timer); timer = null; } }, true);
        document.addEventListener('touchmove', function(){ if (timer) { clearTimeout(timer); timer = null; } }, true);
      } catch (err) {}
    })();
    """

    static let hookScript = #"""
    (function(){
      try {
        var reportedURL = {};
        var blobReported = false;
        function abs(u){
          try { return new URL(String(u), document.baseURI).href; } catch (e) { return String(u || ''); }
        }
        function postMedia(obj){
          try { window.webkit.messageHandlers.media.postMessage(obj); } catch (e) {}
        }
        function isRequestMediaURL(u){
          if (!u || typeof u !== 'string') return false;
          var s = u.toLowerCase();
          if (s.indexOf('blob:') === 0 || s.indexOf('data:') === 0) return false;
          if (!(s.indexOf('http://') === 0 || s.indexOf('https://') === 0)) return false;
          return /\.(m3u8|mp4)(\?|#|$)/i.test(s) || /(m3u8|playlist|manifest|hls)/i.test(s);
        }
        function reportURL(u, source){
          try {
            if (!u || typeof u !== 'string') return;
            var a = abs(u);
            if (!isRequestMediaURL(a)) return;
            if (reportedURL[a]) return;
            reportedURL[a] = 1;
            postMedia({ type: 'url', url: a, source: source || 'hook', frame: location.href });
          } catch (e) {}
        }
        function reportMediaAny(u, source){
          try {
            if (!u || typeof u !== 'string') return;
            var a = abs(u);
            if (!(a.indexOf('http://') === 0 || a.indexOf('https://') === 0)) return;
            if (reportedURL[a]) return;
            reportedURL[a] = 1;
            postMedia({ type: 'url', url: a, source: source || 'media', frame: location.href });
          } catch (e) {}
        }
        function reportBlob(u, source, mime, size){
          if (blobReported) return;
          blobReported = true;
          postMedia({ type: 'blob', url: String(u || ''), source: source || 'media',
                      mime: String(mime || ''), size: (typeof size === 'number' ? size : 0),
                      frame: location.href });
        }
        function contentKind(ct){
          ct = String(ct || '').toLowerCase();
          if (!ct) return '';
          if (ct.indexOf('mpegurl') >= 0) return 'hls';
          if (ct.indexOf('video/mp4') >= 0 || ct.indexOf('video/quicktime') >= 0) return 'mp4';
          return '';
        }
        function reportResponse(url, ct, source){
          var k = contentKind(ct);
          if (k) reportMediaAny(url, source + '-' + k);
        }
        function isTextLike(ct){
          ct = String(ct || '').toLowerCase();
          return ct === '' || /text|json|xml|plain|mpegurl/i.test(ct);
        }
        function peekFetchBody(resp, url){
          try {
            var clone = resp.clone();
            if (!clone || !clone.body || !clone.body.getReader) return;
            var reader = clone.body.getReader();
            reader.read().then(function(chunk){
              try {
                if (chunk && chunk.value) {
                  var bytes = chunk.value;
                  var text = '';
                  if (window.TextDecoder) { text = new TextDecoder('utf-8').decode(bytes.slice(0, 512)); }
                  if (text.indexOf('#EXTM3U') >= 0) reportMediaAny(url, 'fetch-body-hls');
                }
              } catch (e) {}
              try { reader.cancel(); } catch (e) {}
            }).catch(function(){});
          } catch (e) {}
        }
        // fetch hook：请求 URL 关键词 + 响应类型/正文 #EXTM3U 识别
        if (window.fetch) {
          var originalFetch = window.fetch;
          window.fetch = function(input, init){
            try {
              var u0 = typeof input === 'string' ? input : (input && input.url);
              reportURL(u0, 'fetch');
            } catch (e) {}
            var p = originalFetch.apply(this, arguments);
            try {
              if (p && p.then) {
                p.then(function(resp){
                  try {
                    if (!resp) return;
                    var ct = (resp.headers && resp.headers.get('content-type')) || '';
                    var respURL = resp.url || (typeof input === 'string' ? input : (input && input.url));
                    reportResponse(respURL, ct, 'fetch-resp');
                    if (!contentKind(ct) && isTextLike(ct)) peekFetchBody(resp, respURL);
                  } catch (e) {}
                }).catch(function(){});
              }
            } catch (e) {}
            return p;
          };
        }
        // XHR hook：请求 URL + 响应类型/正文 #EXTM3U 识别
        var xhrOpen = XMLHttpRequest.prototype.open;
        var xhrSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url){
          try {
            this.__planeMediaURL = abs(url);
            reportURL(url, 'xhr');
          } catch (e) {}
          return xhrOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function(){
          try {
            var xhr = this;
            if (!xhr.__planeMediaHooked) {
              xhr.__planeMediaHooked = 1;
              xhr.addEventListener('load', function(){
                try {
                  var ct = xhr.getResponseHeader('content-type') || '';
                  var url = xhr.responseURL || xhr.__planeMediaURL || '';
                  reportResponse(url, ct, 'xhr-resp');
                  if (!contentKind(ct) && isTextLike(ct)) {
                    var rt = xhr.responseType || '';
                    if (rt === '' || rt === 'text') {
                      var t = String(xhr.responseText || '').slice(0, 512);
                      if (t.indexOf('#EXTM3U') >= 0) reportMediaAny(url, 'xhr-body-hls');
                    }
                  }
                } catch (e) {}
              });
            }
          } catch (e) {}
          return xhrSend.apply(this, arguments);
        };
        // 诊断：记录 blob/MSE，不将 blob 当作可下载地址
        try {
          if (window.URL && URL.createObjectURL) {
            var originalCreateObjectURL = URL.createObjectURL;
            URL.createObjectURL = function(obj){
              var out = originalCreateObjectURL.apply(this, arguments);
              try {
                var ctor = '';
                try { ctor = (obj && obj.constructor && obj.constructor.name) || ''; } catch (e) {}
                if (ctor === 'MediaSource' || ctor === 'ManagedMediaSource') {
                  reportBlob(out, 'createObjectURL', ctor, 0);
                } else if (obj && typeof obj.size === 'number') {
                  reportBlob(out, 'createObjectURL', obj.type || '', obj.size);
                }
              } catch (e) {}
              return out;
            };
          }
        } catch (e) {}
        function mediaFromNode(node){
          try {
            if (!node) return;
            var u = '';
            var tag = node.tagName || '';
            if (tag === 'VIDEO') u = node.currentSrc || node.src || node.getAttribute('src') || '';
            else if (tag === 'SOURCE') u = node.src || node.getAttribute('src') || '';
            if (!u) return;
            if (u.indexOf('blob:') === 0) { reportBlob(u, 'media-element', '', 0); return; }
            reportMediaAny(u, 'media-element');
          } catch (e) {}
        }
        function scanMedia(){
          try {
            var nodes = document.querySelectorAll('video, source');
            for (var i = 0; i < nodes.length; i++) mediaFromNode(nodes[i]);
            var metas = document.querySelectorAll('meta[property="og:video"], meta[property="og:video:url"], meta[property="og:video:secure_url"], meta[name="twitter:player:stream"]');
            for (var j = 0; j < metas.length; j++) {
              if (metas[j].content) reportMediaAny(metas[j].content, 'meta');
            }
            try {
              if (window.jwplayer) {
                var jw = window.jwplayer;
                var players = [];
                try { var p0 = jw(); if (p0) players.push(p0); } catch (e) {}
                var ids = ['vidPlayer'];
                var seenIds = {};
                var els = document.querySelectorAll('[id*="player"], [id*="video"], [id*="Player"], [id*="Video"]');
                for (var k = 0; k < els.length && k < 8; k++) {
                  if (els[k].id) ids.push(els[k].id);
                }
                for (var m = 0; m < ids.length; m++) {
                  if (!ids[m] || seenIds[ids[m]]) continue;
                  seenIds[ids[m]] = 1;
                  try { var p = jw(ids[m]); if (p) players.push(p); } catch (e) {}
                }
                for (var n = 0; n < players.length; n++) {
                  var pl = players[n];
                  try {
                    var item = pl.getPlaylistItem && pl.getPlaylistItem();
                    if (item) {
                      reportMediaAny(item.file, 'jwplayer');
                      var srcs = item.sources || [];
                      for (var a = 0; a < srcs.length; a++) reportMediaAny(srcs[a].file || srcs[a].src, 'jwplayer-source');
                    }
                  } catch (e) {}
                  try {
                    var cfg = pl.getConfig && pl.getConfig();
                    if (cfg) {
                      reportMediaAny(cfg.file, 'jwplayer-config');
                      var cs = cfg.sources || [];
                      for (var b = 0; b < cs.length; b++) reportMediaAny(cs[b].file || cs[b].src, 'jwplayer-config-source');
                    }
                  } catch (e) {}
                  try {
                    var list = pl.getPlaylist && pl.getPlaylist();
                    if (list) {
                      for (var c = 0; c < list.length; c++) {
                        reportMediaAny(list[c].file, 'jwplayer-playlist');
                        var ss = list[c].sources || [];
                        for (var d = 0; d < ss.length; d++) reportMediaAny(ss[d].file || ss[d].src, 'jwplayer-playlist-source');
                      }
                    }
                  } catch (e) {}
                }
              }
            } catch (e) {}
          } catch (e) {}
        }
        function scanPerformance(){
          try {
            if (!window.performance || !performance.getEntriesByType) return;
            var entries = performance.getEntriesByType('resource');
            for (var i = 0; i < entries.length; i++) {
              var e = entries[i];
              var u = e && e.name;
              if (!u) continue;
              var s = u.toLowerCase();
              if (/\.(m3u8)(\?|#|$)/i.test(s) || /(m3u8|playlist|manifest|hls)/i.test(s)) {
                reportURL(u, 'performance');
              } else if (/\.mp4(\?|#|$)/i.test(s) && e.initiatorType === 'video') {
                reportMediaAny(u, 'performance-video');
              }
            }
          } catch (e) {}
        }
        function scanAll(){
          try { if (document.hidden) return; } catch (e) {}
          scanMedia();
          scanPerformance();
        }
        try { setInterval(scanAll, 2000); } catch (e) {}
        try { window.__planeScanMedia = scanAll; } catch (e) {}
        // 缓存选区 / 复制内容：点按钮时选区常被系统清空，这里提前留一份
        try {
          document.addEventListener('selectionchange', function(){
            try {
              var t = String(window.getSelection());
              if (t && t.trim().length > 0) { window.__planeSelection = t; }
            } catch (e) {}
          }, true);
          document.addEventListener('copy', function(){
            try {
              var t = String(window.getSelection());
              if (t) { window.__planeSelection = t; }
            } catch (e) {}
          }, true);
        } catch (e) {}
        // window.open 一律在当前页打开
        window.open = function(u){
          try {
            if (u && typeof u === 'string' && u.indexOf('about:') !== 0 && u.indexOf('javascript:') !== 0) {
              window.location.href = u;
            }
          } catch (e) {}
          return window;
        };
      } catch (e) {}
    })();
    """#
}

extension BrowserModel: WKUIDelegate {
    /// target="_blank" 等新建窗口请求：一律在当前页打开
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "magnet" {
                let raw = url.absoluteString
                DiagnosticsLog.write("[浏览] 拦截弹窗磁力链接 " + String(raw.prefix(80)))
                DispatchQueue.main.async { self.onMagnetLink?(raw) }
                return nil
            }
            // about:blank / javascript: 这类弹窗没有实际地址，加载会把当前页变空白，直接忽略
            if scheme != "about" && scheme != "javascript" && scheme != "data" {
                webView.load(navigationAction.request)
                DispatchQueue.main.async { self.currentURL = url.absoluteString }
            }
        }
        return nil
    }
}

extension BrowserModel: WKNavigationDelegate {
    /// 拦截页面里的磁力链接（<a href="magnet:..."> / location.href='magnet:...'）
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, url.scheme?.lowercased() == "magnet" {
            let raw = url.absoluteString
            DiagnosticsLog.write("[浏览] 拦截页面磁力链接 " + String(raw.prefix(80)))
            decisionHandler(.cancel)
            DispatchQueue.main.async { self.onMagnetLink?(raw) }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        applyAdBlockState(for: webView.url?.host)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.async { self.currentURL = webView.url?.absoluteString ?? "" }
        pendingHTTPFallback = nil
        if let url = webView.url {
            recordVisit(url, title: webView.title)
            applyOverlayRules(for: webView, host: url.host ?? "")
        }
        applyAdBlockState(for: webView.url?.host)
        pollResourceEntries()
    }

    /// 自动补的 https 打不开时，回退一次 http（仅一次，用户显式写的协议不会被改）
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard let fallback = pendingHTTPFallback else { return }
        pendingHTTPFallback = nil
        DiagnosticsLog.write("[浏览器] 加载失败(" + String((error as NSError).code)
                             + ")，回退 " + fallback.absoluteString)
        var request = URLRequest(url: fallback)
        for (key, value) in RequestSettings.headers(for: fallback) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        webView.load(request)
    }

    /// 把「本站点是否拦截」的决定告知页面脚本，并在关闭时还原被处理过的元素
    private func applyAdBlockState(for host: String?) {
        let blocking = AdBlocker.shared.isBlocking(host: host)
        let flag = blocking ? "false" : "true"
        webView.evaluateJavaScript("window.__planeAdBlockOff = \(flag);", completionHandler: nil)
        guard !blocking else { return }
        webView.evaluateJavaScript("""
        (function(){
          try {
            var nodes = document.querySelectorAll('[data-plane-ab]');
            for (var i = 0; i < nodes.length; i++) {
              var el = nodes[i];
              el.style.pointerEvents = '';
              if (el.style.display === 'none') { el.style.display = ''; }
              el.removeAttribute('data-plane-ab');
            }
          } catch(e){}
        })();
        """, completionHandler: nil)
    }
}

extension BrowserModel: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "adblock" {
            let count = (message.body as? Int) ?? (message.body as? NSNumber)?.intValue ?? 0
            let host = webView.url?.host ?? "-"
            Task { @MainActor in
                AdBlocker.shared.noteBlocked(count, host: host)
            }
            return
        }
        if message.name == "tablink", let text = message.body as? String,
           let url = URL(string: text) {
            DispatchQueue.main.async {
                if self.tabs.newTab(url: url) {
                    DiagnosticsLog.write("[页签] 长按链接在新页签打开 " + text)
                }
            }
            return
        }
        if message.name == "followPick", let text = message.body as? String {
            DispatchQueue.main.async { self.onFollowPick?(text) }
            return
        }
        if message.name == "overlayPick", let text = message.body as? String {
            DispatchQueue.main.async { self.onOverlayPick?(text) }
            return
        }
        if message.name == "overlayFixedList", let text = message.body as? String {
            DispatchQueue.main.async { self.onOverlayFixedList?(text) }
            return
        }
        if message.name == "overlayRulesRequest" {
            let host = (message.body as? String) ?? ""
            if let view = message.webView {
                respondOverlayRules(host: host, to: view)
            }
            return
        }
        if message.name == "media" {
            handleMediaMessage(message)
            return
        }
        guard message.name == "sniff", let url = message.body as? String else { return }
        let frameURL = message.frameInfo.request.url?.absoluteString
        DispatchQueue.main.async {
            if Self.isSubtitleURL(url) {
                if let parsed = URL(string: url) {
                    self.addSubtitleCandidates([(parsed, nil, nil)], source: .network)
                }
            } else {
                let sourcePage = frameURL ?? self.activeTabURL()
                self.addCandidates([LinkParser.Entry(title: nil, url: url)], source: .network, inspect: true,
                                   sourcePageURL: sourcePage, silent: true, priority: 40, sourceTag: "sniff")
                let tabTitle = self.tabs.activeTab?.title
                for index in self.candidates.indices where self.candidates[index].sourceTabTitle == nil {
                    self.candidates[index].sourceTabTitle = tabTitle
                }
            }
        }
    }

    private func handleMediaMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        let type = (body["type"] as? String) ?? ""
        let frameFromBody = body["frame"] as? String
        let frameURL = message.frameInfo.request.url?.absoluteString ?? frameFromBody
        if type == "blob" {
            let mime = (body["mime"] as? String) ?? ""
            let size = (body["size"] as? NSNumber)?.int64Value ?? 0
            let source = (body["source"] as? String) ?? "media"
            DiagnosticsLog.write("[浏览器] 检测到 MSE/blob 播放 source=\(source) mime=\(mime) size=\(size) frame=\((frameURL ?? "-").prefix(160))")
            DispatchQueue.main.async {
                if self.mediaHint == nil {
                    if mime.contains("MediaSource") {
                        self.mediaHint = "检测到 MSE/blob 播放，尚未捕获 HLS 列表地址；请先播放几秒再点「提取」或重试"
                    } else {
                        self.mediaHint = "检测到 blob 媒体播放，暂时无法直接下载 blob 地址；正在尝试捕获底层媒体请求"
                    }
                }
            }
            return
        }
        guard type == "url",
              let raw = body["url"] as? String,
              let url = URL(string: raw),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let source = (body["source"] as? String) ?? "media"
        DiagnosticsLog.write("[浏览器] 媒体候选来源=\(source) url=\(raw.prefix(160)) frame=\((frameURL ?? "-").prefix(160))")
        DispatchQueue.main.async {
            let sourcePage = frameURL ?? self.activeTabURL()
            let priority = Self.discoveryPriority(source)
            self.addCandidates([LinkParser.Entry(title: nil, url: raw)], source: .network, inspect: true,
                               sourcePageURL: sourcePage, silent: true, priority: priority, sourceTag: source)
            let tabTitle = self.tabs.activeTab?.title
            for index in self.candidates.indices where self.candidates[index].sourceTabTitle == nil {
                self.candidates[index].sourceTabTitle = tabTitle
            }
        }
    }
}

// MARK: - WKWebView 包装

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 页面

private enum BrowserSheet: Identifiable {
    case history
    case bookmarks
    case candidates
    case queue
    case btTasks
    case headers
    case follow(FollowScout.Scout)

    var id: String {
        switch self {
        case .history: return "history"
        case .bookmarks: return "bookmarks"
        case .candidates: return "candidates"
        case .queue: return "queue"
        case .btTasks: return "btTasks"
        case .headers: return "headers"
        case .follow(let scout): return "follow-" + scout.pageURL.absoluteString
        }
    }
}

struct WebSnifferBrowser: View {
    @ObservedObject private var playback = PlaybackStore.shared
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var library: VideoLibrary
    @StateObject private var model = BrowserModel()
    @StateObject private var bookmarks = BookmarkStore.shared
    @StateObject private var adBlocker = AdBlocker.shared
    @StateObject private var btEngine = BtEngine.shared

    @State private var address = ""
    @State private var sheetRoute: BrowserSheet?
    @State private var showClearCandidatesConfirm = false
    @State private var pendingClearSource: Candidate.Source?
    @State private var extractHint: String?
    @State private var toast: String?
    @State private var magnetCandidate: String?
    @State private var showMagnetConfirm = false
    @State private var lastMagnet: String?
    @State private var lastMagnetAt = Date.distantPast
    @AppStorage("bt.enabled") private var btEnabled = true
    @State private var showFollowConfirm = false
    @State private var followScout: FollowScout.Scout?
    @State private var pickMode = false
    @State private var revealPrivate = false
    @State private var overlayChain: [OverlayChainLevel] = []
    @State private var showOverlayChainDialog = false
    @State private var overlayPickHost: String?
    @State private var overlayFixedList: [OverlayChainLevel] = []
    @State private var overlayFixedRequestID = ""
    @State private var overlayFixedBuffer: [OverlayChainLevel] = []
    @State private var showOverlayFixedSheet = false
    @State private var lastOverlayRule: (host: String, signature: String)?
    @State private var showUndoOverlay = false
    @AppStorage(BrowserDefaults.enabledKey) private var defaultURLsEnabled = false
    @State private var toastTask: Task<Void, Never>?

    /// 从追更列表进入时的上下文：用于嗅探回填
    private let initialURL: URL?
    private let backfillItemID: UUID?
    private let backfillEpisode: Int?
    private let onClose: (() -> Void)?

    init(initialURL: URL? = nil,
         backfillItemID: UUID? = nil,
         backfillEpisode: Int? = nil,
         onClose: (() -> Void)? = nil) {
        self.initialURL = initialURL
        self.backfillItemID = backfillItemID
        self.backfillEpisode = backfillEpisode
        self.onClose = onClose
    }

    static let coverInstallScript = """
    window.__hgCoverData = function(img) {
      try {
        const w = img.naturalWidth || 0, h = img.naturalHeight || 0;
        if (w < 60 || h < 60) return '';
        const scale = Math.min(1, 300 / w);
        const c = document.createElement('canvas');
        c.width = Math.max(1, Math.round(w * scale));
        c.height = Math.max(1, Math.round(h * scale));
        c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
        return c.toDataURL('image/jpeg', 0.8);
      } catch (e) { return ''; }
    };
    window.__hgCards = function() {
      const out = [];
      const anchors = Array.from(document.querySelectorAll('a[href]'))
        .filter(a => /\\/video\\//.test(a.getAttribute('href') || ''));
      for (const a of anchors) {
        const img = a.querySelector('img') || (a.parentElement ? a.parentElement.querySelector('img') : null);
        if (!img) continue;
        const data = window.__hgCoverData(img);
        if (!data) continue;
        out.push({ title: (a.getAttribute('title') || a.textContent || '').trim(), href: a.href, data: data });
      }
      return out;
    };
    window.__hgCaptureBatch = function(offset, size) {
      const all = window.__hgCards();
      return JSON.stringify(all.slice(offset, offset + size));
    };
    'ok';
    """

    static let preScrollScript = """
    const step = Math.max(200, window.innerHeight);
    const total = Math.max(document.body.scrollHeight, document.documentElement.scrollHeight);
    for (let y = 0; y < total; y += step) {
      window.scrollTo(0, y);
      await new Promise(r => setTimeout(r, 260));
    }
    window.scrollTo(0, 0);
    return 'ok';
    """

    /// 抓取当前页（多剧列表）里所有 blob 封面 → 存暂存池（预滚动 + 分批，上限 120）
    private func capturePageCovers() async {
        guard let view = model.tabs.activeWebView else {
            toast = "请先打开多剧列表页"
            return
        }
        _ = try? await view.evaluateJavaScript(Self.coverInstallScript)
        _ = try? await view.callAsyncJavaScript(Self.preScrollScript,
                                                 arguments: [:], in: nil, contentWorld: .page)

        var saved = 0
        var offset = 0
        let limit = 120
        let size = 10
        while offset < limit {
            let script = "return window.__hgCaptureBatch(" + String(offset) + ", " + String(size) + ");"
            let result: Any? = try? await view.callAsyncJavaScript(script,
                                                                  arguments: [:],
                                                                  in: nil,
                                                                  contentWorld: .page)
            guard let text = result as? String,
                  let data = text.data(using: .utf8),
                  let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  !array.isEmpty else { break }

            for row in array {
                let title = row["title"] as? String ?? ""
                let href = row["href"] as? String ?? ""
                let dataURL = row["data"] as? String ?? ""
                if FollowCoverPool.shared.add(title: title, href: href, dataURL: dataURL) { saved += 1 }
            }
            offset += size
            toast = "抓取中 \(offset) 张…"
            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        if saved > 0 {
            toast = "已抓取 \(saved) 张封面，添加追更时会自动使用"
            DiagnosticsLog.write("[封面池] 本页抓取 \(saved) 张")
        } else {
            toast = "未抓到封面（该页可能不是列表页）"
        }
    }

    static let pickScript = """
    if (!window.__hgPickInstalled) {
      window.__hgPickInstalled = true;
      document.addEventListener('click', function(e){
        if (!window.__hgPickOn) return;
        const a = (e.target && e.target.closest) ? e.target.closest('a[href]') : null;
        if (!a) return;
        const img = a.querySelector('img') || (a.parentElement ? a.parentElement.querySelector('img') : null);
        const data = (img && window.__hgCoverData) ? window.__hgCoverData(img) : '';
        e.preventDefault();
        e.stopPropagation();
        window.webkit.messageHandlers.followPick.postMessage(JSON.stringify({
          title: (a.getAttribute('title') || a.textContent || '').trim(),
          href: a.href,
          data: data || ''
        }));
      }, true);
    }
    window.__hgPickOn = %@;
    'ok';
    """

    private func togglePickMode() {
        pickMode.toggle()
        if pickMode {
            model.overlayPicking = false
            model.webView.evaluateJavaScript("window.__hgSetPick && window.__hgSetPick(false)")
        }
        guard let view = model.tabs.activeWebView else { return }
        _ = try? view.evaluateJavaScript(Self.coverInstallScript)
        let script = String(format: Self.pickScript, pickMode ? "true" : "false")
        _ = try? view.evaluateJavaScript(script)
        toast = pickMode ? "选剧模式：点击任意剧集卡片即可追更（不跳转）" : "已退出选剧模式"
        DiagnosticsLog.write("[浏览] 选剧模式 " + (pickMode ? "开启" : "关闭"))
    }

    private func handleFollowPick(_ text: String) async {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let href = object["href"] as? String,
              let url = URL(string: href) else { return }
        let title = (object["title"] as? String) ?? ""
        let dataURL = (object["data"] as? String) ?? ""
        if !dataURL.isEmpty {
            _ = FollowCoverPool.shared.add(title: title, href: href, dataURL: dataURL)
        }

        var cookies: [String: String] = [:]
        if let view = model.tabs.activeWebView {
            let store = view.configuration.websiteDataStore.httpCookieStore
            let all: [HTTPCookie] = await withCheckedContinuation { continuation in
                store.getAllCookies { continuation.resume(returning: $0) }
            }
            for cookie in all where url.host?.contains(cookie.domain.replacingOccurrences(of: ".", with: "")) == true {
                cookies[cookie.name] = cookie.value
            }
        }

        let outcome = await FollowScout.fetch(url, cookies: cookies, userAgent: nil)
        if let html = outcome.html, var scout = await FollowScout.scout(pageURL: url, html: html) {
            scout.cookies = cookies.isEmpty ? nil : cookies
            sheetRoute = .follow(scout)
            toast = "已抓取封面，请确认"
        } else {
            toast = "已抓封面；该剧集页需在此打开后点 🔔"
            model.load(url)
        }
    }

    struct OverlayChainLevel: Identifiable {
        let id = UUID()
        let signature: String
        let label: String
        let width: Int
        let height: Int
        var host: String? = nil
    }

    /// 切换"点选屏蔽"：开启后点击页面元素 → 选择层级 → 隐藏并记住；关闭后正常浏览
    private func toggleOverlayPick() {
        model.overlayPicking.toggle()
        let on = model.overlayPicking
        if on, pickMode {
            pickMode = false
            model.webView.evaluateJavaScript("window.__hgPickOn = false;")
        }
        model.webView.evaluateJavaScript("window.__hgSetPick && window.__hgSetPick(\(on ? "true" : "false"))")
        showToast(on ? "点选屏蔽已开启：点击页面元素即可屏蔽" : "已退出点选屏蔽，可正常浏览")
        DiagnosticsLog.write("[悬浮窗] 点选屏蔽 " + (on ? "开启（全 frame 捕获）" : "关闭"))
    }

    /// 选中某层后记录规则并立即生效
    private func applyOverlayRule(signature: String, host explicitHost: String? = nil) {
        guard !signature.isEmpty else { return }
        let topHost = (model.webView.url?.host ?? "").lowercased()
        let host = (explicitHost ?? overlayPickHost ?? topHost).lowercased()
        guard !host.isEmpty else { return }
        OverlayRulesStore.add(signature, host: host)
        lastOverlayRule = (host, signature)
        let rules = model.overlayRulesForHost(host)
        pushOverlayRules(rules, host: host)
        overlayPickHost = nil
        showUndoOverlay = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            showUndoOverlay = false
        }
        showToast("已屏蔽该元素（可撤销）")
        DiagnosticsLog.write("[悬浮窗] 已记录 " + signature + " @ " + host)
    }

    /// 撤销最近一次屏蔽
    private func undoLastOverlay() {
        guard let last = lastOverlayRule else {
            showToast("没有可撤销的屏蔽")
            return
        }
        OverlayRulesStore.remove(signature: last.1, host: last.0)
        pushOverlayRules(model.overlayRulesForHost(last.0), host: last.0)
        lastOverlayRule = nil
        showUndoOverlay = false
        showToast("已撤销上一次屏蔽")
        DiagnosticsLog.write("[悬浮窗] 撤销 " + last.1 + " @ " + last.0)
    }

    private func pushOverlayRules(_ rules: [String], host: String? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let text = String(data: data, encoding: .utf8) else { return }
        if let host, !host.isEmpty,
           let hostData = try? JSONSerialization.data(withJSONObject: [host]),
           let hostJSON = String(data: hostData, encoding: .utf8) {
            model.webView.evaluateJavaScript("window.__hgOverlaySetRulesForHost && window.__hgOverlaySetRulesForHost((\(hostJSON))[0], \(text));")
        } else {
            model.webView.evaluateJavaScript("window.__hgOverlaySetRules && window.__hgOverlaySetRules(\(text));")
        }
    }

    /// 点选回调：解析祖先链与来源 frame，弹层级选择
    private func handleOverlayPick(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let chain = object["chain"] as? [[String: Any]] else { return }
        let frame = object["frame"] as? String
        let rawHost = (object["host"] as? String) ?? URL(string: frame ?? "")?.host
        let host = rawHost?.lowercased()
        overlayPickHost = (host?.isEmpty == false) ? host : nil
        DiagnosticsLog.write("[点选] frame=\((frame ?? "-").prefix(120)) host=\(host ?? "-") chain=\(chain.count)")
        overlayChain = chain.compactMap { row in
            guard let signature = row["sig"] as? String,
                  let label = row["label"] as? String else { return nil }
            return OverlayChainLevel(signature: signature,
                                     label: label,
                                     width: row["w"] as? Int ?? 0,
                                     height: row["h"] as? Int ?? 0,
                                     host: overlayPickHost)
        }
        guard !overlayChain.isEmpty else { return }
        showOverlayChainDialog = true
    }

    /// 层叠元素列表（针对点不到的浮窗）
    private func overlayLevelLabel(_ index: Int, _ level: OverlayChainLevel) -> String {
        let names = ["手指下的元素", "父级（推荐）", "祖父级", "更高层"]
        let name = index < names.count ? names[index] : "第 " + String(index + 1) + " 层"
        let topHost = (model.webView.url?.host ?? "").lowercased()
        let hostNote: String
        if let h = level.host?.lowercased(), !h.isEmpty, h != topHost {
            hostNote = " · [" + h + "]"
        } else {
            hostNote = ""
        }
        return name + " · " + level.label + " " + String(level.width) + "×" + String(level.height) + hostNote
    }

    /// 层叠元素列表：向所有 frame 并发采集后汇总
    private func presentOverlayFixedList() {
        let requestID = UUID().uuidString
        overlayFixedRequestID = requestID
        overlayFixedBuffer = []
        let js = "window.__hgOverlayRequestFixedList && window.__hgOverlayRequestFixedList('" + requestID + "');"
        model.webView.evaluateJavaScript(js, completionHandler: nil)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard overlayFixedRequestID == requestID else { return }
            overlayFixedList = overlayFixedBuffer
            showOverlayFixedSheet = true
            DiagnosticsLog.write("[悬浮窗] 层叠列表采集完成 frames汇总=\(overlayFixedList.count) 条")
        }
    }

    private func handleOverlayFixedListChunk(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String,
              id == overlayFixedRequestID,
              let rows = object["items"] as? [[String: Any]] else { return }
        for row in rows {
            guard let signature = row["sig"] as? String,
                  let label = row["label"] as? String else { continue }
            let host = (row["host"] as? String)?.lowercased()
            let duplicate = overlayFixedBuffer.contains {
                $0.signature == signature && ($0.host ?? "") == (host ?? "")
            }
            if duplicate { continue }
            overlayFixedBuffer.append(OverlayChainLevel(signature: signature,
                                                        label: label,
                                                        width: row["w"] as? Int ?? 0,
                                                        height: row["h"] as? Int ?? 0,
                                                        host: host))
        }
    }

    /// 本页恢复显示（撤销悬浮窗屏蔽）
    private func restoreOverlayForCurrentPage() {
        Task {
            _ = try? await model.tabs.activeWebView?
                .evaluateJavaScript("window.__hgOverlayRestore ? window.__hgOverlayRestore() : 'noop'")
            DiagnosticsLog.write("[悬浮窗] 本页已恢复显示")
        }
        toast = "本页已恢复显示（刷新或重开页签后重新生效）"
    }

    /// 打开指定地址（全新会话 + 挂载后加载 + 一次重试），必要时抓取封面
    private func openInitialURL() async {
        // 未指定初始地址时，使用"浏览器默认打开网址"（最多 3 个，隐私页签）
        if initialURL == nil {
            guard BrowserDefaults.enabled else { return }
            let urls = BrowserDefaults.urls.compactMap { text -> URL? in
                let raw = text.contains("://") ? text : "https://" + text
                return URL(string: raw)
            }
            guard !urls.isEmpty else { return }
            _ = model.tabs.openFresh(urls: urls)
            address = "默认页"
            DiagnosticsLog.write("[浏览] 已打开默认网址 " + String(urls.count) + " 个（隐私页签）")
            return
        }
        guard let url = initialURL else { return }
        address = url.absoluteString
        guard model.tabs.openSingle(url: url) else {
            DiagnosticsLog.write("[浏览] 打开失败：页签已达上限")
            return
        }
        try? await Task.sleep(nanoseconds: 900_000_000)
        var current = model.webView.url?.absoluteString ?? ""
        if current.isEmpty || current.contains("about:blank") {
            DiagnosticsLog.write("[浏览] 首次未跳转，重试加载 " + url.absoluteString)
            model.load(url)
            try? await Task.sleep(nanoseconds: 900_000_000)
            current = model.webView.url?.absoluteString ?? ""
        }
        DiagnosticsLog.write("[浏览] 打开指定地址 " + url.absoluteString + " → "
                             + (current.isEmpty ? "nil" : current))
        if let id = backfillItemID {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await captureCoverIfNeeded(itemID: id)
        }
    }

    /// 在页面上下文里 fetch 封面并回传 base64（用于 CDN 拒绝普通请求的站点）
    private func captureCoverIfNeeded(itemID: UUID) async {
        guard let item = FollowStore.shared.items.first(where: { $0.id == itemID }),
              item.coverFile == nil else { return }
        guard let view = model.tabs.activeWebView else { return }
        let js = """
        const pick = () => document.querySelector('meta[property="og:image"]')?.content
          || document.querySelector('img[src*="/upload"], img[src*="cover"], img[src*="poster"]')?.src
          || '';
        const src = pick();
        if (!src) return '';
        const r = await fetch(src, { credentials: 'include' });
        const b = await r.blob();
        return await new Promise(res => { const fr = new FileReader(); fr.onload = () => res(fr.result); fr.readAsDataURL(b); });
        """
        let result: Any? = try? await view.callAsyncJavaScript(js,
                                                              arguments: [:],
                                                              in: nil,
                                                              contentWorld: .page)
        guard let text = result as? String,
              text.hasPrefix("data:image"),
              let base64 = text.split(separator: ",").last,
              let data = Data(base64Encoded: String(base64)) else {
            DiagnosticsLog.write("[追更] 浏览器内抓封面失败（未取到图片数据）")
            return
        }
        if let file = FollowCoverStore.save(data: data, id: itemID) {
            FollowStore.shared.update(id: itemID) { $0.coverFile = file }
            DiagnosticsLog.write("[追更] 封面已通过浏览器抓取保存")
        }
    }

    /// 抓取当前页并识别剧集信息，弹出确认面板
    private func prepareFollow() async {
        guard let url = model.webView.url else {
            toast = "请先打开剧集目录页"
            return
        }
        var html: String?
        if let value = try? await model.webView.evaluateJavaScript("document.documentElement.outerHTML") as? String {
            html = value
        }
        // 记录 UA 与该域 Cookie（用于后续自动检查通过 Cloudflare 等校验）
        var ua = ""
        if let value = try? await model.webView.evaluateJavaScript("navigator.userAgent") as? String {
            ua = value
        }
        var jar: [String: String] = [:]
        let cookieStore = model.webView.configuration.websiteDataStore.httpCookieStore
        let allCookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            cookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
        let host = url.host ?? ""
        for cookie in allCookies where host.contains(cookie.domain.replacingOccurrences(of: ".", with: "")) {
            jar[cookie.name] = cookie.value
        }

        if var scout = await FollowScout.scout(pageURL: url, html: html) {
            scout.userAgent = ua.isEmpty ? nil : ua
            scout.cookies = jar.isEmpty ? nil : jar
            sheetRoute = .follow(scout)
        } else {
            let fallback = FollowScout.Scout(seriesTitle: url.host ?? "未命名剧集",
                                             latestEpisode: 1,
                                             latestURL: nil,
                                             pageURL: url)
            sheetRoute = .follow(fallback)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                addressBar
                BrowserTabBar(engine: model.tabs) {
                    if !model.tabs.newTab(url: nil) {
                        toast = "最多 " + String(model.tabs.maxTabs) + " 个页签"
                    }
                }
                ZStack(alignment: .top) {
                    WebViewContainer(webView: model.webView)
                        .id(model.tabs.activeID)
                    if model.isLoading {
                        ProgressView(value: model.progress)
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                    }
                }
                bottomBar
            }
            }
            .onDisappear { playback.ensurePlaying() }
            .navigationTitle("找视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        if let onClose { onClose() } else { dismiss() }
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if showUndoOverlay {
                        Button("撤销") { undoLastOverlay() }
                            .font(.caption)
                    }
                    Button {
                        toggleOverlayPick()
                    } label: {
                        Image(systemName: model.overlayPicking ? "eye.slash.fill" : "eye.slash")
                    }
                    .contextMenu {
                        Button {
                            undoLastOverlay()
                        } label: {
                            Label("撤销上一次屏蔽", systemImage: "arrow.uturn.backward")
                        }
                        Button {
                            presentOverlayFixedList()
                        } label: {
                            Label("从层叠列表选择", systemImage: "square.stack.3d.up")
                        }
                    }
                    Button {
                        togglePickMode()
                    } label: {
                        Image(systemName: pickMode ? "hand.point.up.left.fill" : "hand.point.up.left")
                    }
                    Button {
                        Task { await capturePageCovers() }
                    } label: {
                        Image(systemName: "photo.stack")
                    }
                    Button {
                        Task { await prepareFollow() }
                    } label: {
                        Image(systemName: "bell.badge")
                    }
                    .disabled(model.webView.url == nil)
                    Button { toggleBookmark() } label: {
                        Image(systemName: isBookmarked ? "star.fill" : "star")
                            .foregroundStyle(isBookmarked ? Color.yellow : Color.accentColor)
                    }
                    adBlockMenu
                    Button { sheetRoute = .history } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    Button { sheetRoute = .bookmarks } label: {
                        Image(systemName: "book")
                    }
                    Button { sheetRoute = .headers } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    Menu {
                        Button("清空全部候选") {
                            pendingClearSource = nil
                            showClearCandidatesConfirm = true
                        }
                        Divider()
                        ForEach(Candidate.Source.allCases, id: \.self) { source in
                            Button("仅清空「\(source.rawValue)」") {
                                pendingClearSource = source
                                showClearCandidatesConfirm = true
                            }
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(model.candidates.isEmpty)
                }
            }
            .confirmationDialog(pendingClearSource == nil
                                ? "清空全部候选？"
                                : "清空「\(pendingClearSource!.rawValue)」来源的候选？",
                                isPresented: $showClearCandidatesConfirm,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    model.clearCandidates(source: pendingClearSource)
                    pendingClearSource = nil
                }
                Button("取消", role: .cancel) { pendingClearSource = nil }
            } message: {
                Text("清空后无法恢复；已加入下载队列的任务不受影响。")
            }
            .task {
                model.onFollowPick = { text in
                    Task { await handleFollowPick(text) }
                }
                model.onOverlayPick = { text in
                    handleOverlayPick(text)
                }
                model.onOverlayFixedList = { text in
                    handleOverlayFixedListChunk(text)
                }
                model.onMagnetLink = { raw in
                    handleMagnet(raw)
                }
                await openInitialURL()
                if let host = model.webView.url?.host {
                    model.applyOverlayRules(for: model.webView, host: host)
                }
            }
            .onChange(of: model.candidates.count) { _ in
                guard let id = backfillItemID, let episode = backfillEpisode else { return }
                guard let candidate = model.candidates.last(where: {
                    $0.url.absoluteString.lowercased().contains(".m3u8")
                }) else { return }
                FollowStore.shared.setMedia(id: id, episode: episode, url: candidate.url.absoluteString)
                FollowWindowManager.shared.reconcile(itemID: id, reason: "浏览器回填直链")
            }
            .confirmationDialog("选择要屏蔽的层级",
                                isPresented: $showOverlayChainDialog,
                                titleVisibility: .visible) {
                ForEach(Array(overlayChain.enumerated()), id: \.element.id) { index, level in
                    Button(overlayLevelLabel(index, level)) {
                        applyOverlayRule(signature: level.signature, host: level.host)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("默认选「父级」通常才是一个完整的浮窗；选错可用「撤销」恢复。")
            }
            .sheet(isPresented: $showOverlayFixedSheet) {
                OverlayFixedListSheet(items: overlayFixedList) { signature, host in
                    applyOverlayRule(signature: signature, host: host)
                    showOverlayFixedSheet = false
                }
            }
            .sheet(item: $sheetRoute) { route in
                switch route {
                case .history:
                    BrowserHistorySheet(model: model) { url in
                        address = url
                        guard let parsed = URL(string: url) else { return }
                        if url.lowercased().contains(".m3u8") {
                            model.addManual(parsed)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                sheetRoute = .candidates
                            }
                        } else {
                            model.load(parsed)
                        }
                    }
                case .bookmarks:
                    BookmarksSheet(store: bookmarks) { url in
                        address = url
                        guard let parsed = URL(string: url) else { return }
                        if url.lowercased().contains(".m3u8") {
                            // 收藏的是直链：直接进候选，而不是把播放列表当网页显示
                            model.addManual(parsed)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                sheetRoute = .candidates
                            }
                        } else {
                            model.load(parsed)
                        }
                    }
                case .candidates:
                    CandidateSheet(model: model, library: library) { items in
                        for item in items {
                            Task {
                                let verdict = await CodecProbe.probe(playlistURL: item.url, codecsHint: nil, context: item.httpContext)
                                DiagnosticsLog.write("[编码预检] \(item.title) \(verdict.detail) 支持=\(verdict.supported)")
                                await MainActor.run {
                                    downloads.start(url: item.url,
                                                    title: item.title,
                                                    codecStatus: AddDownloadView.codecStatusText(verdict),
                                                    httpContext: item.httpContext)
                                }
                            }
                        }
                        model.markAdded(urls: items.map { $0.url.absoluteString })
                        model.clearSelection()
                        sheetRoute = nil
                        showToast("已加入下载队列 \(items.count) 个")
                    }
                case .queue:
                    QueueOverviewSheet()
                case .btTasks:
                    NavigationStack {
                        BtTaskListView(isSheetRoot: true, onRequestClose: {
                            sheetRoute = nil
                        })
                    }
                case .headers:
                    HeadersSettingsView()
                case .follow(let scout):
                    FollowConfirmSheet(scout: scout)
                }
            }
            .alert("提取结果", isPresented: Binding(
                get: { extractHint != nil },
                set: { if !$0 { extractHint = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(extractHint ?? "")
            }
            .alert("添加到磁力下载？", isPresented: $showMagnetConfirm) {
                Button("添加到 BT 下载") { confirmAddMagnet() }
                Button("取消", role: .cancel) { magnetCandidate = nil }
            } message: {
                Text(magnetConfirmMessage)
            }
            .overlay(alignment: .bottom) {
                if let toast {
                    Text(toast)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.bottom, 56)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .onDisappear { model.teardown() }
        }
    }

    private var adBlockMenu: some View {
        Menu {
            Toggle("广告拦截（实验）", isOn: Binding(
                get: { adBlocker.isEnabled },
                set: { on in
                    adBlocker.isEnabled = on
                    model.reload()
                }
            ))
            if let host = model.webView.url?.host, !host.isEmpty {
                Button(adBlocker.isBlocking(host: host) ? "本站点关闭拦截" : "本站点开启拦截") {
                    adBlocker.setBlocking(!adBlocker.isBlocking(host: host), forHost: host)
                    model.reload()
                }
            }
            Button("刷新页面") { model.reload() }
        } label: {
            Image(systemName: adBlocker.isEnabled ? "shield.lefthalf.filled" : "shield.slash")
        }
    }

    private var isPrivateActive: Bool {
        model.tabs.activeTab?.isPrivate == true
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            TextField("网页地址或 m3u8 链接",
                      text: Binding(
                        get: {
                            (isPrivateActive && !revealPrivate) ? "默认页（地址已隐藏）" : address
                        },
                        set: { value in
                            if isPrivateActive && !revealPrivate { return }
                            address = value
                        }
                      ))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .onSubmit { submit() }
                .disabled(isPrivateActive && !revealPrivate)
                .onLongPressGesture(minimumDuration: 3) {
                    guard isPrivateActive else { return }
                    revealPrivate = true
                    toast = "已临时显示真实地址（5 秒）"
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        revealPrivate = false
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))

            Button {
                address = UIPasteboard.general.string ?? address
            } label: {
                Image(systemName: "doc.on.clipboard")
                    .frame(width: 34, height: 34)
            }

            Button("打开") { submit() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            Button { model.goBack() } label: { Image(systemName: "chevron.left") }
            Button { model.goForward() } label: { Image(systemName: "chevron.right") }
            Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }

            Spacer()

            Button(action: extractFromPage) {
                Label("提取", systemImage: "doc.text.magnifyingglass")
            }

            Button {
                pasteFromClipboard()
            } label: {
                Label("粘贴", systemImage: "doc.on.clipboard")
            }

            if !downloads.tasks.isEmpty {
                Button {
                    sheetRoute = .queue
                } label: {
                    Label("下载中 \(downloads.activeCount)", systemImage: "arrow.down.circle")
                }
            }
            if btEnabled {
                Button {
                    sheetRoute = .btTasks
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "bolt.circle")
                        if btTaskCount > 0 {
                            Text("\(btTaskCount)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.red, in: Capsule())
                                .offset(x: 7, y: -5)
                        }
                    }
                }
                .accessibilityLabel("磁力下载任务" + (btTaskCount > 0 ? "，\(btTaskCount) 个" : ""))
            }

            Button {
                sheetRoute = .candidates
            } label: {
                Label("\(model.candidates.count)", systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(model.candidates.isEmpty)
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
    }

    private var btTaskCount: Int { btEngine.tasks.count }

    private var currentLink: String {
        let live = model.currentURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return live.isEmpty ? address.trimmingCharacters(in: .whitespacesAndNewlines) : live
    }

    private var isBookmarked: Bool {
        let link = currentLink
        return !link.isEmpty && bookmarks.contains(link)
    }

    private func extractFromPage() {
        model.extractFromPage { summary, usedCache, preview in
            if summary.hasVisibleChange {
                sheetRoute = .candidates
            }
            var text = summary.feedback
            if usedCache, !preview.isEmpty {
                text += "（已使用上次选中：\(preview)…）"
            }
            showToast(text)
        }
    }

    private func pasteFromClipboard() {
        if let raw = UIPasteboard.general.string,
           raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("magnet:") {
            handleMagnet(raw)
            return
        }
        let summary = model.addFromClipboard()
        if summary.hasVisibleChange {
            sheetRoute = .candidates
        }
        showToast(summary.feedback)
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { toast = text }
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { toast = nil }
        }
    }

    private func toggleBookmark() {
        let link = currentLink
        guard let parsed = URL(string: link), parsed.scheme != nil else {
            extractHint = "当前没有可收藏的地址"
            return
        }
        let title = model.pageTitle.isEmpty ? BookmarkStore.fallbackTitle(link) : model.pageTitle
        bookmarks.toggle(url: link, title: title)
    }

    private var magnetConfirmMessage: String {
        guard let raw = magnetCandidate else { return "" }
        var lines: [String] = []
        if let name = BrowserMagnetHandler.displayName(from: raw), !name.isEmpty {
            lines.append("名称：" + name)
        } else {
            lines.append("名称：未提供")
        }
        if let hash = BrowserMagnetHandler.shortHash(from: raw) {
            lines.append("哈希：" + hash + "…")
        }
        lines.append("确认后将加入 BT 下载（获取元数据并下载所选文件）。")
        return lines.joined(separator: "\n")
    }

    /// 地址栏 / 页面链接 / 弹窗捕获到的磁力链接统一入口（确认后添加）
    private func handleMagnet(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let magnet = BrowserMagnetHandler.normalized(trimmed) else {
            showToast("无效的磁力链接（需包含 xt=urn:btih:）")
            DiagnosticsLog.write("[浏览] 忽略无效磁力链接 " + String(trimmed.prefix(80)))
            return
        }
        guard btEnabled else {
            showToast("磁力下载已在设置中关闭，请到 设置 → 磁力下载（BT）开启")
            DiagnosticsLog.write("[浏览] 捕获磁力但 bt.enabled 已关闭")
            return
        }
        let now = Date()
        if lastMagnet == magnet, now.timeIntervalSince(lastMagnetAt) < 2.0 { return }
        lastMagnet = magnet
        lastMagnetAt = now
        magnetCandidate = magnet
        showMagnetConfirm = true
        DiagnosticsLog.write("[浏览] 捕获磁力链接 " + String(magnet.prefix(90)))
    }

    private func confirmAddMagnet() {
        guard let raw = magnetCandidate,
              let magnet = BrowserMagnetHandler.normalized(raw) else {
            magnetCandidate = nil
            return
        }
        BtEngine.shared.ensureStarted()
        if let id = BtEngine.shared.add(magnet: magnet) {
            showToast("已添加磁力任务，可在底部「磁力」入口查看")
            DiagnosticsLog.write("[浏览] 磁力已加入 BT 下载 taskId=" + String(id.prefix(8))
                                 + " magnet=" + String(magnet.prefix(80)))
        } else {
            showToast("添加失败：磁力链接无效或磁力下载已关闭")
        }
        magnetCandidate = nil
    }

    private func submit() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("magnet:") {
            address = text
            handleMagnet(text)
            return
        }
        guard let resolved = AddressNormalizer.resolve(text) else {
            extractHint = "请输入网址，例如 example.com 或 https://…"
            return
        }
        let url = resolved.url
        if resolved.url.absoluteString != text {
            DiagnosticsLog.write("[浏览器] 规范化 " + text + " → " + resolved.url.absoluteString)
        }
        address = resolved.url.absoluteString
        if resolved.url.absoluteString.lowercased().contains(".m3u8") {
            model.addManual(url)
            sheetRoute = .candidates
        } else {
            model.load(url, fallbackHTTP: resolved.autoHTTPS)
        }
    }
}

// MARK: - 候选行

struct CandidateRow: View {
    @Binding var candidate: Candidate
    let onToggle: () -> Void
    var onCommitURL: () -> Void = {}
    var onRetry: () -> Void = {}
    var onForceAdd: () -> Void = {}
    var showRecoveryActions: Bool = false

    @FocusState private var urlFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggle) {
                Image(systemName: candidate.selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(candidate.isSelectable ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(!candidate.isSelectable)

            VStack(alignment: .leading, spacing: 3) {
                TextField("标题", text: Binding(
                    get: { candidate.title },
                    set: { candidate.title = $0; candidate.titleEditedByUser = true }
                ))
                .font(.subheadline.weight(.medium))
                .textFieldStyle(.plain)
                .submitLabel(.done)

                Text(candidate.subtitle)
                    .font(.caption)
                    .foregroundStyle(candidate.isSelectable ? Color.secondary : Color.red)

                if let info = candidate.info, info.isMaster, info.variants.count > 1 {
                    HStack(spacing: 4) {
                        Text("码率")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Picker("码率", selection: variantBinding) {
                            Text(defaultVariantLabel).tag("")
                            ForEach(candidate.sortedMasterVariants, id: \.url) { variant in
                                Text(Candidate.variantLabel(variant)).tag(variant.url)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .font(.caption2)
                        .tint(.accentColor)
                        .disabled(candidate.addedToDownloads)
                    }
                }

                HStack(spacing: 6) {
                    Text(candidate.seenTimeText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(candidate.sourcesText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if candidate.addedToDownloads {
                        Text("已加入")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.18), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }

                TextField("下载地址", text: $candidate.urlDraft, axis: .vertical)
                    .font(.caption2)
                    .textFieldStyle(.plain)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .lineLimit(1...3)
                    .focused($urlFocused)
                    .onSubmit { commit() }

                if let error = candidate.draftError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else if candidate.hasDraftChange {
                    Button("应用新地址并重新检测") { commit() }
                        .font(.caption2.weight(.semibold))
                } else if !candidate.url.absoluteString.lowercased().contains(".m3u8") {
                    Text("注意：该地址不是 m3u8 播放列表，可能无法下载")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                if showRecoveryActions, candidate.isUnreachable, !candidate.addedToDownloads {
                    HStack(spacing: 8) {
                        Button("重试检测") { onRetry() }
                        Button("仍然添加") { onForceAdd() }
                    }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
        }
        .onChange(of: urlFocused) { focused in
            if !focused, candidate.hasDraftChange, candidate.draftError == nil {
                commit()
            }
        }
    }

    private func commit() {
        guard candidate.draftError == nil, candidate.hasDraftChange else { return }
        urlFocused = false
        onCommitURL()
    }

    private var defaultVariantLabel: String {
        guard let info = candidate.info, info.isMaster, !info.variants.isEmpty,
              let best = info.variants.max(by: { ($0.bandwidth ?? 0) < ($1.bandwidth ?? 0) }) else {
            return "自动最高（默认）"
        }
        let res = (best.resolution ?? "").isEmpty ? "未知分辨率" : (best.resolution ?? "")
        return "自动最高（\(res)）"
    }

    private var variantBinding: Binding<String> {
        Binding(get: {
            guard let selected = candidate.selectedVariantURL,
                  let info = candidate.info,
                  info.isMaster,
                  info.variants.contains(where: { $0.url == selected }) else {
                return ""
            }
            return selected
        }, set: { value in
            candidate.selectedVariantURL = value.isEmpty ? nil : value
        })
    }
}

// MARK: - 候选面板

private struct CandidateSheet: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var library: VideoLibrary
    let onAdd: ([(url: URL, title: String, httpContext: BrowserHTTPContext?)]) -> Void

    @State private var pendingClearSource: Candidate.Source?
    @State private var showClearConfirm = false
    /// 类型筛选：0 全部 / 1 视频 / 2 字幕
    @State private var typeFilter = 0
    @State private var tabFilter = ""
    @State private var showOtherCandidates = false
    @State private var sheetKind: SheetKind?

    enum SheetKind: Identifiable {
        case titleAffix
        case subtitleTarget(Candidate)

        var id: String {
            switch self {
            case .titleAffix: return "affix"
            case .subtitleTarget(let candidate): return "sub-" + candidate.id
            }
        }
    }

    private var tabTitles: [String] {
        var seen: [String] = []
        for tab in model.tabs.tabs {
            let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, title != "新页签", !seen.contains(title) {
                seen.append(title)
            }
        }
        for candidate in model.candidates {
            if let title = candidate.sourceTabTitle, !title.isEmpty, !seen.contains(title) {
                seen.append(title)
            }
        }
        return seen
    }

    /// 当前筛选结果中可加入的候选 id
    private var visibleSelectableIDs: [String] {
        visibleIndices.compactMap { index in
            let candidate = model.candidates[index]
            return candidate.isSelectable ? candidate.id : nil
        }
    }

    private var visibleSelectedCount: Int {
        visibleSelectableIDs.reduce(0) { partial, id in
            let selected = model.candidates.first { $0.id == id }?.selected ?? false
            return partial + (selected ? 1 : 0)
        }
    }

    private var currentSelectionTitle: String {
        let total = visibleSelectableIDs.count
        if total == 0 { return "全选（当前 0 条）" }
        return visibleSelectedCount == total
            ? "取消全选（当前 \(total) 条）"
            : "全选（当前 \(total) 条）"
    }

    private var filteredIndices: [Int] {
        model.candidates.indices.filter { index in
            let candidate = model.candidates[index]
            if !tabFilter.isEmpty, (candidate.sourceTabTitle ?? "") != tabFilter {
                return false
            }
            switch typeFilter {
            case 1: return !candidate.isSubtitle
            case 2: return candidate.isSubtitle
            default: return true
            }
        }
    }

    private var visibleIndices: [Int] {
        filteredIndices.filter { index in
            showOtherCandidates || !model.candidates[index].isAutoHidden
        }
    }

    private var hiddenCandidateCount: Int {
        filteredIndices.filter { model.candidates[$0].isAutoHidden }.count
    }

    @ViewBuilder
    private func subtitleRow(index: Int) -> some View {
        let candidate = model.candidates[index]
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "captions.bubble")
                .font(.system(size: 18))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 4) {
                Text(candidate.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text("字幕")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.blue.opacity(0.15), in: Capsule())
                        .foregroundStyle(.blue)
                    if let language = candidate.subtitleLanguage {
                        Text(language)
                    }
                    Text(candidate.url.pathExtension.uppercased())
                    Text(candidate.sourcesText)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("下载") { sheetKind = .subtitleTarget(candidate) }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.borderless)
        }
    }

    private var clearTitle: String {
        if let source = pendingClearSource {
            return "清空「\(source.rawValue)」来源的候选？"
        }
        return "清空全部候选？"
    }

    var body: some View {
        NavigationStack {
            List {
                if let hint = model.mediaHint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if model.candidates.isEmpty {
                    Text("暂未发现视频，试试播放页面里的视频后再看。")
                        .foregroundStyle(.secondary)
                } else if visibleIndices.isEmpty {
                    Text("正在检测视频地址…")
                        .foregroundStyle(.secondary)
                }
                Section {
                    Picker("类型", selection: $typeFilter) {
                        Text("全部").tag(0)
                        Text("视频").tag(1)
                        Text("字幕").tag(2)
                    }
                    .pickerStyle(.segmented)
                    if model.tabs.tabs.count > 1, !tabTitles.isEmpty {
                        Picker("来源页签", selection: $tabFilter) {
                            Text("全部页签").tag("")
                            ForEach(tabTitles, id: \.self) { title in
                                Text(title).tag(title)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                }

                ForEach(visibleIndices, id: \.self) { index in
                    if model.candidates[index].isSubtitle {
                        subtitleRow(index: index)
                    } else {
                        CandidateRow(candidate: $model.candidates[index],
                                     onToggle: { model.toggle(model.candidates[index].id) },
                                     onCommitURL: { model.commitCandidateURL(id: model.candidates[index].id) },
                                     onRetry: { model.reinspectCandidate(id: model.candidates[index].id) },
                                     onForceAdd: {
                                         let items = model.submitForce(id: model.candidates[index].id)
                                         if !items.isEmpty { onAdd(items) }
                                     },
                                     showRecoveryActions: true)
                    }
                }
                if hiddenCandidateCount > 0 {
                    Section {
                        Button(showOtherCandidates
                               ? "收起其他媒体（\(hiddenCandidateCount) 条）"
                               : "显示其他媒体/未验证（\(hiddenCandidateCount) 条）") {
                            showOtherCandidates.toggle()
                        }
                        .font(.footnote)
                        .buttonStyle(.borderless)
                    } footer: {
                        Text("自动发现的备选、未验证或非 HLS 链接默认折叠；展开后可查看或重试。")
                    }
                }
            }
            .navigationTitle("候选（\(model.selectedCount)/\(model.candidates.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog(clearTitle,
                                isPresented: $showClearConfirm,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    model.clearCandidates(source: pendingClearSource)
                    pendingClearSource = nil
                }
                Button("取消", role: .cancel) { pendingClearSource = nil }
            } message: {
                Text("清空后无法恢复；已加入下载队列的任务不受影响。")
            }
            .sheet(item: $sheetKind) { kind in
                switch kind {
                case .titleAffix:
                    TitleAffixSheet(model: model)
                case .subtitleTarget(let candidate):
                    SubtitleDownloadSheet(candidate: candidate, library: library) { message in
                        DiagnosticsLog.write("[字幕] " + message)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        sheetKind = .titleAffix
                    } label: {
                        Label("批量标题", systemImage: "textformat")
                    }
                    .disabled(model.candidates.isEmpty)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button("全选所有（含未筛选）") {
                            model.selectAllAvailable()
                        }
                        Button("取消所有选择") {
                            model.clearSelection()
                        }
                        Divider()
                        Button("清空全部") {
                            pendingClearSource = nil
                            showClearConfirm = true
                        }
                        Divider()
                        ForEach(Candidate.Source.allCases, id: \.self) { source in
                            Button("仅清空「\(source.rawValue)」") {
                                pendingClearSource = source
                                showClearConfirm = true
                            }
                        }
                    } label: {
                        Label("清空", systemImage: "trash")
                    }
                    .disabled(model.candidates.isEmpty)
                }
                ToolbarItem(placement: .bottomBar) {
                    HStack {
                        Button(currentSelectionTitle) {
                            if visibleSelectableIDs.isEmpty { return }
                            if visibleSelectedCount == visibleSelectableIDs.count {
                                model.clearSelection(ids: visibleSelectableIDs)
                            } else {
                                model.select(ids: visibleSelectableIDs)
                            }
                        }
                        .disabled(visibleSelectableIDs.isEmpty)
                        Spacer()
                        Button("添加 \(model.selectedCount) 个") {
                            onAdd(model.submitSelected())
                        }
                        .disabled(model.selectedCount == 0)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @Environment(\.dismiss) private var dismiss
}

// MARK: - 请求头设置

struct HeadersSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var profiles: [RequestProfile] = RequestSettings.profiles
    @State private var editing: RequestProfile?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(profiles.indices, id: \.self) { index in
                        Button {
                            editing = profiles[index]
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(profiles[index].name.isEmpty ? "未命名" : profiles[index].name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(Color.primary)
                                    Spacer()
                                    Toggle("", isOn: Binding(
                                        get: { profiles[index].enabled },
                                        set: { profiles[index].enabled = $0 }
                                    ))
                                    .labelsHidden()
                                }
                                HStack(spacing: 6) {
                                    Text(profiles[index].displayName)
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                    let hits = profiles[index].hitCount ?? 0
                                    if hits > 0 {
                                        Text("命中 \(hits) 次")
                                            .font(.caption2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                if !profiles[index].userAgent.isEmpty {
                                    Text("UA: \(profiles[index].userAgent.prefix(48))…")
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                profiles.remove(at: index)
                            }
                        }
                    }
                } header: {
                    Text("规则")
                } footer: {
                    Text("匹配规则：精确域名 play.abc.com；后缀 .abc.com 匹配该域名及所有子域；域名留空表示对所有网址生效。优先级：精确 > 后缀 > 默认。")
                }

                Section {
                    Button {
                        editing = RequestProfile(id: UUID(), name: "", hostPattern: "",
                                                  referer: "", userAgent: "", enabled: true)
                    } label: {
                        Label("新增规则…", systemImage: "plus.circle")
                    }
                }

                Section {
                    Button("重置命中计数") {
                        RequestSettings.resetHitCounts()
                        profiles = RequestSettings.profiles
                    }
                    Button("恢复默认（清空所有规则）", role: .destructive) {
                        profiles = []
                    }
                }
            }
            .navigationTitle("请求头")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                RequestSettings.flushHitCounts()
                profiles = RequestSettings.profiles
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        RequestSettings.profiles = profiles
                        dismiss()
                    }
                }
            }
            .sheet(item: $editing) { profile in
                HeaderRuleEditor(profile: profile, existing: profiles.filter { $0.id != profile.id }) { updated in
                    if let index = profiles.firstIndex(where: { $0.id == updated.id }) {
                        profiles[index] = updated
                    } else {
                        profiles.append(updated)
                    }
                }
            }
        }
    }
}

/// 单条规则编辑（含 UA 预设）
private struct HeaderRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RequestProfile
    @State private var presetSelection: String = "自定义"
    @State private var duplicatePattern: String?
    let onSave: (RequestProfile) -> Void
    private let existingPatterns: [String]

    init(profile: RequestProfile, existing: [RequestProfile], onSave: @escaping (RequestProfile) -> Void) {
        _draft = State(initialValue: profile)
        self.onSave = onSave
        self.existingPatterns = existing.map {
            $0.hostPattern.lowercased().trimmingCharacters(in: .whitespaces)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") {
                    TextField("如 HHUUS", text: $draft.name)
                }
                Section {
                    TextField("play.abc.com 或 .abc.com", text: $draft.hostPattern)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("域名匹配")
                } footer: {
                    Text("留空 = 对所有网址生效；以 . 开头 = 该域名及所有子域")
                }
                Section("Referer") {
                    TextField("https://example.com/", text: $draft.referer)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    Picker("预设", selection: $presetSelection) {
                        Text("自定义").tag("自定义")
                        ForEach(RequestSettings.userAgentPresets, id: \.title) { preset in
                            Text(preset.title).tag(preset.title)
                        }
                    }
                    .onChange(of: presetSelection) { selection in
                        if let preset = RequestSettings.userAgentPresets.first(where: { $0.title == selection }) {
                            draft.userAgent = preset.value
                        }
                    }
                    TextField("Mozilla/5.0 …", text: $draft.userAgent, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(3...6)
                    if !draft.userAgent.isEmpty {
                        Button("清空（使用系统默认）", role: .destructive) {
                            draft.userAgent = ""
                            presetSelection = "自定义"
                        }
                        .font(.footnote)
                    }
                } header: {
                    Text("User-Agent")
                } footer: {
                    Text("选预设会自动填入，仍可手动修改；留空则使用系统默认 UA。")
                }
                Section {
                    Toggle("启用该规则", isOn: $draft.enabled)
                }
            }
            .alert("域名重复", isPresented: Binding(
                get: { duplicatePattern != nil },
                set: { if !$0 { duplicatePattern = nil } }
            )) {
                Button("知道了", role: .cancel) { duplicatePattern = nil }
            } message: {
                Text("已存在相同域名的规则：\(duplicatePattern ?? "")。同一域名只会命中第一条启用的规则，请改用不同的域名，或先删除旧规则。")
            }
            .navigationTitle("规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { save() }
                }
            }
        }
    }

    private func save() {
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.hostPattern = draft.hostPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.referer = draft.referer.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.userAgent = draft.userAgent.trimmingCharacters(in: .whitespacesAndNewlines)

        let key = draft.hostPattern.lowercased()
        if !key.isEmpty, existingPatterns.contains(key) {
            duplicatePattern = draft.hostPattern
            return
        }
        onSave(draft)
        dismiss()
    }
}

// MARK: - 下载队列概览

struct QueueOverviewSheet: View {
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !downloads.tasks.isEmpty {
                    Section {
                        HStack(spacing: 12) {
                            Button {
                                downloads.startAll()
                            } label: {
                                Label("全部开始", systemImage: "play.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!downloads.hasResumableTasks)

                            Button(role: .destructive) {
                                downloads.stopAll()
                            } label: {
                                Label("全部停止", systemImage: "pause.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!downloads.hasRunningTasks)
                        }
                    }
                }
                if downloads.tasks.isEmpty {
                    Text("当前没有下载任务")
                        .foregroundStyle(.secondary)
                } else {
                    Text("长按任务可置顶 / 上移 / 下移；点「编辑」可拖动排序。顺序只影响排队中的任务。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(downloads.tasks) { task in
                    DownloadRow(task: task)
                        .contextMenu {
                            Button {
                                downloads.moveTaskToTop(task.id)
                            } label: {
                                Label("置顶", systemImage: "arrow.up.to.line")
                            }
                            .disabled(!downloads.canMoveUp(task.id))
                            Button {
                                downloads.moveTaskUp(task.id)
                            } label: {
                                Label("上移", systemImage: "arrow.up")
                            }
                            .disabled(!downloads.canMoveUp(task.id))
                            Button {
                                downloads.moveTaskDown(task.id)
                            } label: {
                                Label("下移", systemImage: "arrow.down")
                            }
                            .disabled(!downloads.canMoveDown(task.id))
                        }
                }
                .onMove { source, destination in
                    downloads.moveTasks(from: source, to: destination)
                }
            }
            .navigationTitle("下载队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                        .disabled(downloads.tasks.count < 2)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 历史记录

struct BrowserHistorySheet: View {
    @ObservedObject var model: BrowserModel
    let onOpen: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showClearConfirm = false

    var body: some View {
        NavigationStack {
            List {
                if model.history.isEmpty {
                    Text("暂无历史记录")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.history) { entry in
                    Button {
                        onOpen(entry.url)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                                .lineLimit(1)
                                .foregroundStyle(.primary)
                            Text(entry.url)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .onDelete { model.removeHistory(at: $0) }
            }
            .navigationTitle("历史记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("清空", role: .destructive) { showClearConfirm = true }
                        .disabled(model.history.isEmpty)
                }
            }
            .confirmationDialog("清空全部历史记录？", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("清空", role: .destructive) { model.clearHistory() }
                Button("取消", role: .cancel) {}
            }
        }
    }
}

// MARK: - 批量标题（三段式模板）

private struct TitleAffixSheet: View {
    @ObservedObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss

    @State private var prefix = ""
    @State private var middle = "{原名}"
    @State private var suffix = ""
    @State private var useReplace = false
    @State private var find = ""
    @State private var replace = ""
    @State private var numberStart = 1
    @State private var onlySelected = true
    @State private var applied = 0
    @State private var showSameNameWarning = false

    private var template: BrowserModel.TitleTemplate {
        BrowserModel.TitleTemplate(prefix: prefix,
                                   middle: middle,
                                   suffix: suffix,
                                   useReplace: useReplace,
                                   find: find,
                                   replace: replace,
                                   numberStart: numberStart)
    }

    private var targets: [Candidate] {
        model.candidates.filter { $0.isSelectable && (!onlySelected || $0.selected) }
    }

    private var preview: [(before: String, after: String)] {
        Array(targets.prefix(3)).enumerated().map { offset, candidate in
            (candidate.title,
             model.titleTemplateResult(for: candidate, number: numberStart + offset, template: template))
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("前缀", text: $prefix)
                    TextField("中间（支持变量）", text: $middle)
                    TextField("后缀", text: $suffix)
                    Stepper("序号起始：\(numberStart)", value: $numberStart, in: 0...999)
                } header: {
                    Text("标题模板")
                } footer: {
                    Text("可用变量：{原名} {集数} {序号} {域名}。中间留空等同于 {原名}（即只加前后缀）。")
                }

                Section {
                    Toggle("启用查找替换", isOn: $useReplace)
                    if useReplace {
                        TextField("查找", text: $find)
                        TextField("替换为", text: $replace)
                    }
                } header: {
                    Text("查找替换（先作用于原标题）")
                }

                Section {
                    Picker("作用范围", selection: $onlySelected) {
                        Text("仅已勾选（\(model.selectedCount) 条）").tag(true)
                        Text("全部未加入（\(model.availableCount) 条）").tag(false)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("范围")
                }

                Section {
                    if preview.isEmpty {
                        Text("没有可应用的候选")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(preview.enumerated()), id: \.offset) { _, pair in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pair.before)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text(pair.after.isEmpty ? "（空）" : pair.after)
                                    .font(.footnote)
                                    .lineLimit(1)
                            }
                        }
                    }
                } header: {
                    Text("预览")
                }

                Section {
                    Button("应用（\(targets.count) 条）") { attemptApply() }
                        .disabled(targets.isEmpty)
                    if model.canUndoTitleAffix {
                        Button("撤销上次批量修改", role: .destructive) {
                            model.undoTitleAffix()
                            applied = 0
                        }
                    }
                } footer: {
                    if applied > 0 {
                        Text("已修改 \(applied) 条标题")
                    }
                }
            }
            .navigationTitle("批量标题")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .confirmationDialog("所有条目将变成同名",
                                isPresented: $showSameNameWarning,
                                titleVisibility: .visible) {
                Button("仍然应用", role: .destructive) {
                    applied = model.applyTitleTemplate(template, onlySelected: onlySelected)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("中间段不含任何变量，\(targets.count) 条标题会完全一样。")
            }
        }
    }

    private func attemptApply() {
        let fixedMiddle = !template.middleHasVariable
            && !middle.trimmingCharacters(in: .whitespaces).isEmpty
        if targets.count > 1, fixedMiddle {
            showSameNameWarning = true
            return
        }
        applied = model.applyTitleTemplate(template, onlySelected: onlySelected)
    }
}
// MARK: - 字幕保存目标选择

private struct SubtitleDownloadSheet: View {
    let candidate: Candidate
    @ObservedObject var library: VideoLibrary
    let onFinish: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var downloading = false
    @State private var errorText: String?
    @State private var search = ""

    private var items: [VideoItem] {
        let all = library.items.filter { library.hasPlaylist($0) }
        let keyword = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(keyword) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        Task { await run(target: nil) }
                    } label: {
                        Label("存到「待用字幕」（稍后再指定视频）", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(downloading)
                } footer: {
                    Text("待用字幕可在播放器的「字幕」菜单里手动载入。")
                }

                Section {
                    ForEach(items) { item in
                        Button {
                            Task { await run(target: item) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                Text(PlaybackStore.timeText(item.duration))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(downloading)
                    }
                } header: {
                    Text("保存到该视频（播放时自动生效）")
                }

                if downloading {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("下载中…")
                        }
                    }
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .searchable(text: $search, prompt: "搜索视频")
            .navigationTitle("保存字幕到")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func run(target: VideoItem?) async {
        downloading = true
        errorText = nil
        do {
            let result = try await SubtitleFetcher.fetch(url: candidate.url)
            let saved = try SubtitleFetcher.save(result,
                                                 to: target,
                                                 libraryNameHint: candidate.subtitleLanguage ?? candidate.title)
            let message = target == nil
                ? "已存到待用字幕：" + saved.lastPathComponent
                : "已保存到《" + (target?.title ?? "") + "》"
            DiagnosticsLog.write("[字幕] " + message + "（合并=" + String(result.isMerged) + "）")
            onFinish(message)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
        downloading = false
    }
}
