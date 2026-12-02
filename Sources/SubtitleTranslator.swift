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

    @Published var configuration: TranslationSession.Configuration?

    private var pending: [String] = []
    private var continuation: CheckedContinuation<[String], Never>?

    /// 批量翻译；不支持或失败时返回空数组（调用方降级为仅原文）
    func translate(_ texts: [String], to language: String = "zh-Hans") async -> [String] {
        guard !texts.isEmpty else { return [] }
        pending = texts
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
        }
        guard !input.isEmpty else {
            continuation?.resume(returning: [])
            continuation = nil
            return
        }
        var output: [String] = []
        do {
            try await session.prepareTranslation()
            for text in input {
                if let response = try? await session.translate(text) {
                    output.append(response.targetText)
                } else {
                    output.append("")
                }
            }
        } catch {
            DiagnosticsLog.write("[翻译] 失败：" + error.localizedDescription)
        }
        continuation?.resume(returning: output)
        continuation = nil
        DiagnosticsLog.write("[翻译] 完成 "
                             + String(output.filter { !$0.isEmpty }.count)
                             + "/" + String(input.count) + " 条")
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
