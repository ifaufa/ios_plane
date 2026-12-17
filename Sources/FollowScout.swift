import Foundation
import UIKit

/// 页面抓取与集号/地址识别
enum FollowScout {
    struct Scout {
        var seriesTitle: String
        var latestEpisode: Int
        var latestURL: String?
        var pageURL: URL
        var episodeMap: [Int: String] = [:]
        var cookies: [String: String]?
        var userAgent: String?
        var posterURL: String?
        /// 集号 → 剧集页面地址（JSON-LD / data-ep-id 得来）
        var episodePages: [Int: String] = [:]
        /// 完结识别结果（标题/描述/含剧名邻近区；保守策略）
        var completion: CompletionInfo? = nil
    }

    /// 完结识别结果（标题/描述/含剧名邻近区；保守策略）
    struct CompletionInfo {
        var completed: Bool
        var totalEpisodes: Int?
        var badge: String?
        var source: String
        static let none = CompletionInfo(completed: false, totalEpisodes: nil, badge: nil, source: "")
    }

    enum Failure: String {
        case challenged = "Cloudflare 验证"
        case rejected = "站点拒绝（403/401）"
        case network = "网络异常"
        case parseEmpty = "页面解析为空"
    }

    struct Check {
        var latest: Int
        var url: String?
        var ok: Bool
        var episodeMap: [Int: String] = [:]
        var failure: Failure?
        /// 兜底成功后拿到的 Cookie/UA（用于回写订阅）
        var cookies: [String: String] = [:]
        var userAgent: String?
        /// 集号 → 剧集页面地址（无直链时可打开浏览器）
        var episodePages: [Int: String] = [:]
        /// 完结识别结果（可选）
        var completion: CompletionInfo? = nil
    }

    /// 第三方解析/跳转域名（不是真实媒体地址）
    private static let blockedHosts = [
        "hhjiexi", "hhzyjiexi", "jiexi", "parse", "jx.", "player.jx"
    ]

    // MARK: - 抓取

    struct FetchOutcome {
        var html: String?
        var challenged = false
        var rejected = false
    }

