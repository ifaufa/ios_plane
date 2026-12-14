import Foundation
import SwiftUI
import WebKit

extension Notification.Name {
    static let browserSampleNow = Notification.Name("browser.sampleNow")
}

/// 单个页签
final class BrowserTab: ObservableObject, Identifiable {
    let id = UUID()
    @Published var webView: WKWebView?
    @Published var url: URL?
    @Published var title: String = "新页签"
    @Published var isLoading = false

    var scrollY: Double = 0
    var lastUsedAt = Date()
    /// 隐私页签（默认打开网址）：地址栏/标题不显示真实地址，且不写入历史
    var isPrivate = false
    /// 自建导航栈（休眠后仍可后退/前进）
    var stack: [URL] = []
    var stackIndex: Int = -1

    var isSleeping: Bool { webView == nil }

    func push(_ url: URL) {
        if stackIndex >= 0, stackIndex < stack.count, stack[stackIndex] == url { return }
        stack = Array(stack.prefix(stackIndex + 1))
        stack.append(url)
        stackIndex = stack.count - 1
    }
}

/// 页签管理：上限 1–6、内存感知休眠、会话持久化、诊断日志
final class BrowserTabsEngine: ObservableObject {
    static let maxTabsKey = "browser.maxTabs"
    static let tabsKey = "browser.tabs.v1"
    static let memoryGuardKey = "browser.memoryGuard"

    @Published private(set) var tabs: [BrowserTab] = []
    @Published private(set) var activeID: UUID?

    /// 由 BrowserModel 提供 WebView 工厂
    var makeWebView: ((UUID) -> WKWebView)?
    /// 活跃页签的 WebView 变化（BrowserModel 用它同步导航目标与状态）
    var onActiveWebViewChanged: ((WKWebView) -> Void)?

    func notifyActive() {
        guard let view = activeWebView else { return }
        onActiveWebViewChanged?(view)
    }

    var maxTabs: Int {
        let raw = UserDefaults.standard.object(forKey: Self.maxTabsKey) as? Int ?? 3
        return min(10, max(1, raw))
    }

    var memoryGuardEnabled: Bool {
        (UserDefaults.standard.object(forKey: Self.memoryGuardKey) as? Bool) ?? true
    }

    var activeTab: BrowserTab? {
        guard let activeID else { return nil }
        return tabs.first { $0.id == activeID }
    }

    var activeWebView: WKWebView? { activeTab?.webView }

    // MARK: - 生命周期

    /// 恢复上次会话（只加载活跃页签，其余休眠），否则新建一个
    func bootstrap() -> WKWebView? {
        let saved = Self.loadSavedURLs()
        if saved.isEmpty {
            _ = newTab(url: nil)
        } else {
            for (index, text) in saved.prefix(10).enumerated() {
                guard let url = URL(string: text) else { continue }
                let tab = BrowserTab()
                tab.url = url
                tab.title = url.host ?? "页签"
                tabs.append(tab)
                if index == 0 {
                    activeID = tab.id
                    wake(tab)
                }
            }
            if activeID == nil, let first = tabs.first {
                activeID = first.id
                wake(first)
            }
        }
        NotificationCenter.default.addObserver(forName: .browserSampleNow, object: nil, queue: .main) { [weak self] _ in
            self?.evaluateMemory()
            self?.logState()
        }
        evaluateMemory()
        logState()
        notifyActive()
        return activeWebView
    }

    /// 全新会话：清空现有页签，按给定地址逐个新建页签（隐私页签）
    @discardableResult
    func openFresh(urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        for tab in tabs {
            if let view = tab.webView {
                view.stopLoading()
                view.navigationDelegate = nil
                view.uiDelegate = nil
                view.loadHTMLString("<html><body></body></html>", baseURL: nil)
            }
        }
        tabs.removeAll()
        activeID = nil
        var opened = false
        for url in urls.prefix(maxTabs) {
            let tab = BrowserTab()
            tab.url = url
            tab.title = "默认页"
            tab.isPrivate = true
            tabs.append(tab)
            if !opened {
                activeID = tab.id
                opened = true
            }
        }
        if let active = activeTab { wake(active) }
        if let url = urls.first { activeWebView?.load(URLRequest(url: url)) }
        notifyActive()
        persist()
        logState()
        // 其余页签的首次加载在切换到它们时由 wake/load 触发
        return opened
    }

