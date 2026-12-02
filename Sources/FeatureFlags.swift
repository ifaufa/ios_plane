import Foundation

/// 新增智能功能的统一开关（设置 → 智能与辅助）
enum FeatureFlags {
    static let sleepKey = "feature.sleepTimer"
    static let introOutroKey = "feature.introOutro"
    static let introAutoKey = "feature.introOutro.auto"
    static let asrKey = "feature.autoSubtitle"
    static let translateKey = "feature.subtitleTranslate"

    static var sleepEnabled: Bool { bool(sleepKey, default: true) }
    static var introOutroEnabled: Bool { bool(introOutroKey, default: true) }
    static var introAutoEnabled: Bool { bool(introAutoKey, default: false) }
    static var asrEnabled: Bool { bool(asrKey, default: true) }
    static var translateEnabled: Bool { bool(translateKey, default: true) }

    private static func bool(_ key: String, default fallback: Bool) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? fallback
    }
}
