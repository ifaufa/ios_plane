import Foundation
import WebKit

/// 隐藏 WebView 重新打开原始页面，复用浏览器媒体提取脚本获取新的 HLS 地址
@MainActor
final class MediaSourceRefresher: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private let pageURL: URL
    private let context: BrowserHTTPContext?
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<(URL, BrowserHTTPContext)?, Never>?
    private var finished = false
    private var probing: Set<String> = []
    private var timeoutTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?

    static func refresh(pageURL: URL, context: BrowserHTTPContext?) async -> (URL, BrowserHTTPContext)? {
        let session = MediaSourceRefresher(pageURL: pageURL, context: context)
        return await session.run()
    }

    private init(pageURL: URL, context: BrowserHTTPContext?) {
        self.pageURL = pageURL
        self.context = context
        super.init()
    }

    private func run() async -> (URL, BrowserHTTPContext)? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                self?.finish(nil)
            }
            Task { @MainActor in
                await self.start()
            }
        }
    }

    private func start() async {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = .all
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: BrowserModel.hookScript,
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
        controller.add(self, name: "media")
        config.userContentController = controller

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 220), configuration: config)
        if let ua = context?.userAgent, !ua.isEmpty {
            view.customUserAgent = ua
        }
        view.navigationDelegate = self
        self.webView = view
        await restoreCookies(to: view)
        guard !finished else { return }
        var request = URLRequest(url: pageURL)
        request.timeoutInterval = 20
        for (key, value) in RequestSettings.headers(for: pageURL) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        view.load(request)
    }

    private func restoreCookies(to view: WKWebView) async {
        guard let records = context?.cookies, !records.isEmpty else { return }
        let store = view.configuration.websiteDataStore.httpCookieStore
        for record in records {
            var properties: [HTTPCookiePropertyKey: Any] = [
                .domain: record.domain,
                .path: record.path.isEmpty ? "/" : record.path,
                .name: record.name,
                .value: record.value
            ]
            if let expiresAt = record.expiresAt {
                properties[.expires] = Date(timeIntervalSince1970: expiresAt)
            }
            if record.secure { properties[.secure] = "TRUE" }
            guard let cookie = HTTPCookie(properties: properties) else { continue }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                store.setCookie(cookie) { cont.resume(returning: ()) }
            }
            if finished { return }
        }
    }

    nonisolated func userContentController(_ userContentController: WKUserContentController,
                                           didReceive message: WKScriptMessage) {
        guard message.name == "media", let body = message.body as? [String: Any] else { return }
        let type = (body["type"] as? String) ?? ""
        let frameFromBody = body["frame"] as? String
        let frameURL = message.frameInfo.request.url?.absoluteString ?? frameFromBody
        guard type == "url", let raw = body["url"] as? String else { return }
        Task { @MainActor in
            guard let url = URL(string: raw),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
            self.handleCandidate(url, frameURL: frameURL)
        }
    }

    private func handleCandidate(_ url: URL, frameURL: String?) {
        guard !finished else { return }
        let key = url.absoluteString
        guard probing.insert(key).inserted else { return }
        Task { @MainActor in
            let freshContext = await self.captureContext(frameURL: frameURL)
            let result = await M3U8Inspector.inspect(url, context: freshContext)
            self.probing.remove(key)
            if case .available = result {
                self.finish((url, freshContext))
            }
        }
    }

    private func captureContext(frameURL: String?) async -> BrowserHTTPContext {
        var ctx = BrowserHTTPContext(sourcePageURL: frameURL ?? pageURL.absoluteString,
                                     userAgent: context?.userAgent,
                                     cookies: [],
                                     capturedAt: Date().timeIntervalSince1970,
                                     topPageURL: pageURL.absoluteString)
        guard let view = webView else { return ctx }
        let records: [CookieRecord] = await withCheckedContinuation { continuation in
            view.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies.map { CookieRecord(cookie: $0) })
            }
        }
        ctx.cookies = records
        if ctx.userAgent == nil || ctx.userAgent?.isEmpty == true {
            if let ua = view.customUserAgent, !ua.isEmpty { ctx.userAgent = ua }
        }
        return ctx
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, !self.finished else { return }
                self.webView?.evaluateJavaScript("window.__planeScanMedia && window.__planeScanMedia();", completionHandler: nil)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func finish(_ result: (URL, BrowserHTTPContext)?) {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        pollTask?.cancel()
        pollTask = nil
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "media")
        webView?.navigationDelegate = nil
        webView = nil
        let cont = continuation
        continuation = nil
        cont?.resume(returning: result)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.startPolling()
            self.webView?.evaluateJavaScript("window.__planeScanMedia && window.__planeScanMedia();", completionHandler: nil)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }
}
