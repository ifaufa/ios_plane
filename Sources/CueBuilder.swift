import Foundation

/// 把"词级/短语级"片段合并成可读字幕，并做时间轴整形
/// 规则：单条 ≤24 字、≤6 秒、≤2 行；最短显示 max(1.2s, 字数÷6)；间隔 >0.5s 断句
enum CueBuilder {
    struct Fragment {
        var start: Double
        var end: Double
        var text: String

        var duration: Double { max(0, end - start) }
        var charCount: Int { text.count }
    }

    static let maxChars = 24
    static let maxDuration = 6.0
    static let gapSplit = 0.5
    static let minSeconds = 1.2
    static let charsPerSecond = 6.0

    static func build(from input: [Fragment], totalDuration: Double) -> [Fragment] {
        guard !input.isEmpty else { return [] }
        // 纯标点片段先并入相邻（在合并前做一次，减少无意义碎片）
        let sorted = input
            .map { Fragment(start: $0.start, end: $0.end, text: sanitize($0.text)) }
            .filter { !$0.text.isEmpty }
            .sorted { $0.start < $1.start }

        // ① 合并成句
        var merged: [Fragment] = []
        var text = ""
        var start = 0.0
        var end = 0.0

        func flush() {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                merged.append(Fragment(start: start, end: max(end, start + 0.3), text: trimmed))
            }
            text = ""
        }

        for item in sorted {
            if text.isEmpty {
                start = item.start
                end = item.end
                text = item.text
            } else {
                let gap = item.start - end
                let tooLong = (item.end - start) > maxDuration
                let tooWide = text.count >= maxChars
                if gap > gapSplit || tooLong || tooWide {
                    flush()
                    start = item.start
                    end = item.end
                    text = item.text
                } else {
                    text += stripLeadingPunctuation(item.text)
                    end = max(end, item.end)
                }
            }
            if let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last,
               "。！？!?…".contains(last) {
                flush()
            }
        }
        flush()

        // ② 时长整形 + 超长切分 + 单调校验
        var output: [Fragment] = []
        for (index, cue) in merged.enumerated() {
            var piece = cue
            let needed = max(minSeconds, Double(piece.charCount) / charsPerSecond)
            if piece.duration < needed {
                let limit: Double
                if index + 1 < merged.count {
                    limit = max(piece.start + 0.2, merged[index + 1].start - 0.1)
                } else {
                    limit = totalDuration > 0 ? max(piece.start + 0.2, totalDuration - 0.05) : piece.start + needed
                }
                piece.end = min(max(piece.end, piece.start + needed), max(limit, piece.start + 0.3))
            }

            // 超长：优先语言感知断句，再按字数切分并分配时长
            if piece.charCount > maxChars || piece.duration > maxDuration + 0.5 {
                let parts = SentenceSplitter.split(piece.text, maxChars: maxChars)
                let total = max(0.4, piece.duration)
                let totalChars = max(1, parts.reduce(0) { $0 + $1.count })
                var cursor = piece.start
                for part in parts {
                    let share = total * Double(part.count) / Double(totalChars)
                    let partEnd = min(piece.end, cursor + max(0.6, share))
                    output.append(Fragment(start: cursor, end: max(cursor + 0.4, partEnd), text: part))
                    cursor = partEnd
                }
            } else {
                output.append(piece)
            }
        }

        // ③ 单调不重叠
        var fixed: [Fragment] = []
        var previousEnd = -1.0
        for cue in output {
            var item = cue
            if item.start <= previousEnd {
                item.start = previousEnd + 0.02
            }
            if item.end <= item.start {
                item.end = item.start + 0.4
            }
            previousEnd = item.end
            fixed.append(item)
        }
        return fixed
    }

    /// 去首尾空白、压缩重复标点
    static func sanitize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "，，+", with: "，", options: .regularExpression)
        text = text.replacingOccurrences(of: "。。+", with: "。", options: .regularExpression)
        text = stripLeadingPunctuation(text)
        return text
    }

    /// 去掉开头的标点（避免"下一段以逗号开头"）
    static func stripLeadingPunctuation(_ raw: String) -> String {
        let punctuation = CharacterSet(charactersIn: "，,、；;：:。.！!？?…· ")
        var text = raw
        while let first = text.unicodeScalars.first, punctuation.contains(first) {
            text.removeFirst()
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 按标点/长度切分长句（每段 ≤24 字）
    static func split(_ text: String) -> [String] {
        return SentenceSplitter.basicSplit(text, maxChars: maxChars)
        var parts: [String] = []
        var buffer = ""
        for character in text {
            buffer.append(character)
            if "。！？!?，,；;…".contains(character), buffer.count >= 8 {
                parts.append(buffer.trimmingCharacters(in: .whitespaces))
                buffer = ""
            } else if buffer.count >= maxChars {
                parts.append(buffer.trimmingCharacters(in: .whitespaces))
                buffer = ""
            }
        }
        let tail = buffer.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { parts.append(tail) }
        return parts.isEmpty ? [text] : parts
    }
}