    static func fetch(_ url: URL,
                      cookies: [String: String]? = nil,
                      userAgent: String? = nil) async -> FetchOutcome {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in RequestSettings.headers(for: url) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let userAgent, !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let cookies, !cookies.isEmpty {
            let header = cookies.map { $0.key + "=" + $0.value }.joined(separator: "; ")
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
        request.setValue("text/html,application/json;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            let mitigated = (http?.value(forHTTPHeaderField: "Cf-Mitigated") ?? "").lowercased()
            if mitigated == "challenge" {
                return FetchOutcome(html: nil, challenged: true, rejected: false)
            }
            if let code = http?.statusCode, code == 401 || code == 403 {
                return FetchOutcome(html: nil, challenged: false, rejected: true)
            }
            if let text = decode(data) {
                if looksLikeJSCookieValidator(text) {
                    DiagnosticsLog.write("[追更] 返回 JS 校验页（需 Cookie/脚本），改走兜底")
                    return FetchOutcome(html: nil, challenged: true, rejected: false)
                }
                return FetchOutcome(html: text, challenged: false, rejected: false)
            }
            return FetchOutcome(html: nil, challenged: false, rejected: false)
        } catch {
            DiagnosticsLog.write("[追更] 抓取失败：" + error.localizedDescription)
            return FetchOutcome(html: nil, challenged: false, rejected: false)
        }
    }

    static func fetchHTML(_ url: URL) async -> String? {
        await fetch(url).html
    }

    private static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        let gbk = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data: data, encoding: String.Encoding(rawValue: gbk))
    }

    // MARK: - 识别

    static func scout(pageURL: URL, html: String?) async -> Scout? {
        var source = html
        if source == nil { source = await fetchHTML(pageURL) }
        guard let text = source, !text.isEmpty else { return nil }

        let structured = structuredData(in: text)
        let rawTitle = structured?.name ?? pageTitle(from: text) ?? pageURL.host ?? "未命名剧集"
        let series = normalizeSeries(rawTitle)
        let map = episodeLinks(in: text, base: pageURL)
        let pages = episodePageLinks(in: text, base: pageURL)

        let latest: Int
        if let declared = structured?.episodes, declared > 0 {
            latest = declared
        } else if let maxKey = map.keys.max() {
            latest = maxKey
        } else if let maxPage = pages.keys.max() {
            latest = maxPage
        } else if let fallback = episodeNumbers(in: text).max() {
            latest = fallback
        } else {
            return nil
        }

        let url = map[latest] ?? firstM3U8(in: text, base: pageURL)
        let cover = structured?.image ?? posterURL(in: text, base: pageURL)
        let completion = detectCompletion(html: text, rawTitle: rawTitle, seriesTitle: series,
                                          latest: latest, structuredEpisodes: structured?.episodes)

        DiagnosticsLog.write("[追更] 识别《" + series + "》最新第 " + String(latest) + " 集"
                             + " 直链=" + String(map.count)
                             + " 集页面=" + String(pages.count)
                             + (structured?.episodes != nil ? " JSONLD集数=" + String(structured!.episodes!) : "")
                             + (completion.completed ? " 完结=" + (completion.badge ?? "已完结") : "")
                             + (url == nil ? "（未找到直链）" : ""))
        return Scout(seriesTitle: series,
                     latestEpisode: latest,
                     latestURL: url,
                     pageURL: pageURL,
                     episodeMap: map,
                     posterURL: cover,
                     episodePages: pages,
                     completion: completion.completed ? completion : nil)
    }

    static func check(_ item: FollowItem,
                      allowFallback: Bool = true,
                      timeout: TimeInterval = 60) async -> Check {
        guard let url = URL(string: item.pageURL) else {
            return Check(latest: item.latestEpisode, url: nil, ok: false, failure: .network)
        }

        // 1) 快速通道：URLSession + 缓存 Cookie/UA
        let quick = await fetch(url, cookies: item.cookies, userAgent: item.userAgent)
        var text = quick.html
        var failure: Failure? = nil
        if let html = text, looksLikeChallenge(html) {
            // 200 也可能是 Cloudflare 中间页：当作"被挑战"处理，走兜底
            DiagnosticsLog.write("[追更] URLSession 返回疑似挑战页，改走浏览器内加载")
            text = nil
            failure = .challenged
        }
        if text == nil {
            failure = quick.challenged ? .challenged : (quick.rejected ? .rejected : (failure ?? .network))
        }

        // 2) 兜底：前台用隐藏 WKWebView 加载（可通过 Cloudflare 挑战）
        var fallbackCookies: [String: String] = [:]
        var fallbackUA: String?
        if text == nil, allowFallback {
            let active = await MainActor.run { UIApplication.shared.applicationState == .active }
            if active {
                if let html = await FollowWebLoader.shared.html(from: url,
                                                               userAgent: item.userAgent,
                                                               timeout: timeout),
                   !html.isEmpty {
                    text = html
                    failure = nil
                    let captured = await MainActor.run {
                        (cookies: FollowWebLoader.shared.lastCookies,
                         ua: FollowWebLoader.shared.lastUserAgent)
                    }
                    fallbackCookies = captured.cookies
                    fallbackUA = captured.ua
                    DiagnosticsLog.write("[追更] 已改用浏览器内加载成功，凭证回写 "
                                         + String(fallbackCookies.count) + " 个 Cookie")
                } else {
                    failure = .challenged
                }
            }
        }

        guard let html = text else {
            return Check(latest: item.latestEpisode, url: nil, ok: false,
                         failure: failure ?? .network,
                         cookies: fallbackCookies, userAgent: fallbackUA)
        }

        let map = episodeLinks(in: html, base: url)
        let pages = episodePageLinks(in: html, base: url)
        let structured = structuredData(in: html)

        var numbers = map.keys.map { $0 } + pages.keys.map { $0 }
        if map.isEmpty && pages.isEmpty { numbers += episodeNumbers(in: html) }
        if let declared = structured?.episodes, declared > 0 { numbers.append(declared) }
        guard let latest = numbers.max() else {
            return Check(latest: item.latestEpisode, url: nil, ok: false, failure: .parseEmpty)
        }
        let episodeURL = map[latest] ?? firstM3U8(in: html, base: url) ?? item.mediaURL(latest)
        let effectiveLatest = max(latest, item.latestEpisode)
        let rawTitle = structured?.name ?? pageTitle(from: html) ?? item.seriesTitle
        let completion = detectCompletion(html: html, rawTitle: rawTitle, seriesTitle: item.seriesTitle,
                                          latest: effectiveLatest, structuredEpisodes: structured?.episodes)
        DiagnosticsLog.write("[追更] 解析 最新=" + String(latest)
                             + " 直链=" + String(map.count) + " 集页面=" + String(pages.count)
                             + (structured?.episodes != nil ? " JSONLD集数=" + String(structured!.episodes!) : "")
                             + (completion.completed ? " 完结=" + (completion.badge ?? "已完结") : ""))
        return Check(latest: effectiveLatest,
                     url: episodeURL,
                     ok: true,
                     episodeMap: map,
                     cookies: fallbackCookies,
                     userAgent: fallbackUA,
                     episodePages: pages,
                     completion: completion.completed ? completion : nil)
    }

    private struct CoverCandidate {
        var source: String
        var url: String
        var score: Int
        var order: Int
    }

    /// 页面封面：og/twitter → JSON 字段 → 任意 img（全量，含懒加载）→ CSS 背景
    /// 最高分 <= 0 时返回 nil（宁可显示"未识别"，也不把模板图标当封面）
    static func posterURL(in html: String, base: URL) -> String? {
        let candidates = coverCandidates(in: html, base: base)
        guard !candidates.isEmpty else {
            DiagnosticsLog.write("[追更] 封面候选 0 个（未识别到）")
            return nil
        }
        // 同分时按文档顺序（order 小者优先），避免结果随机
        let sorted = candidates.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.order < b.order
        }
        guard let best = sorted.first, best.score > 0 else {
            DiagnosticsLog.write("[追更] 封面候选 " + String(candidates.count)
                                 + " 个，最高分 0 → 判定为未识别")
            return nil
        }
        DiagnosticsLog.write("[追更] 封面候选 " + String(candidates.count) + " 个，采用（"
                             + best.source + " score=" + String(best.score) + "）" + best.url)
        return best.url
    }

    private static func coverCandidates(in html: String, base: URL) -> [CoverCandidate] {
        var result: [CoverCandidate] = []
        var order = 0

        // 模板/装饰图特征：命中即丢弃
        let blocked = ["/template/", "logo", "icon", "avatar", "banner", "advert",
                       "loading", "placeholder", "spacer", "pixel", "1x1", ".gif",
                       "search", "point", "gonggao", "jiaocheng", "notice", "total",
                       "arrow", "sprite", "/btn", "play-btn"]
        // 容器类名特征
        let containerKeys = ["vod-img", "vod-pic", "vod-info", "vod-detail",
                             "class=\"pic", "class='pic", "poster", "cover", "detail-img"]
        // 路径加分特征
        let urlKeys = ["upload", "vod", "cover", "poster", "thumb", "_300", "_600"]

        func append(_ raw: String, source: String, context: String) {
            var text = raw.replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "\\/", with: "/")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("//") { text = "https:" + text }
            guard !text.isEmpty, !text.hasPrefix("data:") else { return }
            let lower = text.lowercased()
            guard !blocked.contains(where: { lower.contains($0) }) else { return }
            guard let absolute = absoluteURL(text, base: base) else { return }
            if result.contains(where: { $0.url == absolute }) { return }

            var score = 0
            let lowerContext = context.lowercased()
            if containerKeys.contains(where: { lowerContext.contains($0) }) { score += 5 }
            score += urlKeys.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
            if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".webp") {
                score += 2
            } else if lower.hasSuffix(".png") {
                score -= 1
            }
            order += 1
            result.append(CoverCandidate(source: source, url: absolute, score: score, order: order))
        }

        // 图片标签（含懒加载属性），全量收集，不再限制前 12 张
        let imgPattern = "(?i)<img[^>]*>"
        if let regex = try? NSRegularExpression(pattern: imgPattern, options: [.dotMatchesLineSeparators]) {
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in regex.matches(in: html, range: range) {
                guard let tagRange = Range(match.range, in: html) else { continue }
                let tag = String(html[tagRange])
                let start = max(0, match.range.location - 220)
                let contextLen = match.range.location - start
                let context = (contextLen > 0)
                    ? (html as NSString).substring(with: NSRange(location: start, length: contextLen))
                    : ""

                for attr in ["data-original", "data-src", "data-echo",
                             "data-lazy-src", "data-lazy", "data-url", "src"] {
                    guard let value = attributeValue(attr, in: tag) else { continue }
                    append(value, source: "img:" + attr, context: context)
                    break
                }
                if let srcset = attributeValue("srcset", in: tag),
                   let first = srcset.split(separator: ",").first?
                       .trimmingCharacters(in: .whitespaces).split(separator: " ").first {
                    append(String(first), source: "img:srcset", context: context)
                }
            }
        }

        // JSON / meta
        let patterns: [(String, String)] = [
            ("og:image", "<meta[^>]+property=[\"']og:image[\"'][^>]+content=[\"']([^\"']+)[\"']"),
            ("og:image", "<meta[^>]+content=[\"']([^\"']+)[\"'][^>]+property=[\"']og:image[\"']"),
            ("twitter:image", "<meta[^>]+name=[\"']twitter:image[\"'][^>]+content=[\"']([^\"']+)[\"']"),
            ("json:image", "\"image\"\\s*:\\s*\"([^\"]+)\""),
            ("json:vod_pic", "\"vod_pic(?:_slide|_thumb)?\"\\s*:\\s*\"([^\"]+)\""),
            ("json:pic", "\"(?:pic|cover|poster|thumb)\"\\s*:\\s*\"([^\"]+)\""),
            ("css:background", "(?i)background(?:-image)?\\s*:\\s*url\\(['\"]?([^'\")]+)['\"]?\\)")
        ]
        for (source, pattern) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { continue }
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in regex.matches(in: html, range: range) {
                guard match.numberOfRanges > 1,
                      let sub = Range(match.range(at: 1), in: html) else { continue }
                let start = max(0, match.range.location - 220)
                let contextLen = match.range.location - start
                let context = (contextLen > 0)
                    ? (html as NSString).substring(with: NSRange(location: start, length: contextLen))
                    : ""
                append(String(html[sub]), source: source, context: context)
            }
        }
        return result
    }

    private static func attributeValue(_ name: String, in tag: String) -> String? {
        let pattern = "(?i)" + name + "\\s*=\\s*[\"']([^\"']+)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..<tag.endIndex, in: tag)),
              match.numberOfRanges > 1,
              let sub = Range(match.range(at: 1), in: tag) else { return nil }
        return String(tag[sub])
    }

    // MARK: - 结构化数据（JSON-LD）

    struct Structured {
        var name: String?
        var episodes: Int?
        var image: String?
        var url: String?
    }

    static func structuredData(in html: String) -> Structured? {
        let pattern = "<script[^>]*type=[\"']application/ld\\+json[\"'][^>]*>(.*?)</script>"
        guard let regex = try? NSRegularExpression(pattern: pattern,
                                                   options: [.dotMatchesLineSeparators, .caseInsensitive]) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in regex.matches(in: html, range: range) {
            guard match.numberOfRanges > 1,
                  let sub = Range(match.range(at: 1), in: html) else { continue }
            let raw = String(html[sub])
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) else { continue }
            if let found = walkStructured(object) { return found }
        }
        return nil
    }

    private static func walkStructured(_ object: Any) -> Structured? {
        if let dict = object as? [String: Any] {
            let type = (dict["@type"] as? String) ?? ""
            let types: [String] = (dict["@type"] as? [String]) ?? []
            let isSeries = type.contains("TVSeries") || type.contains("TVShow") || type.contains("Movie")
                || types.contains(where: { $0.contains("TVSeries") || $0.contains("Movie") })
            if isSeries {
                var result = Structured()
                result.name = dict["name"] as? String
                if let count = dict["numberOfEpisodes"] as? Int {
                    result.episodes = count
                } else if let text = dict["numberOfEpisodes"] as? String {
                    result.episodes = Int(text)
                }
                if let image = dict["image"] as? String {
                    result.image = image
                } else if let imageDict = dict["image"] as? [String: Any] {
                    result.image = imageDict["url"] as? String ?? imageDict["contentUrl"] as? String
                }
                result.url = dict["url"] as? String
                if result.name != nil || result.episodes != nil || result.image != nil {
                    return result
                }
            }
            for value in dict.values {
                if let found = walkStructured(value) { return found }
            }
        } else if let array = object as? [Any] {
            for value in array {
                if let found = walkStructured(value) { return found }
            }
        }
        return nil
    }

    /// data-ep-id / data-episode 映射：集号 → 剧集页面地址
    static func episodePageLinks(in html: String, base: URL) -> [Int: String] {
        var result: [Int: String] = [:]
        let patterns = [
            "<a[^>]*data-ep(?:isode)?-?id=[\"'](\\d{1,4})[\"'][^>]*href=[\"']([^\"']+)[\"']",
            "<a[^>]*href=[\"']([^\"']+)[\"'][^>]*data-ep(?:isode)?-?id=[\"'](\\d{1,4})[\"']"
        ]
        for (index, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in regex.matches(in: html, range: range) {
                guard match.numberOfRanges > 2,
                      let first = Range(match.range(at: 1), in: html),
                      let second = Range(match.range(at: 2), in: html) else { continue }
                let episodeText = String(html[first])
                let urlText = String(html[second])
                let episode: Int?
                let link: String
                if index == 0 {
                    episode = Int(episodeText)
                    link = urlText
                } else {
                    episode = Int(urlText)
                    link = episodeText
                }
                guard let ep = episode, ep > 0, ep < 5000 else { continue }
                if result[ep] == nil, let absolute = absoluteURL(link, base: base) {
                    result[ep] = absolute
                }
            }
        }
        return result
    }

    /// JS Cookie 校验页（如 ge_js_validator_xxx：写 Cookie 后 reload）
    static func looksLikeJSCookieValidator(_ html: String) -> Bool {
        let head = String(html.prefix(2000)).lowercased()
        if head.contains("js_validator") { return true }
        if head.contains("document.cookie") && head.contains("location.reload") { return true }
        if head.contains("document.cookie") && html.count < 1500 { return true }
        return false
    }

    /// 200 状态下的 Cloudflare/验证中间页特征
    static func looksLikeChallenge(_ html: String) -> Bool {
        let head = String(html.prefix(4000)).lowercased()
        let markers = ["just a moment", "cf-browser-verification", "challenge-platform",
                       "cf_chl_opt", "enable javascript and cookies",
                       "checking your browser", "attention required"]
        if markers.contains(where: { head.contains($0) }) { return true }
        // 极短且无 m3u8 的页面，多半是中间页/空壳
        if html.count < 1200, !html.lowercased().contains(".m3u8") { return true }
        return false
    }

    // MARK: - 锚点配对（核心）

    /// MacCMS 风格「第N集$地址」配对（可出现在文本、input value、JS 里）
    static func labeledPairs(in html: String, base: URL) -> [Int: String] {
        var result: [Int: String] = [:]
        let pattern = "第\\s*(\\d{1,4})\\s*[集话話]\\s*\\$?\\s*(https?://[^\"'\\s<>\\\\]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in regex.matches(in: html, range: range) {
            guard match.numberOfRanges > 2,
                  let epRange = Range(match.range(at: 1), in: html),
                  let urlRange = Range(match.range(at: 2), in: html),
                  let episode = Int(html[epRange]), episode > 0 else { continue }
            let raw = String(html[urlRange]).replacingOccurrences(of: "&amp;", with: "&")
            guard let absolute = absoluteURL(raw, base: base),
                  absolute.lowercased().contains(".m3u8"),
                  !isBlocked(absolute) else { continue }
            if result[episode] == nil { result[episode] = absolute }
        }
        return result
    }

    /// 解析 <a href="*.m3u8">内文本（第N集） → {集号: 地址}
    static func episodeLinks(in html: String, base: URL) -> [Int: String] {
        var result: [Int: String] = [:]
        let pattern = "<a\\b[^>]*href=[\"']([^\"']+?\\.m3u8[^\"']*)[\"'][^>]*>(.*?)</a>"
        guard let regex = try? NSRegularExpression(pattern: pattern,
                                                   options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return result
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in regex.matches(in: html, range: range) {
            guard match.numberOfRanges > 2,
                  let hrefRange = Range(match.range(at: 1), in: html),
                  let innerRange = Range(match.range(at: 2), in: html) else { continue }
            let href = String(html[hrefRange])
            guard let absolute = absoluteURL(href, base: base),
                  !isBlocked(absolute) else { continue }

            let inner = stripTags(String(html[innerRange]))
            guard let episode = episodeNumber(fromLabel: inner), episode > 0 else { continue }
            if result[episode] == nil { result[episode] = absolute }
        }

        // MacCMS「第N集$地址」补充（含 input value / JS 字符串里的地址）
        for (episode, url) in labeledPairs(in: html, base: base) where result[episode] == nil {
            result[episode] = url
        }
        return result
    }

    /// 从链接文本里取集号：第9集 / 第九集 / EP09 / S01E09 / 09
    static func episodeNumber(fromLabel raw: String) -> Int? {
        let text = raw.replacingOccurrences(of: "$", with: " ")
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // 阿拉伯数字
        let patterns = ["第\\s*(\\d{1,4})\\s*[集话話期]",
                        "(?i)\\bEP?\\.?\\s*(\\d{1,4})\\b",
                        "(?i)\\bS\\d{1,2}\\s*E(\\d{1,4})\\b"]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
               match.numberOfRanges > 1,
               let sub = Range(match.range(at: 1), in: text),
               let value = Int(text[sub]), value > 0 {
                return value
            }
        }

        // 中文数字（第九集 / 第十集 / 第二十集）
        if let regex = try? NSRegularExpression(pattern: "第\\s*([一二三四五六七八九十百零〇两]{1,6})\\s*[集话話]"),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
           match.numberOfRanges > 1,
           let sub = Range(match.range(at: 1), in: text),
           let value = chineseNumber(String(text[sub])) {
            return value
        }

        // 纯数字（如 "09"）
        let digits = text.filter { $0.isNumber }
        if digits.count == text.count, let value = Int(digits), value > 0, value < 5000 {
            return value
        }
        return nil
    }

    private static func chineseNumber(_ text: String) -> Int? {
        let map: [Character: Int] = ["一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5,
                                     "六": 6, "七": 7, "八": 8, "九": 9, "零": 0, "〇": 0]
        if text == "十" { return 10 }
        if let index = text.firstIndex(of: "十") {
            let before = String(text[text.startIndex..<index])
            let after = String(text[text.index(after: index)...])
            let tens = before.isEmpty ? 1 : (map[before.first!] ?? 0)
            let ones = after.isEmpty ? 0 : (map[after.first!] ?? 0)
            return tens * 10 + ones
        }
        return map[text.first!]
    }

    // MARK: - 文本处理

    static func episodeNumbers(in text: String) -> [Int] {
        var result: [Int] = []
        let patterns = [
            "第\\s*(\\d{1,4})\\s*[集话話期]",
            "(?i)\\bEP?\\.?\\s*(\\d{1,4})\\b",
            "(?i)\\bS\\d{1,2}E(\\d{1,4})\\b"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in regex.matches(in: text, range: range) {
                guard match.numberOfRanges > 1,
                      let sub = Range(match.range(at: 1), in: text),
                      let value = Int(text[sub]), value > 0, value < 5000 else { continue }
                result.append(value)
            }
        }
        return result
    }

    static func firstM3U8(in text: String, base: URL) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "[^\"'\\s<>()]+?\\.m3u8(\\?[^\"'\\s<>()]*)?"),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              let range = Range(match.range, in: text) else { return nil }
        let raw = String(text[range])
        guard let absolute = absoluteURL(raw, base: base), !isBlocked(absolute) else { return nil }
        return absolute
    }

    static func pageTitle(from html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "<title[^>]*>(.*?)</title>",
                                                   options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
              let range = Range(match.range(at: 1), in: html) else { return nil }
        return stripTags(String(html[range])).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizeSeries(_ raw: String) -> String {
        var text = raw
        let noise = ["在线观看", "免费观看", "高清", "完整版", "全集", "更新至", "手机版",
                     "- ", " -", "--", "|", "土豪资源", "资源"]
        for item in noise { text = text.replacingOccurrences(of: item, with: " ") }
        if let regex = try? NSRegularExpression(pattern: "第\\s*\\d{1,4}\\s*[集话話].*$") {
            text = regex.stringByReplacingMatches(in: text,
                                                  range: NSRange(text.startIndex..<text.endIndex, in: text),
                                                  withTemplate: "")
        }
        if let regex = try? NSRegularExpression(pattern: "(?i)\\bEP?\\.?\\s*\\d{1,4}\\b.*$") {
            text = regex.stringByReplacingMatches(in: text,
                                                  range: NSRange(text.startIndex..<text.endIndex, in: text),
                                                  withTemplate: "")
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? raw : cleaned
    }

    // MARK: - 工具

    // MARK: - 完结识别（保守策略：标题 / 描述 / 含剧名邻近区）

    private static func detectCompletion(html: String, rawTitle: String?, seriesTitle: String?,
                                         latest: Int, structuredEpisodes: Int?) -> CompletionInfo {
        let titleText = rawTitle ?? ""
        if let hit = completionHit(in: titleText) {
            return finalizeCompletion(hit, latest: latest,
                                      structuredEpisodes: structuredEpisodes, source: "title")
        }
        if let desc = metaDescription(in: html) {
            if let hit = completionHit(in: desc) {
                return finalizeCompletion(hit, latest: latest,
                                          structuredEpisodes: structuredEpisodes, source: "desc")
            }
        }
        // 含剧名邻近区（可见文本中，剧名 ±16 字内出现完结标记）
        let names = [seriesTitle, rawTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
        if !names.isEmpty {
            let plain = normalizeForMatch(visibleText(in: html))
            for name in names {
                let key = normalizeForMatch(name)
                guard key.count >= 2 else { continue }
                var searchStart = plain.startIndex
                var checked = 0
                while checked < 6, let range = plain.range(of: key, range: searchStart..<plain.endIndex) {
                    checked += 1
                    let lo = plain.index(range.lowerBound, offsetBy: -16, limitedBy: plain.startIndex) ?? plain.startIndex
                    let hi = plain.index(range.upperBound, offsetBy: 16, limitedBy: plain.endIndex) ?? plain.endIndex
                    let snippet = String(plain[lo..<hi])
                    if let hit = completionHit(in: snippet) {
                        let result = finalizeCompletion(hit, latest: latest,
                                                        structuredEpisodes: structuredEpisodes, source: "nearTitle")
                        if result.completed { return result }
                    }
                    searchStart = range.upperBound
                }
            }
        }
        return .none
    }

    private static func finalizeCompletion(_ hit: (total: Int?, matched: String),
                                           latest: Int, structuredEpisodes: Int?,
                                           source: String) -> CompletionInfo {
        var total = hit.total
        if let total {
            // 页面最新集超过标称总集数：冲突，宁可不标
            if latest > total { return .none }
        } else if let se = structuredEpisodes, se > 0, se >= latest {
            total = se
        }
        let badge: String
        if let total {
            badge = "已完结 · 全\(total)集"
        } else {
            badge = "已完结"
        }
        return CompletionInfo(completed: true, totalEpisodes: total, badge: badge, source: source)
    }

    /// 返回 (数字总集数, 命中文本)；无数字的“已完结” total = nil
    private static func completionHit(in text: String) -> (total: Int?, matched: String)? {
        let s = normalizeForMatch(text)
        guard !s.isEmpty else { return nil }
        let patterns: [(String, Bool)] = [
            ("全\\s*(\\d{1,4})\\s*集", true),
            ("(\\d{1,4})\\s*集\\s*全", true),
            ("(\\d{1,4})\\s*集\\s*已?完结", true),
            ("已\\s*完\\s*结", false)
        ]
        for (pattern, needsNumber) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let fullRange = NSRange(s.startIndex..<s.endIndex, in: s)
            if needsNumber {
                if let m = regex.firstMatch(in: s, range: fullRange),
                   m.numberOfRanges > 1,
                   let r = Range(m.range(at: 1), in: s),
                   let n = Int(s[r]), n > 0 {
                    let matched = Range(m.range(at: 0), in: s).map { String(s[$0]) } ?? "全\(n)集"
                    return (n, matched)
                }
            } else if regex.firstMatch(in: s, range: fullRange) != nil {
                return (nil, "已完结")
            }
        }
        return nil
    }

    /// 全角数字/空格归一化 + 空白折叠
    private static func normalizeForMatch(_ raw: String) -> String {
        var out = ""
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0xFF10...0xFF19: // 全角 0-9
                if let v = UnicodeScalar(scalar.value - 0xFF10 + 0x30) {
                    out.append(Character(v))
                }
            case 0x3000, 0x00A0:
                out.append(" ")
            default:
                out.append(Character(scalar))
            }
        }
        return out.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 提取 meta description / og:description
    private static func metaDescription(in html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "<meta\\b[^>]*>", options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in regex.matches(in: html, range: range) {
            guard let r = Range(match.range, in: html) else { continue }
            let tag = String(html[r])
            let lower = tag.lowercased()
            guard lower.contains("og:description")
                    || lower.contains("name=\"description\"")
                    || lower.contains("name='description'") else { continue }
            if let content = metaAttributeValue("content", in: tag), !content.isEmpty {
                return stripTags(content)
            }
        }
        return nil
    }

    private static func metaAttributeValue(_ name: String, in tag: String) -> String? {
        let pattern = name + "\\s*=\\s*[\"']([^\"']*)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..<tag.endIndex, in: tag)),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: tag) else { return nil }
        return String(tag[r])
    }

    /// 可见文本：标签替换为空格，避免相邻元素文本粘连造成邻近区误判
    private static func visibleText(in html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<[^>]+>", options: [.dotMatchesLineSeparators]) else {
            return html
        }
        let plain = regex.stringByReplacingMatches(in: html,
                                                   range: NSRange(html.startIndex..<html.endIndex, in: html),
                                                   withTemplate: " ")
        return plain.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#160;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func stripTags(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<[^>]+>", options: [.dotMatchesLineSeparators]) else {
            return html
        }
        let plain = regex.stringByReplacingMatches(in: html,
                                                   range: NSRange(html.startIndex..<html.endIndex, in: html),
                                                   withTemplate: "")
        return plain.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#160;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isBlocked(_ url: String) -> Bool {
        let lower = url.lowercased()
        return blockedHosts.contains { lower.contains($0) }
    }

    private static func absoluteURL(_ raw: String, base: URL) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\/", with: "/")
        if text.hasPrefix("//") { text = (base.scheme ?? "https") + ":" + text }
        return URL(string: text, relativeTo: base)?.absoluteString
    }
}
