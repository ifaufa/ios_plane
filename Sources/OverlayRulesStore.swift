import Foundation

/// 站点级"点选屏蔽"规则：host → [元素签名]
enum OverlayRulesStore {
    private static let key = "browser.overlayRules.v1"

    static var all: [String: [String]] {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: [String]]) ?? [:]
    }

    static func rules(for host: String) -> [String] {
        all[host] ?? []
    }

    @discardableResult
    static func add(_ signature: String, host: String) -> Bool {
        guard !signature.isEmpty, !host.isEmpty else { return false }
        var dict = all
        var list = dict[host] ?? []
        guard !list.contains(signature) else { return false }
        list.append(signature)
        if list.count > 200 { list.removeFirst(list.count - 200) }
        dict[host] = list
        UserDefaults.standard.set(dict, forKey: key)
        return true
    }

    static func remove(signature: String, host: String) {
        var dict = all
        guard var list = dict[host], list.contains(signature) else { return }
        list.removeAll { $0 == signature }
        if list.isEmpty { dict.removeValue(forKey: host) } else { dict[host] = list }
        UserDefaults.standard.set(dict, forKey: key)
    }

    static func removeAll(host: String) {
        var dict = all
        dict.removeValue(forKey: host)
        UserDefaults.standard.set(dict, forKey: key)
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// 已记录的站点（按条数倒序）
    static var hosts: [(host: String, count: Int)] {
        all.map { ($0.key, $0.value.count) }
            .sorted { $0.count > $1.count }
    }

    static var totalCount: Int {
        all.values.reduce(0) { $0 + $1.count }
    }

    /// 清理旧版全局自选规则（迁移时直接丢弃）
    static func purgeLegacy() {
        UserDefaults.standard.removeObject(forKey: "browser.overlaySelectors")
    }
}
