import Foundation

/// 把 cues 写回字幕文件：只替换文本，尽量保留原有结构（ASS 保留头部与样式字段）
enum SubtitleWriter {
    struct Outcome {
        let convertedToUTF8: Bool
    }

    static func write(cues: [SubtitleCue], to url: URL) throws -> Outcome {
        let ext = url.pathExtension.lowercased()
        let original = (try? Data(contentsOf: url)) ?? Data()
        let wasUTF8 = (String(data: original, encoding: .utf8) != nil)

        let text: String
        switch ext {
        case "ass", "ssa":
            text = rewriteASS(cues: cues, originalData: original)
        case "srt":
            text = buildSRT(cues: cues)
        default:
            text = buildVTT(cues: cues)
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        return Outcome(convertedToUTF8: !wasUTF8)
    }

    // MARK: - VTT / SRT

    private static func stamp(_ seconds: Double, separator: String = ".") -> String {
        let total = max(0, seconds)
        let hours = Int(total) / 3600
        let minutes = (Int(total) % 3600) / 60
        let secs = Int(total) % 60
        let millis = Int((total - Double(Int(total))) * 1000)
        let base = String(format: "%02d:%02d:%02d", hours, minutes, secs)
        return base + separator + String(format: "%03d", millis)
    }

    private static func buildVTT(cues: [SubtitleCue]) -> String {
        var lines = ["WEBVTT", ""]
        for cue in cues {
            lines.append(stamp(cue.start) + " --> " + stamp(cue.end))
            lines.append(cue.text)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func buildSRT(cues: [SubtitleCue]) -> String {
        var lines: [String] = []
        for (index, cue) in cues.enumerated() {
            lines.append(String(index + 1))
            lines.append(stamp(cue.start, separator: ",") + " --> " + stamp(cue.end, separator: ","))
            lines.append(cue.text)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - ASS（只替换 Dialogue 的文本字段）

    private static func rewriteASS(cues: [SubtitleCue], originalData: Data) -> String {
        let source = decode(originalData) ?? ""
        let sourceLines = source.components(separatedBy: .newlines)
        var dialogueIndices: [Int] = []
        for (index, line) in sourceLines.enumerated() {
            if line.hasPrefix("Dialogue:") { dialogueIndices.append(index) }
        }
        // 数量对不上：按默认样式整体重建（避免错位把时间/样式搞乱）
        guard dialogueIndices.count == cues.count else {
            return buildASSFallback(cues: cues, header: headerLines(from: sourceLines))
        }
        var lines = sourceLines
        for (offset, lineIndex) in dialogueIndices.enumerated() {
            let original = lines[lineIndex]
            let parts = original.components(separatedBy: ",")
            guard parts.count >= 10 else { continue }
            var rebuilt = Array(parts.prefix(9))
            rebuilt.append(cues[offset].text.replacingOccurrences(of: "\n", with: "\\N"))
            lines[lineIndex] = rebuilt.joined(separator: ",")
        }
        return lines.joined(separator: "\n")
    }

    private static func headerLines(from lines: [String]) -> [String] {
        var result: [String] = []
        for line in lines {
            if line.hasPrefix("Dialogue:") || line.hasPrefix("Comment:") { break }
            result.append(line)
        }
        return result
    }

    private static func buildASSFallback(cues: [SubtitleCue], header: [String]) -> String {
        var lines = header.isEmpty ? defaultASSHeader() : header
        if lines.last?.isEmpty == false { lines.append("") }
        lines.append("[Events]")
        lines.append("Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text")
        for cue in cues {
            let start = assStamp(cue.start)
            let end = assStamp(cue.end)
            let text = cue.text.replacingOccurrences(of: "\n", with: "\\N")
            lines.append("Dialogue: 0," + start + "," + end + ",Default,,0,0,0,," + text)
        }
        return lines.joined(separator: "\n")
    }

    private static func defaultASSHeader() -> [String] {
        ["[Script Info]", "ScriptType: v4.00+", "PlayResX: 1920", "PlayResY: 1080", "",
         "[V4+ Styles]",
         "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
         "Style: Default,Arial,64,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,3,0,2,40,40,60,1", ""]
    }

    private static func assStamp(_ seconds: Double) -> String {
        let total = max(0, seconds)
        let hours = Int(total) / 3600
        let minutes = (Int(total) % 3600) / 60
        let secs = Int(total) % 60
        let centis = Int((total - Double(Int(total))) * 100)
        return String(format: "%d:%02d:%02d.%02d", hours, minutes, secs, centis)
    }

    private static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        let gbk = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data: data, encoding: String.Encoding(rawValue: gbk))
    }
}
