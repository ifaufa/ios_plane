import Foundation
import Speech
import AVFoundation

/// 自动生成字幕：音频流式分块识别，覆盖全片；端侧失败自动回退在线
@MainActor
final class SubtitleGenStore: ObservableObject {
    static let shared = SubtitleGenStore()

    enum State: Equatable {
        case idle
        case preparing
        case running(Double)     // 0...1
        case finished
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var activeVideoID: UUID?
    @Published private(set) var cueCount = 0
    @Published private(set) var usingOnDevice = true
    @Published private(set) var stageText = ""
    @Published private(set) var usedModern = false
    private var currentLanguage = "zh-CN"

    private var cancelRequested = false
    private var cues: [(start: Double, end: Double, text: String)] = []
    private var rawFragments: [CueBuilder.Fragment] = []
    private var audioDuration: Double = 0
    private var outputURL: URL?
    private var lastFlushCount = 0

    var isRunning: Bool {
        switch state {
        case .preparing, .running: return true
        default: return false
        }
    }

    func isGenerating(for id: UUID?) -> Bool {
        guard let id, isRunning else { return false }
        return activeVideoID == id
    }

    /// 菜单上的文案（让失败/进度可见）
    var menuTitle: String {
        switch state {
        case .idle:
            return "自动生成字幕（语音转写）"
        case .preparing:
            return "准备音频…"
        case .running(let progress):
            return stageText.isEmpty
                ? "生成中 " + String(Int(progress * 100)) + "%…"
                : stageText
        case .finished:
            let engine = usedModern ? "新一代" : (usingOnDevice ? "通用·端侧" : "通用·在线")
            return "已生成（" + String(cueCount) + " 句 · " + engine + "）"
        case .failed(let message):
            return "生成失败：" + message
        }
    }

    // MARK: - 入口

