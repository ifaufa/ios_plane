import Foundation

/// 内置浏览器识别磁力链接（地址栏 / 页面链接 / 弹窗跳转）
enum BrowserMagnetHandler {
    /// 校验并返回标准化后的磁力链接（要求 magnet: 且含合法 xt=urn:btih:）
    static func normalized(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.lowercased().hasPrefix("magnet:") else { return nil }
        let lower = text.lowercased()
        // 40 位 hex 或 32 位 base32，后面必须是参数结束/分隔
        let pattern = "xt=urn:btih:([0-9a-f]{40}|[a-z2-7]{32})(?:&|$)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              regex.firstMatch(in: lower, range: NSRange(lower.startIndex..<lower.endIndex, in: lower)) != nil else {
            return nil
        }
        return text
    }

    /// 磁力中的显示名（dn 参数，做百分号解码）
    static func displayName(from magnet: String) -> String? {
        guard let qIndex = magnet.firstIndex(of: "?") else { return nil }
        let query = magnet[magnet.index(after: qIndex)...]
        for part in query.split(separator: "&") {
            let lower = part.lowercased()
            guard lower.hasPrefix("dn=") else { continue }
            let raw = String(part.dropFirst(3)).replacingOccurrences(of: "+", with: " ")
            let decoded = raw.removingPercentEncoding ?? raw
            let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// 磁力哈希前 8 位（展示用）
    static func shortHash(from magnet: String) -> String? {
        let pattern = "xt=urn:btih:([0-9a-fA-F]{40}|[a-zA-Z2-7]{32})"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: magnet, range: NSRange(magnet.startIndex..<magnet.endIndex, in: magnet)),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: magnet) else { return nil }
        return String(magnet[r].prefix(8)).uppercased()
    }
}
