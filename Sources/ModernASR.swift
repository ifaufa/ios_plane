import Foundation
import AVFoundation
#if canImport(Speech)
import Speech

/// 新一代语音识别（iOS 26+ 的 SpeechAnalyzer / SpeechTranscriber）
/// 与系统的"实时字幕"同一代技术：长音频连续转写、内置断句与标点
@available(iOS 26.0, *)
enum ModernASR {
    struct Cue {
        let start: Double
        let end: Double
        let text: String
    }

    static var isAvailable: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// 把音频文件整段转写，返回带时间轴的句子
    static func transcribe(audioURL: URL,
                           locale: String,
                           onProgress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> [Cue] {
        let localeID = Locale(identifier: locale)
        let transcriber = SpeechTranscriber(locale: localeID,
                                            transcriptionOptions: [],
                                            reportingOptions: [.volatileResults],
                                            attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let file = try AVAudioFile(forReading: audioURL)
        let duration = Double(file.length) / file.fileFormat.sampleRate

        try await analyzer.start(inputAudioFile: file, finishAfterFile: true)

        var cues: [Cue] = []
        for try await result in transcriber.results {
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let range = result.text.runs.compactMap { run -> CMTimeRange? in
                run.audioTimeRange
            }.first
            let start = range.map { CMTimeGetSeconds($0.start) } ?? 0
            let length = range.map { CMTimeGetSeconds($0.duration) } ?? 2
            cues.append(Cue(start: max(0, start), end: max(0, start) + max(0.4, length), text: text))
            if duration > 1 {
                let progress = min(1, (start + length) / duration)
                await onProgress(progress)
            }
        }
        return cues
    }
}
#endif