    /// 全新会话：清空现有页签，只新建一个并加载指定地址
    @discardableResult
    func openSingle(url: URL) -> Bool {
        for tab in tabs {
            if let view = tab.webView {
                view.stopLoading()
                view.navigationDelegate = nil
                view.uiDelegate = nil
                view.loadHTMLString("<html><body></body></html>", baseURL: nil)
            }
        }
        tabs.removeAll()
        activeID = nil
        return newTab(url: url)
    }

    @discardableResult
    func newTab(url: URL?) -> Bool {
        guard tabs.count < maxTabs else {
            DiagnosticsLog.write("[页签] 已达上限 " + String(maxTabs) + " 个，无法新建")
            return false
        }
        let tab = BrowserTab()
        tab.url = url
        tab.title = url?.host ?? "新页签"
        tabs.append(tab)
        activeID = tab.id
        wake(tab)
        if let url { tab.webView?.load(URLRequest(url: url)) }
        notifyActive()
        persist()
        logState()
        return true
    }

    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[index]
        // 最少保留 1 个页签：最后一个不关，重置为空白页
        if tabs.count <= 1 {
            tab.webView?.loadHTMLString("<html><body></body></html>", baseURL: nil)
            tab.url = nil
            tab.title = "新页签"
            tab.scrollY = 0
            tab.stack = []
            tab.stackIndex = -1
            activeID = tab.id
            persist()
            logState()
            DiagnosticsLog.write("[页签] 已是最后一个，重置为空白页")
            return
        }
        teardown(tab)
        tabs.remove(at: index)
        if activeID == id {
            let next = tabs.indices.contains(index) ? tabs[index] : tabs.last
            if let next {
                activeID = next.id
                wake(next)
                notifyActive()
            } else {
                activeID = nil
            }
        }
        persist()
        logState()
        DiagnosticsLog.write("[页签] 关闭 " + tab.title)
    }

    func activate(_ id: UUID) {
        guard id != activeID, let tab = tabs.first(where: { $0.id == id }) else { return }
        activeTab?.lastUsedAt = Date()
        activeID = id
        wake(tab)
        tab.lastUsedAt = Date()
        notifyActive()
        evaluateMemory()
        logState()
    }

    // MARK: - 休眠 / 唤醒

    func wake(_ tab: BrowserTab) {
        guard tab.webView == nil else { return }
        guard let make = makeWebView else { return }
        let before = Self.availableMemoryMB()
        let view = make(tab.id)
        tab.webView = view
        if before > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let after = Self.availableMemoryMB()
                guard after > 0, after < before else { return }
                let cost = before - after
                guard cost > 5 else { return }
                let old = Self.perTabCostMB
                let blended = Int(Double(old) * 0.7 + Double(min(200, max(40, cost))) * 0.3)
                guard blended != old else { return }
                Self.perTabCostMB = blended
                DiagnosticsLog.write("[页签] 校准单页签开销 " + String(old) + " → "
                                     + String(blended) + "MB（本次实测 " + String(cost) + "MB）")
            }
        }
        if let url = tab.url {
            var request = URLRequest(url: url)
            for (key, value) in RequestSettings.headers(for: url) {
                request.setValue(value, forHTTPHeaderField: key)
            }
            view.load(request)
        }
        DiagnosticsLog.write("[页签] 唤醒 " + (tab.url?.host ?? "-"))
    }

    func sleep(_ tab: BrowserTab) {
        guard tab.id != activeID, let view = tab.webView else { return }
        view.evaluateJavaScript("window.scrollY") { value, _ in
            if let number = value as? NSNumber { tab.scrollY = number.doubleValue }
        }
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.loadHTMLString("<html><body></body></html>", baseURL: nil)
        tab.url = tab.url
        tab.webView = nil
        DiagnosticsLog.write("[页签] 休眠 " + (tab.url?.host ?? "-") + "（释放 WebView）")
    }

    /// 按可用内存决定"活页签"上限，超出则按最久未用休眠
    func evaluateMemory() {
        recordStats()
        guard memoryGuardEnabled else { return }
        let available = Self.availableMemoryMB()
        let perTab = Self.perTabCostMB
        let reserve = Self.reserveMB
        let usable = max(0, available - reserve)
        let computed = usable / max(1, perTab)
        let liveCap = min(maxTabs, max(1, computed))

        let live = tabs.filter { $0.webView != nil }
        guard live.count > liveCap else { return }
        let casualties = live
            .filter { $0.id != activeID }
            .sorted { $0.lastUsedAt < $1.lastUsedAt }
        for tab in casualties.prefix(live.count - liveCap) {
            sleep(tab)
        }
        DiagnosticsLog.write("[页签] 内存调度 可用=" + String(available) + "MB"
                             + " 单页签=" + String(perTab) + "MB"
                             + " 预留=" + String(reserve) + "MB"
                             + " → 活跃上限=" + String(liveCap)
                             + " 当前活跃=" + String(live.count))
    }

    /// 单页签开销（MB），随实测自适应校准
    static var perTabCostMB: Int {
        get {
            let raw = UserDefaults.standard.object(forKey: "browser.mem.perTab") as? Int ?? 96
            return min(200, max(40, raw))
        }
        set {
            UserDefaults.standard.set(min(200, max(40, newValue)), forKey: "browser.mem.perTab")
        }
    }

    /// 系统与其它模块预留（MB）
    static var reserveMB: Int {
        let raw = UserDefaults.standard.object(forKey: "browser.mem.reserve") as? Int ?? 120
        return max(0, raw)
    }


    static func availableMemoryMB() -> Int {
        let bytes = os_proc_available_memory()
        return bytes > 0 ? Int(bytes / 1_048_576) : 0
    }

    // MARK: - 诊断与持久化

    func logState() {
        let live = tabs.filter { !$0.isSleeping }.count
        DiagnosticsLog.write("[页签] 总数=" + String(tabs.count)
                             + " 活跃=" + String(live)
                             + " 休眠=" + String(tabs.count - live)
                             + " 可用内存=" + String(Self.availableMemoryMB()) + "MB"
                             + " 上限=" + String(maxTabs))
    }

    func persist() {
        let urls = tabs.compactMap { $0.url?.absoluteString }
        UserDefaults.standard.set(urls, forKey: Self.tabsKey)
    }

    static func loadSavedURLs() -> [String] {
        (UserDefaults.standard.array(forKey: tabsKey) as? [String]) ?? []
    }

    func teardownAll() {
        for tab in tabs { teardown(tab) }
    }

    private func teardown(_ tab: BrowserTab) {
        guard let view = tab.webView else { return }
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.loadHTMLString("<html><body></body></html>", baseURL: nil)
        tab.webView = nil
    }
}

