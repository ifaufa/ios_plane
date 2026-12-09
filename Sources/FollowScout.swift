import Foundation

/// 页面抓取与集号识别
enum FollowScout {
    struct Scout {
        var seriesTitle: String
        var latestEpisode: Int
        var latestURL: String?
        var pageURL: URL
    }

    struct Check {
        var latest: Int
        var url: String?
        var ok: Bool
    }

    // MARK: - 抓取

    static func fetchHTML(_ url: URL) async -> String? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in RequestSettings.headers(for: url) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("text/html,application/json;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            return decode(data)
        } catch {
            DiagnosticsLog.write("[追更] 抓取失败：" + error.localizedDescription)
            return nil
        }
    }

    private static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        let gbk = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data: data, encoding: String.Encoding(rawValue: gbk))
    }

    // MARK: - 识别

    /// 从目录页识别剧名 / 最新集 / 最新集地址
    static func scout(pageURL: URL, html: String?) async -> Scout? {
        var source = html
        if source == nil { source = await fetchHTML(pageURL) }
        guard let text = source, !text.isEmpty else { return nil }

        let title = pageTitle(from: text) ?? pageURL.host ?? "未命名剧集"
        let series = normalizeSeries(title)

        let episodes = episodeNumbers(in: text)
        guard let latest = episodes.max() else { return nil }
        let url = m3u8URL(in: text, nearEpisode: latest, base: pageURL) ?? firstM3U8(in: text, base: pageURL)

        DiagnosticsLog.write("[追更] 识别《" + series + "》最新第 " + String(latest) + " 集"
                             + (url == nil ? "（未找到地址）" : ""))
        return Scout(seriesTitle: series, latestEpisode: latest, latestURL: url, pageURL: pageURL)
    }

    /// 按订阅检查是否有新集
    static func check(_ item: FollowItem) async -> Check {
        guard let url = URL(string: item.pageURL) else { return Check(latest: item.latestEpisode, url: nil, ok: false) }
        guard let text = await fetchHTML(url) else {
            return Check(latest: item.latestEpisode, url: nil, ok: false)
        }
        let numbers = episodeNumbers(in: text)
        guard let latest = numbers.max() else {
            return Check(latest: item.latestEpisode, url: nil, ok: false)
        }
        let episodeURL = m3u8URL(in: text, nearEpisode: latest, base: url) ?? firstM3U8(in: text, base: url)
        return Check(latest: max(latest, item.latestEpisode),
                     url: episodeURL ?? item.latestEpisodeURL,
                     ok: true)
    }

    // MARK: - 文本处理

    /// 集号提取：第12集 / 第12话 / EP12 / E12 / 12.m3u8
    static func episodeNumbers(in text: String) -> [Int] {
        var result: [Int] = []
        let patterns = [
            "第\\s*(\\d{1,4})\\s*[集话話期]",
            "(?i)\\bEP?\\.?\\s*(\\d{1,4})\\b",
            "(?i)\\bS\\d{1,2}E(\\d{1,4})\\b",
            "[/_\\-](\\d{1,4})\\.m3u8"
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
        return absolute(String(text[range]), base: base)
    }

    /// 优先找"靠近该集号"的 m3u8
    static func m3u8URL(in text: String, nearEpisode: Int, base: URL) -> String? {
        let patterns = ["第\\s*" + String(nearEpisode) + "\\s*[集话話]",
                        "EP?\\.?\\s*" + String(nearEpisode) + "\\b",
                        "[/_\\-]" + String(nearEpisode) + "\\.m3u8"]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let full = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let match = regex.firstMatch(in: text, range: full),
                  let matchRange = Range(match.range, in: text) else { continue }
            let tail = text[matchRange.upperBound...].prefix(1500)
            if let url = firstM3U8(in: String(tail), base: base) { return url }
        }
        return nil
    }

    static func pageTitle(from html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "<title[^>]*>(.*?)</title>",
                                                   options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
              let range = Range(match.range(at: 1), in: html) else { return nil }
        return String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 剧名归一化：去掉"第N集""在线观看""_高清"等噪音
    static func normalizeSeries(_ raw: String) -> String {
        var text = raw
        let noise = ["在线观看", "免费观看", "高清", "完整版", "全集", "更新至", "手机版", " - ", "|", "_"]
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

    private static func absolute(_ raw: String, base: URL) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\/", with: "/")
        if text.hasPrefix("//") { return (base.scheme ?? "https") + ":" + text }
        return URL(string: text, relativeTo: base)?.absoluteString
    }
}
