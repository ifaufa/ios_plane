import Foundation
import NaturalLanguage

/// 语言感知断句：NaturalLanguage 的句边界 + 长度/次级标点启发式
/// 说明：Apple 的 NaturalLanguage 不提供"标点概率"，这里用 NLTokenizer(.sentence)
/// 得到语言感知的句边界，再用长度上限与次级标点做二次切分，最后合并过短碎片。
enum SentenceSplitter {
    static let enabledKey = "subtitle.nlpSplit"

    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: enabledKey) as? Bool) ?? true
    }

    /// 把一段文本切成可读的句子片段
    static func split(_ text: String, maxChars: Int = 24) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard isEnabled else { return basicSplit(trimmed, maxChars: maxChars) }

        let sentences = sentenceBoundaries(trimmed)
        var output: [String] = []
        for sentence in sentences {
            let clean = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            if effectiveCount(clean) < 2 {
                // 纯标点碎片并入上一条
                if !output.isEmpty {
                    output[output.count - 1] += clean
                } else {
                    output.append(clean)
                }
                continue
            }
            if clean.count <= maxChars {
                output.append(clean)
            } else {
                output.append(contentsOf: basicSplit(clean, maxChars: maxChars))
            }
        }
        return merged(output, maxChars: maxChars)
    }

    /// 语言感知的句边界
    private static func sentenceBoundaries(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var ranges: [Range<String.Index>] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            ranges.append(range)
            return true
        }
        guard !ranges.isEmpty else { return [text] }
        return ranges.map { String(text[$0]) }
    }

    /// 次级切分：标点 + 长度上限
    static func basicSplit(_ text: String, maxChars: Int) -> [String] {
        var parts: [String] = []
        var buffer = ""
        for character in text {
            buffer.append(character)
            let isStop = "。！？!?；;，,…".contains(character)
            if isStop, buffer.count >= 8 {
                parts.append(buffer)
                buffer = ""
            } else if buffer.count >= maxChars {
                parts.append(buffer)
                buffer = ""
            }
        }
        if !buffer.isEmpty { parts.append(buffer) }

        // 纯标点碎片并入相邻
        var merged: [String] = []
        for part in parts {
            if effectiveCount(part) < 2, !merged.isEmpty {
                merged[merged.count - 1] += part
            } else {
                merged.append(part)
            }
        }
        return merged.isEmpty ? [text] : merged
    }

    private static func merged(_ parts: [String], maxChars: Int) -> [String] {
        var result: [String] = []
        for part in parts {
            if effectiveCount(part) < 2, !result.isEmpty {
                result[result.count - 1] += part
            } else {
                result.append(part)
            }
        }
        return result.isEmpty ? parts : result
    }

    /// 有效字符数（字母/数字/汉字，不含标点与空白）
    static func effectiveCount(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { partial, scalar in
            if CharacterSet.alphanumerics.contains(scalar) { return partial + 1 }
            if (0x4E00...0x9FFF).contains(scalar.value) { return partial + 1 }
            if (0x3040...0x30FF).contains(scalar.value) { return partial + 1 }
            if (0xAC00...0xD7AF).contains(scalar.value) { return partial + 1 }
            return partial
        }
    }
}
