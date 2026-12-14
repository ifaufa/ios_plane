import Foundation

/// 站点级"点选屏蔽"规则：host → [元素签名]
enum OverlayRulesStore {
    private static let key = "browser.overlayRules.v1"
    private static let timesKey = "browser.overlayRuleTimes.v1"

    private static var times: [String: Double] {
        (UserDefaults.standard.dictionary(forKey: timesKey) as? [String: Double]) ?? [:]
    }

    private static func timeKey(_ host: String, _ signature: String) -> String {
        host + "||" + signature
    }

    static func time(for signature: String, host: String) -> Date? {
        guard let stamp = times[timeKey(host, signature)] else { return nil }
        return Date(timeIntervalSince1970: stamp)
    }

    private static func setTime(_ date: Date?, host: String, signature: String) {
        var dict = times
        let key = timeKey(host, signature)
        if let date {
            dict[key] = date.timeIntervalSince1970
        } else {
            dict.removeValue(forKey: key)
        }
        UserDefaults.standard.set(dict, forKey: timesKey)
    }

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
        setTime(Date(), host: host, signature: signature)
        return true
    }

    static func remove(signature: String, host: String) {
        var dict = all
        guard var list = dict[host], list.contains(signature) else { return }
        list.removeAll { $0 == signature }
        if list.isEmpty { dict.removeValue(forKey: host) } else { dict[host] = list }
        UserDefaults.standard.set(dict, forKey: key)
        setTime(nil, host: host, signature: signature)
    }

    static func removeAll(host: String) {
        var dict = all
        for signature in dict[host] ?? [] {
            setTime(nil, host: host, signature: signature)
        }
        dict.removeValue(forKey: host)
        UserDefaults.standard.set(dict, forKey: key)
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: timesKey)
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
