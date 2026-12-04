import Foundation
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// 译文能力检测（不依赖 iOS 18 类型）
enum TranslationSupport {
    static var isAvailable: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    /// 由字幕文本粗略判断源语言
    static func guessSource(_ text: String) -> String {
        var kana = 0, hangul = 0, cyrillic = 0, latin = 0, han = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF: kana += 1
            case 0xAC00...0xD7AF: hangul += 1
            case 0x0400...0x04FF: cyrillic += 1
            case 0x41...0x7A: latin += 1
            case 0x4E00...0x9FFF: han += 1
            default: break
            }
        }
        if kana > 3 { return "ja" }
        if hangul > 3 { return "ko" }
        if cyrillic > 3 { return "ru" }
        if latin > han { return "en" }
        if han > 0 { return "zh" }
        return "en"
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
@MainActor
final class SubtitleTranslator: ObservableObject {
    static let shared = SubtitleTranslator()

    struct Outcome {
        var texts: [String]
        var error: String?
    }

    @Published var configuration: TranslationSession.Configuration?
    @Published private(set) var progressText = ""
    @Published private(set) var lastError: String?
    @Published private(set) var isWorking = false

    private var pending: [String] = []
    private var sourceLanguage = "en"
    private var targetLanguage = "zh-Hans"
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var sessionStarted = false

    func translate(_ texts: [String],
                   to language: String = "zh-Hans",
                   source: String? = nil) async -> Outcome {
        guard !texts.isEmpty else { return Outcome(texts: [], error: nil) }
        guard !isWorking else { return Outcome(texts: [], error: "已有翻译任务在进行") }

        pending = texts.map { String($0.prefix(200)) }
        targetLanguage = language
        sourceLanguage = source ?? TranslationSupport.guessSource(texts.joined(separator: " "))
        lastError = nil
        isWorking = true
        progressText = "准备翻译…"
        let srcPrefix = String(sourceLanguage.prefix(2))
        let dstPrefix = String(language.prefix(2))
        let sameLanguage = srcPrefix == dstPrefix && !language.contains("Hant")
        DiagnosticsLog.write("[翻译] 源语言=" + srcPrefix + " 目标=" + language
                             + " 条数=" + String(texts.count)
                             + " 同语种=" + (sameLanguage ? "是" : "否"))
        if sameLanguage {
            isWorking = false
            progressText = ""
            let message = "该字幕已是 " + language + "，无需翻译"
            lastError = message
            return Outcome(texts: [], error: message)
        }

        return await withCheckedContinuation { cont in
            continuation = cont
            sessionStarted = false
            // 先清空再设置，确保 translationTask 每次都会重新启动
            configuration = nil
            DispatchQueue.main.async {
                self.configuration = TranslationSession.Configuration(
                    source: Locale.Language(identifier: self.sourceLanguage),
                    target: Locale.Language(identifier: self.targetLanguage)
                )
            }
            // 看门狗：8 秒内会话未启动 → 复位，避免永久卡在「已有任务在进行」
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard self.continuation != nil, !self.sessionStarted else { return }
                let message = "翻译会话未能启动，请重试"
                self.lastError = message
                self.isWorking = false
                self.progressText = ""
                self.configuration = nil
                self.continuation?.resume(returning: Outcome(texts: [], error: message))
                self.continuation = nil
                DiagnosticsLog.write("[翻译] 看门狗触发：会话未启动")
            }
        }
    }

    func run(session: TranslationSession) async {
        sessionStarted = true
        let input = pending
        defer {
            configuration = nil
            pending = []
            progressText = ""
            isWorking = false
        }
        guard !input.isEmpty else {
            continuation?.resume(returning: Outcome(texts: [], error: nil))
            continuation = nil
            return
        }

        do {
            try await session.prepareTranslation()
        } catch {
            let message = friendly(error.localizedDescription)
            lastError = message
            DiagnosticsLog.write("[翻译] 准备失败：" + message)
            continuation?.resume(returning: Outcome(texts: [], error: message))
            continuation = nil
            return
        }

        var output: [String] = []
        output.reserveCapacity(input.count)
        let batchSize = 8
        var index = 0
        while index < input.count {
            let end = min(index + batchSize, input.count)
            let batch = Array(input[index..<end])
            let requests = batch.map { TranslationSession.Request(sourceText: $0) }
            do {
                let responses = try await session.translations(from: requests)
                let texts = responses.map { $0.targetText }
                output.append(contentsOf: texts)
                if texts.count < batch.count {
                    output.append(contentsOf: Array(repeating: "", count: batch.count - texts.count))
                }
                index = end
                progressText = "翻译中 " + String(index) + "/" + String(input.count)
                if index % 24 == 0 {
                    DiagnosticsLog.write("[翻译] 进度 " + String(index) + "/" + String(input.count))
                }
            } catch {
                let message = friendly(error.localizedDescription)
                lastError = message
                DiagnosticsLog.write("[翻译] 批次失败（" + String(index) + "）：" + message)
                continuation?.resume(returning: Outcome(texts: [], error: message))
                continuation = nil
                return
            }
        }
        lastError = nil
        DiagnosticsLog.write("[翻译] 完成 " + String(output.filter { !$0.isEmpty }.count) + "/" + String(input.count) + " 条")
        continuation?.resume(returning: Outcome(texts: output, error: nil))
        continuation = nil
    }

    private func friendly(_ message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("not installed") || lower.contains("language pair") {
            return "缺少离线语言包：请打开「翻译」App 下载对应语言后重试"
        }
        if lower.contains("cancel") { return "翻译已取消" }
        if lower.contains("unable to translate") {
            return "翻译失败（源语言可能判断有误）：可在字幕菜单里改「识别语言」后重试"
        }
        return message
    }
}

@available(iOS 18.0, *)
private struct TranslationHostInner: ViewModifier {
    @ObservedObject private var translator = SubtitleTranslator.shared

    func body(content: Content) -> some View {
        content.translationTask(translator.configuration) { session in
            await translator.run(session: session)
        }
    }
}
#endif

struct TranslationHostModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            content.modifier(TranslationHostInner())
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    func subtitleTranslationHost() -> some View {
        modifier(TranslationHostModifier())
    }
}

enum SubtitleTranslationWriter {
    static func vtt(from cues: [SubtitleCue], translations: [String]) -> String {
        var text = "WEBVTT\n\n"
        for (index, cue) in cues.enumerated() {
            let translated = index < translations.count
                ? translations[index].trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            guard !translated.isEmpty else { continue }
            text += timeText(cue.start) + " --> " + timeText(cue.end) + "\n"
            text += translated + "\n\n"
        }
        return text
    }

    private static func timeText(_ seconds: Double) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        let h = ms / 3_600_000
        let m = (ms % 3_600_000) / 60_000
        let s = (ms % 60_000) / 1000
        let f = ms % 1000
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, f)
    }
}
