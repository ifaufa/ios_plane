import Foundation

/// 新增智能功能的统一开关（设置 → 智能与辅助）
enum FeatureFlags {
    static let sleepKey = "feature.sleepTimer"
    static let asrKey = "feature.autoSubtitle"
    static let translateKey = "feature.subtitleTranslate"
    static let ttsKey = "feature.subtitleTTS"
    static let convertKey = "feature.convertToMP4"
    static let followKey = "feature.follow"
    static let followAutoDownloadKey = "feature.follow.autoDownload"
    /// 新追更默认保留的未看完集数（0 = 不限制/关闭）
    static let followKeepUnwatchedKey = "feature.follow.keepUnwatched"

    static var sleepEnabled: Bool { bool(sleepKey, default: true) }
    static var asrEnabled: Bool { bool(asrKey, default: true) }
    static var translateEnabled: Bool { bool(translateKey, default: true) }
    static var ttsEnabled: Bool { bool(ttsKey, default: false) }
    static var convertEnabled: Bool { bool(convertKey, default: true) }
    static var followEnabled: Bool { bool(followKey, default: true) }
    static var followAutoDownloadEnabled: Bool { bool(followAutoDownloadKey, default: false) }
    static var followKeepUnwatched: Int { int(followKeepUnwatchedKey, default: 0) }

    private static func bool(_ key: String, default fallback: Bool) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? fallback
    }

    private static func int(_ key: String, default fallback: Int) -> Int {
        (UserDefaults.standard.object(forKey: key) as? Int) ?? fallback
    }
}
