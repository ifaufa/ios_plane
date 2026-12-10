import Foundation
import WebKit

/// 前台兜底：用隐藏 WKWebView 加载页面并取 HTML（可通过 Cloudflare 挑战）
@MainActor
final class FollowWebLoader: NSObject {
    static let shared = FollowWebLoader()

    private var webView: WKWebView?
    private var hostWindow: UIWindow?
    private var continuation: CheckedContinuation<String?, Never>?
    private var finished = false

    /// 串行执行，避免多条同时开 WebView
    private var busy = false

    func html(from url: URL, timeout: TimeInterval = 12) async -> String? {
        if busy { return nil }
        busy = true
        defer {
            busy = false
            cleanup()
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.finished = false
            startLoad(url: url, timeout: timeout)
        }
    }

    private func startLoad(url: URL, timeout: TimeInterval) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        view.navigationDelegate = self
        view.isHidden = true
        webView = view

        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            let window = UIWindow(windowScene: scene)
            window.frame = view.frame
            window.windowLevel = .normal - 1
            window.isHidden = false
            window.addSubview(view)
            hostWindow = window
        }

        view.load(URLRequest(url: url, timeoutInterval: timeout))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self.finish(nil)
        }
    }

    private func finish(_ html: String?) {
        guard !finished else { return }
        finished = true
        continuation?.resume(returning: html)
        continuation = nil
    }

    private func cleanup() {
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        hostWindow?.isHidden = true
        hostWindow = nil
    }
}

extension FollowWebLoader: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // 给挑战脚本一点时间
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            webView.evaluateJavaScript("document.documentElement.outerHTML") { value, _ in
                Task { @MainActor in
                    let html = value as? String
                    if let html, html.count > 2000 {
                        self.finish(html)
                    } else {
                        self.finish(html)
                    }
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(nil)
    }
}
