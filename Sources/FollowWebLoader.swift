import Foundation
import WebKit

/// 前台兜底：把隐藏 WKWebView 挂在可见窗口上，轮询等待 Cloudflare 挑战通过
@MainActor
final class FollowWebLoader: NSObject {
    static let shared = FollowWebLoader()

    /// 成功后可回写的 Cookie / UA
    private(set) var lastCookies: [String: String] = [:]
    private(set) var lastUserAgent: String?

    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private var webView: WKWebView?
    private var finished = false

    // MARK: - 串行排队

    private func acquire() async {
        if !isBusy {
            isBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            isBusy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    // MARK: - 对外

    func html(from url: URL, userAgent: String?, timeout: TimeInterval = 60) async -> String? {
        await acquire()
        defer { release() }
        return await load(url: url, userAgent: userAgent, timeout: timeout)
    }

    private func load(url: URL, userAgent: String?, timeout: TimeInterval) async -> String? {
        lastCookies = [:]
        lastUserAgent = userAgent

        guard let host = keyHostView() else {
            DiagnosticsLog.write("[追更] 兜底失败：没有可用窗口")
            return nil
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: config)
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.navigationDelegate = self
        if let userAgent, !userAgent.isEmpty {
            view.customUserAgent = userAgent
        }
        host.addSubview(view)
        webView = view
        finished = false

        view.load(URLRequest(url: url, timeoutInterval: timeout))

        let deadline = Date().addingTimeInterval(timeout)
        var lastLog = Date()
        var lastMetrics = "title=-(未完成导航)"
        var lastHTML: String?

        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !finished else { break }
            guard let metrics = await metrics() else { continue }

            lastMetrics = "title=\"" + metrics.title + "\" anchors=" + String(metrics.anchors)
                + " m3u8=" + String(metrics.m3u8) + " bodyLen=" + String(metrics.bodyLen)

            if Date().timeIntervalSince(lastLog) >= 5 {
                lastLog = Date()
                DiagnosticsLog.write("[追更] 兜底进度 " + lastMetrics)
            }

            let isChallenge = metrics.title.contains("请稍候")
                || metrics.title.lowercased().contains("just a moment")
            let ready = metrics.m3u8 > 0
                || (!isChallenge && metrics.anchors > 20 && metrics.bodyLen > 1500)
            guard ready else { continue }

            if let html = await documentHTML(), !html.isEmpty {
                lastHTML = html
                await captureCredentials()
                DiagnosticsLog.write("[追更] 兜底加载成功 " + lastMetrics)
                cleanup()
                return html
            }
        }

        // 超时：不再把挑战页当成功返回
        if let html = lastHTML, !html.isEmpty {
            cleanup()
            return html
        }
        DiagnosticsLog.write("[追更] 兜底失败：挑战未通过（" + String(Int(timeout)) + "s 超时）" + lastMetrics)
        cleanup()
        return nil
    }

    // MARK: - JS

    private struct Metrics {
        var title: String
        var anchors: Int
        var m3u8: Int
        var bodyLen: Int
    }

    private func metrics() async -> Metrics? {
        guard let view = webView else { return nil }
        let script = """
        (function(){
          try {
            var a = document.querySelectorAll('a').length;
            var html = document.documentElement ? document.documentElement.outerHTML : '';
            var m = (html.match(/\\.m3u8/g) || []).length;
            var len = document.body ? (document.body.innerText || '').length : 0;
            return JSON.stringify({t: document.title || '', a: a, m: m, l: len});
          } catch (e) { return ''; }
        })();
        """
        let value: Any? = try? await view.evaluateJavaScript(script)
        guard let text = value as? String,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return Metrics(title: object["t"] as? String ?? "",
                       anchors: object["a"] as? Int ?? 0,
                       m3u8: object["m"] as? Int ?? 0,
                       bodyLen: object["l"] as? Int ?? 0)
    }

    private func documentHTML() async -> String? {
        guard let view = webView else { return nil }
        let script = """
        (function(){
          function grab(doc){ try { return doc.documentElement ? doc.documentElement.outerHTML : ''; } catch(e){ return ''; } }
          var html = grab(document);
          try {
            var frames = document.querySelectorAll('iframe');
            for (var i = 0; i < frames.length; i++) {
              try { var d = frames[i].contentDocument; if (d) html += grab(d); } catch (e) {}
            }
          } catch (e) {}
          return html;
        })();
        """
        let value: Any? = try? await view.evaluateJavaScript(script)
        return value as? String
    }

    /// 成功后导出 Cookie（供后续 URLSession 快检查复用）
    private func captureCredentials() async {
        guard let view = webView else { return }
        let store = view.configuration.websiteDataStore.httpCookieStore
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { list in
                continuation.resume(returning: list)
            }
        }
        guard let host = view.url?.host else { return }
        var jar: [String: String] = [:]
        for cookie in cookies where host.contains(cookie.domain.replacingOccurrences(of: ".", with: "")) {
            jar[cookie.name] = cookie.value
        }
        lastCookies = jar
        lastUserAgent = view.customUserAgent ?? lastUserAgent
    }

    // MARK: - 窗口

    private func keyHostView() -> UIView? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        if let key = windows.first(where: { $0.isKeyWindow }) { return key }
        return windows.first
    }

    private func cleanup() {
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        finished = true
    }
}

extension FollowWebLoader: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {}

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        DiagnosticsLog.write("[追更] 兜底导航失败：" + error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        DiagnosticsLog.write("[追更] 兜底预加载失败：" + error.localizedDescription)
    }
}