// MARK: - 页签条

struct BrowserTabBar: View {
    @ObservedObject var engine: BrowserTabsEngine
    let onNew: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(engine.tabs.enumerated()), id: \.element.id) { index, tab in
                            chip(tab, index: index)
                                .id(tab.id)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .onChange(of: engine.activeID) { id in
                    guard let id else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
                .onChange(of: engine.tabs.count) { _ in
                    guard let id = engine.activeID else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
            Button {
                onNew()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 30, height: 30)
            }
            .disabled(engine.tabs.count >= engine.maxTabs)
            .padding(.trailing, 6)
        }
        .frame(height: 36)
        .background(.bar)
    }

    @ViewBuilder
    private func chip(_ tab: BrowserTab, index: Int) -> some View {
        let isActive = tab.id == engine.activeID
        HStack(spacing: 6) {
            if tab.isSleeping {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Text((engine.tabs.count > 6 ? String(index + 1) + "·" : "")
                 + (tab.isPrivate ? "默认页" : (tab.title.isEmpty ? "新页签" : tab.title)))
                .font(.caption)
                .lineLimit(1)
                .frame(minWidth: 56, maxWidth: engine.tabs.count > 6 ? 88 : 130, alignment: .leading)
            if isActive, engine.tabs.count > 1 {
                Button {
                    engine.close(tab.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 24, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(minHeight: 32)
        .background(isActive ? Color.accentColor.opacity(0.20) : Color.secondary.opacity(0.12),
                    in: Capsule())
        .overlay(Capsule().stroke(isActive ? Color.accentColor.opacity(0.55) : .clear, lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture { engine.activate(tab.id) }
        .contextMenu {
            Button {
                engine.activate(tab.id)
                engine.activeWebView?.reload()
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            Button {
                UIPasteboard.general.string = tab.url?.absoluteString
            } label: {
                Label("复制链接", systemImage: "doc.on.doc")
            }
            .disabled(tab.url == nil)
            Divider()
            Button(role: .destructive) {
                engine.close(tab.id)
            } label: {
                Label("关闭此页签", systemImage: "xmark")
            }
            Button(role: .destructive) {
                let others = engine.tabs.filter { $0.id != tab.id }
                for other in others { engine.close(other.id) }
            } label: {
                Label("关闭其他页签", systemImage: "xmark.circle")
            }
            .disabled(engine.tabs.count < 2)
            Button(role: .destructive) {
                for item in engine.tabs { engine.close(item.id) }
            } label: {
                Label("关闭全部页签", systemImage: "xmark.rectangle")
            }
        }
    }
}
extension BrowserTabsEngine {
    /// 暂停某页签内的媒体（切走/休眠前调用，避免多个页签同时出声）
    func pauseMedia(_ tab: BrowserTab?) {
        guard let view = tab?.webView else { return }
        view.evaluateJavaScript("(function(){try{var m=document.querySelectorAll('video,audio');for(var i=0;i<m.length;i++){try{m[i].pause();}catch(e){}}}catch(e){}})();",
                                completionHandler: nil)
    }

    /// 自建导航栈：后退
    func goBack() {
        guard let tab = activeTab, let view = tab.webView else { return }
        if view.canGoBack {
            view.goBack()
            return
        }
        guard tab.stackIndex > 0, tab.stack.indices.contains(tab.stackIndex - 1) else { return }
        tab.stackIndex -= 1
        let url = tab.stack[tab.stackIndex]
        view.load(URLRequest(url: url))
        DiagnosticsLog.write("[页签] 后退（自建栈） " + (url.host ?? "-"))
    }

    /// 自建导航栈：前进
    func goForward() {
        guard let tab = activeTab, let view = tab.webView else { return }
        if view.canGoForward {
            view.goForward()
            return
        }
        guard tab.stackIndex >= 0, tab.stack.indices.contains(tab.stackIndex + 1) else { return }
        tab.stackIndex += 1
        let url = tab.stack[tab.stackIndex]
        view.load(URLRequest(url: url))
        DiagnosticsLog.write("[页签] 前进（自建栈） " + (url.host ?? "-"))
    }

    /// 记录当前页 URL 到自建栈（由 BrowserModel 的 KVO 调用）
    func noteURL(_ url: URL?, tabID: UUID) {
        guard let url, let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.push(url)
        persist()
    }

    /// 内存诊断统计
    /// 只保留"最极端（最低可用）"这一项，不保存波动的当前值
    func recordStats() {
        let available = Self.availableMemoryMB()
        guard available > 0 else { return }
        let d = UserDefaults.standard
        let stored = d.object(forKey: "browser.mem.min") as? Int ?? 0
        if stored <= 0 || available < stored {
            d.set(available, forKey: "browser.mem.min")
            DiagnosticsLog.write("[页签] 采样 新的最低可用=" + String(available) + "MB")
        }
        d.set(Date().timeIntervalSince1970, forKey: "browser.mem.sampledAt")
    }

    func bumpDowngradeCount() {
        let d = UserDefaults.standard
        let count = d.integer(forKey: "browser.mem.downgrades") + 1
        d.set(count, forKey: "browser.mem.downgrades")
    }
}