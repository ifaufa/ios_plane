import Foundation

/// 可持久化的 Cookie 快照（来自 WKWebView，用于检测与下载请求）
struct CookieRecord: Codable, Equatable {
    var name: String
    var value: String
    var domain: String
    var path: String
    var expiresAt: Double?
    var secure: Bool

    init(name: String, value: String, domain: String, path: String, expiresAt: Double?, secure: Bool) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path.isEmpty ? "/" : path
        self.expiresAt = expiresAt
        self.secure = secure
    }

    init(cookie: HTTPCookie) {
        self.init(name: cookie.name,
                  value: cookie.value,
                  domain: cookie.domain,
                  path: cookie.path,
                  expiresAt: cookie.expiresDate?.timeIntervalSince1970,
                  secure: cookie.isSecure)
    }

    /// 目标 URL 是否允许携带该 Cookie
    func matches(_ url: URL) -> Bool {
        guard let rawHost = url.host, !rawHost.isEmpty else { return false }
        if let expiresAt, expiresAt > 0, expiresAt < Date().timeIntervalSince1970 { return false }
        if secure, url.scheme?.lowercased() != "https" { return false }
        var cookieDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cookieDomain.hasPrefix(".") { cookieDomain.removeFirst() }
        let host = rawHost.lowercased()
        guard !cookieDomain.isEmpty else { return false }
        let domainMatches = host == cookieDomain || host.hasSuffix("." + cookieDomain)
        guard domainMatches else { return false }
        let cookiePath = path.isEmpty ? "/" : path
        let urlPath = url.path.isEmpty ? "/" : url.path
        if cookiePath == "/" { return true }
        if urlPath == cookiePath { return true }
        let prefix = cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/"
        return urlPath.hasPrefix(prefix)
    }
}

/// 浏览器检测/下载共用的请求上下文（来源页、UA、按域名过滤的 Cookie）
struct BrowserHTTPContext: Codable, Equatable {
    var sourcePageURL: String?
    var userAgent: String?
    var cookies: [CookieRecord] = []
    var capturedAt: Double?
    /// 顶层页面地址（iframe 场景下用于刷新源时重新加载宿主页）
    var topPageURL: String?

    init(sourcePageURL: String? = nil,
         userAgent: String? = nil,
         cookies: [CookieRecord] = [],
         capturedAt: Double? = nil,
         topPageURL: String? = nil) {
        self.sourcePageURL = sourcePageURL
        self.userAgent = userAgent
        self.cookies = cookies
        self.capturedAt = capturedAt
        self.topPageURL = topPageURL
    }

    /// 合并 RequestSettings 与浏览器上下文；RequestSettings 中已显式配置的 Referer/UA 优先
    func headers(for url: URL, requestSettings: [String: String]? = nil) -> [String: String] {
        var result = requestSettings ?? RequestSettings.headers(for: url)
        if result["Referer"] == nil,
           let ref = Self.sanitized(sourcePageURL), !ref.isEmpty {
            result["Referer"] = ref
        }
        if result["User-Agent"] == nil,
           let ua = Self.sanitized(userAgent), !ua.isEmpty {
            result["User-Agent"] = ua
        }
        if result["Cookie"] == nil {
            let matching = cookies.filter { $0.matches(url) }
            if !matching.isEmpty {
                let parts = matching.map { record -> String in
                    let name = Self.sanitized(record.name) ?? record.name
                    let value = Self.sanitized(record.value) ?? record.value
                    return name + "=" + value
                }
                let header = parts.joined(separator: "; ")
                if !header.isEmpty { result["Cookie"] = header }
            }
        }
        return result
    }

    private static func sanitized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        return cleaned
    }
}

/// 统一构造请求头：RequestSettings（用户规则）+ 浏览器上下文
enum HTTPRequestHeaderBuilder {
    static func headers(for url: URL, context: BrowserHTTPContext?) -> [String: String] {
        let base = RequestSettings.headers(for: url)
        guard let context else { return base }
        return context.headers(for: url, requestSettings: base)
    }
}

/// 下载任务的可持久化来源描述（用于同视频新签名链接匹配、过期后刷新源）
struct DownloadSourceInfo: Codable, Equatable {
    var pageKey: String?
    var pageURL: String?
    var topPageURL: String?
    var mediaKey: String?
    /// 历史上出现过的其他页面别名（跨 embed/video/重定向保持匹配）
    var extraPageAliases: [String]? = nil

    /// 页面身份别名集合（顶层页/iframe 页/主 pageKey），用于新旧链接跨 embed/video 路径匹配
    var pageAliases: Set<String> {
        var result = Set<String>()
        if let pageKey = Self.normalizedKey(pageKey) { result.insert(pageKey) }
        if let url = Self.normalizedKey(pageURL) { result.insert(url) }
        if let top = Self.normalizedKey(topPageURL) { result.insert(top) }
        if let extras = extraPageAliases {
            for item in extras {
                if let key = Self.normalizedKey(item) { result.insert(key) }
            }
        }
        return result
    }

    static func normalizedKey(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        var result = scheme + "://" + host
        if let port = components.port { result += ":" + String(port) }
        var path = components.path
        if path.isEmpty { path = "/" }
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        result += path
        return result
    }

    static func mediaKey(for url: URL) -> String? {
        normalizedKey(url.absoluteString)
    }

    static func make(url: URL, context: BrowserHTTPContext?) -> DownloadSourceInfo {
        let pageURL = context?.sourcePageURL
        let top = context?.topPageURL
        let pageKey = normalizedKey(top) ?? normalizedKey(pageURL)
        return DownloadSourceInfo(pageKey: pageKey,
                                  pageURL: pageURL,
                                  topPageURL: top,
                                  mediaKey: mediaKey(for: url))
    }
}
