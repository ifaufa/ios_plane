import Foundation
import Speech
import AVFoundation

/// 自动生成字幕（语音转写）：边识别边写盘，播放器随时可读
@MainActor
final class SubtitleGenStore: ObservableObject {
    static let shared = SubtitleGenStore()

    enum State: Equatable {
        case idle
        case running
        case finished
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var progressText = ""
    @Published private(set) var activeVideoID: UUID?

    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var outputURL: URL?
    private var cues: [(start: Double, end: Double, text: String)] = []
    private var writtenCount = 0
    private var startedAt = Date()

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// 该视频是否正在生成（用于"字幕生成中…"占位）
    func isGenerating(for id: UUID?) -> Bool {
        guard let id, isRunning else { return false }
        return activeVideoID == id
    }

    /// 翻译（原文生成完成后统一翻译为中文）
    private func translateIfNeeded() {
        guard FeatureFlags.translateEnabled, TranslationSupport.isAvailable else { return }
        let snapshot = cues
        guard !snapshot.isEmpty else { return }
        guard #available(iOS 18.0, *) else { return }
        Task { @MainActor in
            let texts = snapshot.map { $0.text }
            let translated = await SubtitleTranslator.shared.translate(texts, to: "zh-Hans")
            guard translated.count == snapshot.count else {
                DiagnosticsLog.write("[翻译] 结果数量不匹配，跳过写盘")
                return
            }
            let cueList = snapshot.map { SubtitleCue(start: $0.start, end: $0.end, text: $0.text) }
            let vtt = SubtitleTranslationWriter.vtt(from: cueList, translations: translated)
            _ = SubtitleCenter.shared.writeTranslatedTrack(named: "asr-zh.vtt", vtt: vtt)
        }
    }

    var statusText: String {
        switch state {
        case .idle: return ""
        case .running: return progressText
        case .finished: return "字幕已生成"
        case .failed(let message): return message
        }
    }

    // MARK: - 开始 / 取消

    func start(video: VideoItem, localURL: URL, language: String) {
        guard FeatureFlags.asrEnabled else {
            state = .failed("「自动生成字幕」已在设置中关闭")
            return
        }
        guard !isRunning else { return }
        guard video.fileName.lowercased().hasSuffix(".mp4") else {
            state = .failed("分片视频请先转 MP4，再生成字幕")
            return
        }

        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard status == .authorized else {
                    self.state = .failed("未授权语音识别：设置 → 隐私 → 语音识别")
                    return
                }
                self.begin(video: video, localURL: localURL, language: language)
            }
        }
    }

    private func begin(video: VideoItem, localURL: URL, language: String) {
        let dir = localURL.deletingLastPathComponent().appendingPathComponent("subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("asr-original.vtt")

        cues = []
        writtenCount = 0
        outputURL = out
        activeVideoID = video.id
        startedAt = Date()
        state = .running
        progressText = "准备识别…"

        let locale = Locale(identifier: language)
        let reco = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
        recognizer = reco
        guard let reco else {
            state = .failed("当前设备不支持该语言的识别")
            return
        }

        let request = SFSpeechURLRecognitionRequest(url: localURL)
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        // 端侧优先；不支持时自动走在线（用户已允许在线降级）
        if reco.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        if #available(iOS 16.0, *) {
            request.addsPunctuation = true
        }

        DiagnosticsLog.write("[ASR] 开始生成字幕 语言=" + language
                             + " 端侧=" + String(request.requiresOnDeviceRecognition))

        task = reco.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                self?.handle(result: result, error: error)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if case .running = state {
            state = .idle
            progressText = ""
            DiagnosticsLog.write("[ASR] 用户取消，已保留已生成部分")
        }
    }

    // MARK: - 结果处理

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        if let error {
            let message = error.localizedDescription
            if cues.isEmpty {
                state = .failed("识别失败：" + message)
            } else {
                state = .finished
                progressText = "已生成 \(cues.count) 句"
            }
            DiagnosticsLog.write("[ASR] 结束（" + message + "）已生成 "
                                 + String(cues.count) + " 句")
            return
        }

        if let result {
            cues = result.bestTranscription.segments.compactMap { segment in
                let text = segment.substring.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, text.count >= 1 else { return nil }
                return (segment.timestamp, segment.timestamp + max(0.5, segment.duration), text)
            }
            let elapsed = Date().timeIntervalSince(startedAt)
            progressText = "已识别 \(cues.count) 句 · 用时 \(Int(elapsed))s"
            if result.isFinal {
                state = .finished
                writeIfNeeded(force: true)
                DiagnosticsLog.write("[ASR] 完成，共 " + String(cues.count) + " 句")
                translateIfNeeded()
            } else if cues.count - writtenCount >= 8 {
                writeIfNeeded(force: true)
            }
        }
    }

    private func writeIfNeeded(force: Bool) {
        guard let url = outputURL, !cues.isEmpty else { return }
        guard force || cues.count - writtenCount >= 8 else { return }
        var text = "WEBVTT\n\n"
        for cue in cues {
            text += Self.timeText(cue.start) + " --> " + Self.timeText(cue.end) + "\n"
            text += cue.text + "\n\n"
        }
        try? text.write(to: url, atomically: true, encoding: .utf8)
        writtenCount = cues.count
        if isRunning {
            SubtitleCenter.shared.refresh()
        }
    }

    private static func timeText(_ seconds: Double) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        let h = ms / 3_600_000
        let m = (ms % 3_600_000) / 60_000
        let s = (ms % 60_000) / 1000
        let f = ms % 1000
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, f)
    }

    static func dump() {
        DiagnosticsLog.write("[ASR] 状态 " + String(describing: SubtitleGenStore.shared.state))
    }
}
