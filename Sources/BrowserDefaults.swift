import Foundation

/// 浏览器相关的本地配置（默认打开网址 / 悬浮窗屏蔽）
enum BrowserDefaults {
    static let urlsKey = "browser.defaultURLs"
    static let enabledKey = "browser.defaultURLsEnabled"
    static let overlayKey = "browser.overlayMode"       // 0 关 / 1 智能 / 2 严格 / 3 自选
    static let overlaySelectorsKey = "browser.overlaySelectors"

    static var urls: [String] {
        UserDefaults.standard.stringArray(forKey: urlsKey) ?? []
    }

    static func setURLs(_ list: [String]) {
        let cleaned = list
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        UserDefaults.standard.set(Array(cleaned.prefix(3)), forKey: urlsKey)
    }

    static var enabled: Bool {
        (UserDefaults.standard.object(forKey: enabledKey) as? Bool) ?? false
    }

    static var overlayMode: Int {
        min(3, max(0, (UserDefaults.standard.object(forKey: overlayKey) as? Int) ?? 0))
    }

    static var overlaySelectors: [String] {
        UserDefaults.standard.stringArray(forKey: overlaySelectorsKey) ?? []
    }

    static func addOverlaySelector(_ signature: String) {
        var list = overlaySelectors
        guard !signature.isEmpty, !list.contains(signature) else { return }
        list.append(signature)
        if list.count > 60 { list.removeFirst(list.count - 60) }
        UserDefaults.standard.set(list, forKey: overlaySelectorsKey)
    }

    static func clearOverlaySelectors() {
        UserDefaults.standard.removeObject(forKey: overlaySelectorsKey)
    }
}