    func start(video: VideoItem, localURL: URL, language: String) {
        guard FeatureFlags.asrEnabled else {
            state = .failed("已在设置中关闭")
            return
        }
        guard !isRunning else { return }

        state = .preparing
        currentLanguage = language
        stageText = "正在请求语音识别权限…"
        activeVideoID = video.id
        cues = []
        rawFragments = []
        audioDuration = 0
        cueCount = 0
        lastFlushCount = 0
        cancelRequested = false

        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard status == .authorized else {
                    self.state = .failed("未授权语音识别")
                    DiagnosticsLog.write("[ASR] 未授权语音识别")
                    return
                }
                self.run(video: video, localURL: localURL, language: language)
            }
        }
    }

    /// 切换视频时清理（正在生成则停止并保留已生成部分）
    func resetIfNeeded(for id: UUID?) {
        if isRunning {
            if activeVideoID != id {
                cancel()
                DiagnosticsLog.write("[ASR] 切换视频，已停止生成（保留已生成部分）")
            }
            return
        }
        if activeVideoID != id {
            state = .idle
            stageText = ""
            cueCount = 0
            activeVideoID = nil
        }
    }

    func cancel() {
        cancelRequested = true
        if isRunning {
            state = .idle
            stageText = ""
            DiagnosticsLog.write("[ASR] 用户取消，已保留 " + String(cueCount) + " 句")
        }
    }

    // MARK: - 主流程

    private func run(video: VideoItem, localURL: URL, language: String) {
        outputURL = SubtitleCenter.subtitleDirectory(for: video)
            .appendingPathComponent("asr-original.vtt")

        Task { @MainActor in
            do {
                stageText = "正在准备音频…"
                let audioURL = try await resolveAudioURL(video: video, localURL: localURL)
                defer {
                    if audioURL != localURL {
                        try? FileManager.default.removeItem(at: audioURL)
                    }
                }
                let enginePref = UserDefaults.standard.string(forKey: "asr.engine") ?? "auto"
                let preferModern = enginePref == "modern"
                    || (enginePref == "auto" && (language.hasPrefix("ja") || language.hasPrefix("en")))
                if preferModern {
                    try await transcribeModern(audioURL: audioURL, language: language)
                } else {
                    try await transcribe(audioURL: audioURL, language: language)
                }
            } catch {
                if cancelRequested {
                    state = .idle
                } else {
                    state = .failed(error.localizedDescription)
                }
                DiagnosticsLog.write("[ASR] 失败：" + error.localizedDescription
                                     + "（已生成 " + String(cueCount) + " 句）")
            }
        }
    }

    /// 输出前 5 条示例，便于核对时长与字数
    private func logSamples() {
        for cue in cues.prefix(5) {
            let duration = cue.end - cue.start
            DiagnosticsLog.write("[ASR] 示例 " + Self.timeText(cue.start) + "–" + Self.timeText(cue.end)
                                 + String(format: " (%.1fs, %d字) ", duration, cue.text.count)
                                 + "「" + cue.text + "」")
        }
    }

    /// 新一代引擎（iOS 26+）
    private func transcribeModern(audioURL: URL, language: String) async throws {
        guard #available(iOS 26.0, *) else {
            try await transcribe(audioURL: audioURL, language: language)
            return
        }
        state = .running(0)
        let result: [ModernASR.Cue]
        do {
            result = try await ModernASR.transcribe(audioURL: audioURL, locale: language) { progress in
                self.state = .running(progress)
            }
        } catch {
            // 新引擎读不了该容器 → 回退通用引擎，并给出可自动消失的提示
            DiagnosticsLog.write("[ASR] 新引擎无法读取该音频，回退通用引擎：" + error.localizedDescription)
            rawFragments = []
            PlaybackStore.shared.notifyTransient("新引擎不支持该音频，已回退通用引擎")
            try await transcribe(audioURL: audioURL, language: language)
            return
        }
        rawFragments = result.map { CueBuilder.Fragment(start: $0.start, end: $0.end, text: $0.text) }
        audioDuration = max(audioDuration, rawFragments.map { $0.end }.max() ?? 0)
        rebuildCues()
        cueCount = cues.count
        flush(force: true)
        guard !cancelRequested else { state = .idle; return }
        state = .finished
        usedModern = true
        DiagnosticsLog.write("[ASR] 新一代引擎完成，共 " + String(cueCount) + " 句")
        translateIfNeeded()
    }

    /// 分片：离线抽 ADTS 音频（不经过本地 HTTP 服务，避免与播放冲突）
    private func resolveAudioURL(video: VideoItem, localURL: URL) async throws -> URL {
        if video.fileName.lowercased().hasSuffix(".mp4") {
            return localURL
        }
        guard video.fileName.lowercased().hasSuffix(".m3u8") else {
            throw GenError(message: "该条目没有可识别的音频")
        }
        let playlistURL = VideoLibrary.assetsDir.appendingPathComponent(video.fileName)
        let dir = playlistURL.deletingLastPathComponent()
        guard let entries = HLSEditor.parsePlaylist(playlistURL), !entries.isEmpty else {
            throw GenError(message: "该分片无法生成字幕，请先转 MP4（播放列表不可读）")
        }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("asr-" + video.id.uuidString + ".aac")
        try? FileManager.default.removeItem(at: temp)
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: temp) else {
            throw GenError(message: "无法创建临时音频文件")
        }
        var totalBytes = 0
        var totalDuration: Double = 0
        var audioFrames = 0
        var processed = 0
        for entry in entries {
            totalDuration += entry.duration
            let url = dir.appendingPathComponent(entry.uri)
            processed += 1
            if processed % 200 == 0 {
                DiagnosticsLog.write("[ASR] 抽取音频 " + String(processed) + "/" + String(entries.count))
            }
            guard let data = try? Data(contentsOf: url) else { continue }
            let demuxer = TSDemuxer()
            demuxer.quiet = true
            demuxer.onADTSFrame = { frame, _ in
                guard !frame.isEmpty else { return }
                handle.write(frame)
                totalBytes += frame.count
                audioFrames += 1
            }
            demuxer.consume(data)
            demuxer.finish()
        }
        try? handle.close()
        guard totalBytes > 1024 else {
            try? FileManager.default.removeItem(at: temp)
            DiagnosticsLog.write("[ASR] 分片音频抽取失败：段=" + String(entries.count) + " 字节=" + String(totalBytes))
            throw GenError(message: "该分片无法生成字幕，请先转 MP4（未能抽取到音频）")
        }
        // 音频自检（不播放、不出声：只做轨道探测）
        let probe = AVURLAsset(url: temp)
        guard let tracks = try? await probe.loadTracks(withMediaType: .audio),
              tracks.first != nil else {
            try? FileManager.default.removeItem(at: temp)
            DiagnosticsLog.write("[ASR] 音频自检失败：无法识别音轨 字节=" + String(totalBytes))
            throw GenError(message: "分片音频格式不受支持，请先转 MP4")
        }
        let probedDuration = (try? await probe.load(.duration))?.seconds ?? 0

        audioDuration = totalDuration
        DiagnosticsLog.write("[ASR] 分片音频 段=" + String(entries.count)
                             + " 音频帧=" + String(audioFrames)
                             + " 字节=" + String(totalBytes)
                             + " 时长=" + String(format: "%.1f", totalDuration) + "s"
                             + " 自检=" + String(format: "%.1f", probedDuration) + "s")
        return temp
    }

    // MARK: - 识别

    private func transcribe(audioURL: URL, language: String) async throws {
        let asset = AVURLAsset(url: audioURL)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            throw GenError(message: "音频轨读取失败")
        }
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)) else {
            throw GenError(message: "设备不支持该语言识别")
        }
        usingOnDevice = recognizer.supportsOnDeviceRecognition

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1
        ]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw GenError(message: "无法读取音频") }
        reader.add(output)
        guard reader.startReading() else {
            throw GenError(message: "音频读取启动失败")
        }

        audioDuration = duration
        let perChunk = 16000 * 40        // 40 秒
        let overlap = 16000 * 1          // 1 秒重叠，避免切断句子
        var pending: [Float] = []
        var chunkStart: Double = 0
        var processed: Double = 0

        while !cancelRequested, let sample = output.copyNextSampleBuffer() {
            if let block = CMSampleBufferGetDataBuffer(sample) {
                var length = 0
                var total = 0
                var pointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(block, atOffset: 0,
                                               lengthAtOffsetOut: &length,
                                               totalLengthOut: &total,
                                               dataPointerOut: &pointer) == noErr,
                   let base = pointer {
                    let count = total / MemoryLayout<Float>.size
                    base.withMemoryRebound(to: Float.self, capacity: count) { p in
                        pending.append(contentsOf: UnsafeBufferPointer(start: p, count: count))
                    }
                }
            }
            CMSampleBufferInvalidate(sample)

            while pending.count >= perChunk, !cancelRequested {
                let chunk = Array(pending.prefix(perChunk))
                pending.removeFirst(perChunk - overlap)
                try await recognize(chunk: chunk,
                                    offset: chunkStart,
                                    recognizer: recognizer,
                                    language: language)
                chunkStart += Double(perChunk - overlap) / 16000.0
                processed = chunkStart
                let progress = duration > 1 ? min(1, processed / duration) : 0
                state = .running(progress)
            }
        }
        if !cancelRequested, !pending.isEmpty {
            try await recognize(chunk: pending,
                                offset: chunkStart,
                                recognizer: recognizer,
                                language: language)
        }
        reader.cancelReading()

        guard !cancelRequested else {
            state = .idle
            return
        }
        flush(force: true)
        state = .finished
        stageText = ""
        usedModern = false
        DiagnosticsLog.write("[ASR] 完成，共 " + String(cueCount) + " 句，端侧=" + String(usingOnDevice))
        logSamples()
        translateIfNeeded()
    }

    /// 识别一块 20 秒音频（端侧失败自动回退在线；无语音块静默跳过）
    private func recognize(chunk: [Float],
                           offset: Double,
                           recognizer: SFSpeechRecognizer,
                           language: String) async throws {
        // 静音预判：能量过低直接跳过，避免系统返回 no speech
        if isSilent(chunk) { return }

        do {
            let segments = try await requestOnce(chunk: chunk,
                                                 recognizer: recognizer,
                                                 onDevice: usingOnDevice)
            append(segments: segments, offset: offset)
            flush(force: false)
        } catch {
            let message = error.localizedDescription
            if Self.isNoSpeech(message) { return }
            if Self.isRetryable(message) {
                for attempt in 1...2 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if let segments = try? await requestOnce(chunk: chunk, recognizer: recognizer, onDevice: usingOnDevice) {
                        append(segments: segments, offset: offset)
                        flush(force: false)
                        DiagnosticsLog.write("[ASR] 重试成功（第 " + String(attempt) + " 次）")
                        return
                    }
                }
                DiagnosticsLog.write("[ASR] 连续失败，跳过该块（" + message + "）")
                return
            }

            if usingOnDevice, Self.isOnDeviceUnavailable(message) {
                let allowOnline = (UserDefaults.standard.object(forKey: "asr.allowOnline") as? Bool) ?? true
                guard allowOnline else {
                    throw GenError(message: "端侧不可用，已按设置停止（可在设置中允许在线识别）")
                }
                usingOnDevice = false
                DiagnosticsLog.write("[ASR] 端侧不可用（" + message + "），改走在线识别")
                do {
                    let segments = try await requestOnce(chunk: chunk,
                                                         recognizer: recognizer,
                                                         onDevice: false)
                    append(segments: segments, offset: offset)
                    flush(force: false)
                    return
                } catch {
                    let second = error.localizedDescription
                    if Self.isNoSpeech(second) { return }
                    throw GenError(message: friendly(second))
                }
            }
            throw GenError(message: friendly(message))
        }
    }

    /// 整块静音判定（RMS 阈值，默认值不开放设置）
    private func isSilent(_ chunk: [Float]) -> Bool {
        guard !chunk.isEmpty else { return true }
        var sum: Double = 0
        for value in chunk { sum += Double(value) * Double(value) }
        let rms = (sum / Double(chunk.count)).squareRoot()
        return rms < 0.0035
    }

    private static func isNoSpeech(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("no speech") || lower.contains("empty recognition")
            || lower.contains("1110") || lower.contains("no recognition")
    }

    private static func isRetryable(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("retry") || lower.contains("timeout") || lower.contains("timed out")
            || lower.contains("connection") || lower.contains("network") || lower.contains("1109")
    }

    private static func isOnDeviceUnavailable(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("siri and dictation") || lower.contains("1101")
            || lower.contains("not available") || lower.contains("on-device")
    }

    private func requestOnce(chunk: [Float],
                             recognizer: SFSpeechRecognizer,
                             onDevice: Bool) async throws -> [(Double, Double, String)] {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition, onDevice {
            request.requiresOnDeviceRecognition = true
        }
        if #available(iOS 16.0, *) {
            request.addsPunctuation = true
        }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: 16000,
                                   channels: 1,
                                   interleaved: false)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(chunk.count)) else {
            throw GenError(message: "音频缓冲创建失败")
        }
        buffer.frameLength = AVAudioFrameCount(chunk.count)
        if let target = buffer.floatChannelData?[0] {
            chunk.withUnsafeBufferPointer { source in
                target.update(from: source.baseAddress!, count: chunk.count)
            }
        }
        request.append(buffer)
        request.endAudio()

        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            let task = recognizer.recognitionTask(with: request) { result, error in
                guard !resumed else { return }
                if let error {
                    resumed = true
                    cont.resume(throwing: error)
                    return
                }
                guard let result, result.isFinal else { return }
                resumed = true
                cont.resume(returning: result.bestTranscription.segments.map {
                    ($0.timestamp, $0.timestamp + max(0.4, $0.duration), $0.substring)
                })
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
                guard !resumed else { return }
                resumed = true
                task.cancel()
                cont.resume(throwing: GenError(message: "识别超时"))
            }
        }
    }

    private func append(segments: [(Double, Double, String)], offset: Double) {
        for segment in segments {
            let text = segment.2.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            rawFragments.append(CueBuilder.Fragment(start: offset + segment.0,
                                                    end: offset + segment.1,
                                                    text: text))
        }
        rebuildCues()
        cueCount = cues.count
    }

    /// 统一成句 + 时间轴整形
    private func rebuildCues() {
        let built = CueBuilder.build(from: rawFragments, totalDuration: audioDuration)
        cues = built.map { ($0.start, $0.end, $0.text) }
    }

    private func flush(force: Bool) {
        guard let url = outputURL, !cues.isEmpty else { return }
        if SubtitleCenter.isEdited(url: url) {
            DiagnosticsLog.write("[ASR] 该字幕已手工编辑，停止自动写入")
            return
        }
        guard force || cues.count - lastFlushCount >= 5 else { return }
        var text = "WEBVTT\n\n"
        for cue in cues {
            text += Self.timeText(cue.start) + " --> " + Self.timeText(cue.end) + "\n"
            text += cue.text + "\n\n"
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        lastFlushCount = cues.count
        SubtitleCenter.shared.refresh()
    }

    private func friendly(_ message: String) -> String {
        if message.contains("Siri and Dictation") {
            return "系统听写未开启（设置 → 通用 → 键盘 → 听写）"
        }
        if message.contains("1109") { return "网络异常，请重试" }
        if message.contains("201") || message.contains("203") { return "语音识别受限，请检查权限" }
        if message.contains("Empty recognition") { return "未识别到有效语音（可换语言重试）" }
        return message
    }

    // MARK: - 翻译

    private func translateIfNeeded() {
        guard FeatureFlags.translateEnabled, TranslationSupport.isAvailable, !cues.isEmpty else { return }
        guard #available(iOS 18.0, *) else { return }
        let sourcePrefix = String(currentLanguage.prefix(2))
        guard sourcePrefix != "zh" else {
            DiagnosticsLog.write("[翻译] 跳过：识别语言=" + currentLanguage + " 已是中文")
            return
        }
        let snapshot = cues
        Task { @MainActor in
            let texts = snapshot.map { $0.2 }
            let outcome = await SubtitleTranslator.shared.translate(texts, to: "zh-Hans",
                                                                    source: String(currentLanguage.prefix(2)))
            guard outcome.error == nil, outcome.texts.count == snapshot.count else {
                if let error = outcome.error {
                    DiagnosticsLog.write("[翻译] 未生成译文：" + error)
                }
                return
            }
            let cueList = snapshot.map { SubtitleCue(start: $0.0, end: $0.1, text: $0.2) }
            let vtt = SubtitleTranslationWriter.vtt(from: cueList, translations: outcome.texts)
            _ = SubtitleCenter.shared.writeTranslatedTrack(named: "asr-zh.vtt", vtt: vtt)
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

    struct GenError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
