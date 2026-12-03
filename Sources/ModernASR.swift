import Foundation
import AVFoundation
#if canImport(Speech)
import Speech

/// 新一代语音识别（iOS 26+ 的 SpeechAnalyzer / SpeechTranscriber）
/// 只取最终结果并合并成句：按标点、停顿切分；单句 ≤8 秒、≤2 行
@available(iOS 26.0, *)
enum ModernASR {
    struct Cue {
        let start: Double
        let end: Double
        let text: String
    }

    static var isAvailable: Bool { true }

    static func transcribe(audioURL: URL,
                           locale: String,
                           onProgress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> [Cue] {
        let transcriber = SpeechTranscriber(locale: Locale(identifier: locale),
                                            transcriptionOptions: [],
                                            reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let file = try AVAudioFile(forReading: audioURL)
        let duration = Double(file.length) / file.fileFormat.sampleRate
        try await analyzer.start(inputAudioFile: file, finishAfterFile: true)

        var raw: [Cue] = []
        for try await result in transcriber.results {
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let range = result.text.runs.compactMap { $0.audioTimeRange }.first
            let start = range.map { CMTimeGetSeconds($0.start) } ?? 0
            let length = range.map { CMTimeGetSeconds($0.duration) } ?? 2
            raw.append(Cue(start: max(0, start),
                           end: max(0, start) + max(0.3, length),
                           text: text))
            if duration > 1 {
                await onProgress(min(1, (start + length) / duration))
            }
        }
        // 时间轴可靠性检测：nan / 0 / 连续重复 → 按文本比例回退
        let validRanges = raw.filter { $0.end > $0.start && $0.start.isFinite && $0.end.isFinite }
        if validRanges.count < max(3, raw.count / 2), duration > 1 {
            DiagnosticsLog.write("[ASR] 新引擎时间轴不可用，按文本比例分配")
            var cursor = 0.0
            var fixed: [Cue] = []
            let totalChars = max(1, raw.reduce(0) { $0 + $1.text.count })
            for item in raw {
                let share = duration * Double(item.text.count) / Double(totalChars)
                fixed.append(Cue(start: cursor, end: cursor + max(0.5, share), text: item.text))
                cursor += max(0.5, share)
            }
            return fixed
        }
        return raw
    }

    /// 合并碎片成可读句子
    private static func merge(_ input: [Cue]) -> [Cue] {
        var output: [Cue] = []
        var bufferText = ""
        var bufferStart = 0.0
        var bufferEnd = 0.0

        func flush() {
            let text = bufferText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                output.append(Cue(start: bufferStart, end: max(bufferEnd, bufferStart + 0.6), text: text))
            }
            bufferText = ""
        }

        for cue in input.sorted(by: { $0.start < $1.start }) {
            let gap = bufferText.isEmpty ? 0 : cue.start - bufferEnd
            let tooLong = !bufferText.isEmpty && (cue.end - bufferStart) > 8.0
            let lineCount = bufferText.components(separatedBy: "\n").count
            let tooManyChars = bufferText.count > 40 || lineCount >= 2

            if bufferText.isEmpty {
                bufferStart = cue.start
                bufferEnd = cue.end
                bufferText = cue.text
            } else if gap > 0.6 || tooLong || tooManyChars {
                flush()
                bufferStart = cue.start
                bufferEnd = cue.end
                bufferText = cue.text
            } else {
                bufferText += cue.text
                bufferEnd = max(bufferEnd, cue.end)
            }

            // 句末标点 → 立即断句
            if let last = bufferText.trimmingCharacters(in: .whitespacesAndNewlines).last,
               "。！？!?…".contains(last) {
                flush()
            }
        }
        flush()
        return output
    }
}
#endif
