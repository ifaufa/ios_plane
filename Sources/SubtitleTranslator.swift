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

    private var pending: [String] = []
    private var targetLanguage = "zh-Hans"
    private var continuation: CheckedContinuation<Outcome, Never>?

    /// 批量翻译（每批 25 条，串行；失败重试 1 次）
    func translate(_ texts: [String], to language: String = "zh-Hans") async -> Outcome {
        guard !texts.isEmpty else { return Outcome(texts: [], error: nil) }
        pending = texts
        targetLanguage = language
        progressText = "准备翻译…"
        lastError = nil
        return await withCheckedContinuation { cont in
            continuation = cont
            configuration = TranslationSession.Configuration(
                source: nil,
                target: Locale.Language(identifier: language)
            )
        }
    }

    func run(session: TranslationSession) async {
        let input = pending
        defer {
            configuration = nil
            pending = []
            progressText = ""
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
            DiagnosticsLog.write("[翻译] 语言包不可用：" + message)
            continuation?.resume(returning: Outcome(texts: [], error: message))
            continuation = nil
            return
        }

        var output: [String] = []
        output.reserveCapacity(input.count)
        let batchSize = 25
        var index = 0
        while index < input.count {
            let end = min(index + batchSize, input.count)
            let batch = Array(input[index..<end])
            let requests = batch.map { TranslationSession.Request(sourceText: $0) }
            do {
                let responses = try await session.translations(from: requests)
                let texts = responses.map { $0.targetText }
                if texts.count == batch.count {
                    output.append(contentsOf: texts)
                } else {
                    output.append(contentsOf: texts)
                    output.append(contentsOf: Array(repeating: "", count: batch.count - texts.count))
                }
                index = end
                progressText = "翻译中 " + String(index) + "/" + String(input.count)
                DiagnosticsLog.write("[翻译] 进度 " + String(index) + "/" + String(input.count))
            } catch {
                // 单批重试一次
                do {
                    let responses = try await session.translations(from: requests)
                    output.append(contentsOf: responses.map { $0.targetText })
                    index = end
                } catch {
                    let message = friendly(error.localizedDescription)
                    lastError = message
                    DiagnosticsLog.write("[翻译] 批次失败：" + message)
                    continuation?.resume(returning: Outcome(texts: [], error: message))
                    continuation = nil
                    return
                }
            }
        }
        lastError = nil
        DiagnosticsLog.write("[翻译] 完成 " + String(output.filter { !$0.isEmpty }.count) + "/" + String(input.count) + " 条")
        continuation?.resume(returning: Outcome(texts: output, error: nil))
        continuation = nil
    }

    private func friendly(_ message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("unable to translate") || lower.contains("not installed")
            || lower.contains("unavailable") || lower.contains("download") {
            return "缺少离线语言包：请打开「翻译」App 下载对应语言（如 英语→简体中文）后重试"
        }
        if lower.contains("cancel") { return "翻译已取消" }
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

/// 把 translationTask 挂到播放器上（低版本原样返回）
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

// MARK: - 双语字幕写盘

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
