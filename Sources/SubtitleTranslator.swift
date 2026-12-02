import Foundation
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// 字幕翻译（Apple 离线翻译，iOS 18.0+）
/// 用 SwiftUI 的 translationTask 提供 TranslationSession，这里做请求排队
@MainActor
final class SubtitleTranslator: ObservableObject {
    static let shared = SubtitleTranslator()

    @Published var configuration: TranslationSession.Configuration?

    private var pending: [String] = []
    private var continuation: CheckedContinuation<[String], Never>?

    static var isSupported: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    /// 批量翻译；不支持时原样返回空数组（调用方降级为仅原文）
    func translate(_ texts: [String], to language: String = "zh-Hans") async -> [String] {
        guard Self.isSupported, !texts.isEmpty else { return [] }
        pending = texts
        return await withCheckedContinuation { cont in
            continuation = cont
            if #available(iOS 18.0, *) {
                configuration = TranslationSession.Configuration(
                    source: nil,
                    target: Locale.Language(identifier: language)
                )
            }
        }
    }

    @available(iOS 18.0, *)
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
            // 逐条翻译（分批过大会被系统限流）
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
        DiagnosticsLog.write("[翻译] 完成 " + String(output.filter { !$0.isEmpty }.count) + "/" + String(input.count) + " 条")
    }
}

/// 把 translationTask 挂到播放器上（低版本原样返回）
struct TranslationHostModifier: ViewModifier {
    @ObservedObject private var translator = SubtitleTranslator.shared

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.translationTask(translator.configuration) { session in
                await translator.run(session: session)
            }
        } else {
            content
        }
    }
}

extension View {
    func subtitleTranslationHost() -> some View {
        modifier(TranslationHostModifier())
    }
}

// MARK: - 双语字幕写盘

enum SubtitleTranslationWriter {
    /// 生成译文轨文本（VTT）
    static func vtt(from cues: [SubtitleCue], translations: [String]) -> String {
        var text = "WEBVTT\n\n"
        for (index, cue) in cues.enumerated() {
            let translated = index < translations.count ? translations[index].trimmingCharacters(in: .whitespacesAndNewlines) : ""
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
