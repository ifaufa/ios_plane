import Foundation
import SwiftUI

/// 追更订阅
struct FollowItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var seriesTitle: String
    var pageURL: String
    var latestEpisode: Int
    var latestEpisodeURL: String?
    var lastCheckedAt: Date?
    var failureCount: Int = 0
    var enabled: Bool = true
    var autoDownload: Bool = false
    var hasUnread: Bool = false
    /// 已知的集号 → 地址（用于判断"哪一集是新的"）
    var knownEpisodes: [Int: String] = [:]
}

@MainActor
final class FollowStore: ObservableObject {
    static let shared = FollowStore()
    private static let key = "follow.items.v1"

    @Published private(set) var items: [FollowItem] = []

    var unreadCount: Int { items.filter { $0.hasUnread }.count }

    private init() { load() }

    // MARK: - CRUD

    @discardableResult
    func add(_ item: FollowItem) -> Bool {
        if let index = items.firstIndex(where: { $0.seriesTitle == item.seriesTitle
            && $0.pageURL == item.pageURL }) {
            items[index].latestEpisode = max(items[index].latestEpisode, item.latestEpisode)
            if let url = item.latestEpisodeURL { items[index].latestEpisodeURL = url }
            persist()
            return false
        }
        items.insert(item, at: 0)
        persist()
        DiagnosticsLog.write("[追更] 新增《" + item.seriesTitle + "》第 " + String(item.latestEpisode) + " 集")
        return true
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        persist()
        DiagnosticsLog.write("[追更] 删除订阅")
    }

    func markRead(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].hasUnread = false
        persist()
        FollowNotifier.updateBadge(unreadCount: unreadCount)
    }

    func update(id: UUID, _ mutate: (inout FollowItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[index])
        persist()
    }

    /// 应用一次检查结果（map 为整页"集号→地址"表，用于精确定位与下载）
    func apply(latest: Int, url: String?, map: [Int: String] = [:], id: UUID) {
        if let index = items.firstIndex(where: { $0.id == id }) {
            for (episode, link) in map {
                items[index].knownEpisodes[episode] = link
            }
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastCheckedAt = Date()
        items[index].failureCount = 0
        if latest > items[index].latestEpisode {
            items[index].latestEpisode = latest
            if let url { items[index].latestEpisodeURL = url }
            items[index].hasUnread = true
            FollowNotifier.notifyNewEpisode(series: items[index].seriesTitle,
                                            episode: latest,
                                            itemID: items[index].id)
            FollowNotifier.updateBadge(unreadCount: unreadCount)
            DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle + "》更新到第 " + String(latest) + " 集")
        } else if let url, items[index].latestEpisodeURL == nil {
            items[index].latestEpisodeURL = url
        }
        persist()
    }

    func markFailure(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastCheckedAt = Date()
        items[index].failureCount += 1
        persist()
        if items[index].failureCount == 3 {
            DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle + "》连续失败 3 次，已降频")
        }
    }

    // MARK: - 持久化

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let list = try? JSONDecoder().decode([FollowItem].self, from: data) else { return }
        items = list
        FollowNotifier.updateBadge(unreadCount: unreadCount)
    }
}
