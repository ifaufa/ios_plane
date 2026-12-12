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
    /// 上次检查时页面的最新集（更新检测基准）
    var lastSeenEpisode: Int?
    /// 本次新增、尚未处理的集（精确到每一集）
    var pendingNewEpisodes: [Int]?
    /// 同集号但地址发生变化的集
    var urlChangedEpisodes: [Int]?
    /// 添加订阅时从浏览器导出的 Cookie（用于通过 Cloudflare 等校验）
    var cookies: [String: String]?
    /// 添加订阅时的 User-Agent（与 Cookie 配套）
    var userAgent: String?
    /// 最近一次失败原因
    var lastFailureReason: String?
    /// 最近一次"获得兜底名额"的时间（用于轮转）
    var lastFallbackAt: Date?
    /// 本轮因名额不足而未做兜底，等待下一轮
    var pendingFallback: Bool?
    /// 封面远程地址（失败可重试）
    var coverURL: String?
    /// 封面本地文件名（Documents/FollowCovers）
    var coverFile: String?
    /// 集号 → m3u8 直链（可下载）
    var mediaMap: [Int: String]?
    /// 集号 → 剧集页面地址（无直链时用浏览器打开）
    var episodePageMap: [Int: String]?

    func mediaURL(_ episode: Int) -> String? {
        if let value = mediaMap?[episode], !value.isEmpty { return value }
        if let legacy = knownEpisodes[episode], legacy.lowercased().contains(".m3u8") { return legacy }
        return nil
    }

    func pageURL(_ episode: Int) -> String? {
        if let value = episodePageMap?[episode], !value.isEmpty { return value }
        if let legacy = knownEpisodes[episode], !legacy.lowercased().contains(".m3u8") { return legacy }
        return nil
    }

    var seenEdge: Int { lastSeenEpisode ?? latestEpisode }
    var pendingNew: [Int] { pendingNewEpisodes ?? [] }
    var urlChanged: [Int] { urlChangedEpisodes ?? [] }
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
        if let item = items.first(where: { $0.id == id }) {
            FollowCoverStore.remove(file: item.coverFile)
        }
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

    /// 应用一次检查结果：更新页面集号/地址，并按"上次最新集+1…本次最新集"精确记录新增
    func apply(pageLatest: Int, newRange: [Int], urlChanged: [Int],
               map: [Int: String], pageMap: [Int: String] = [:], id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }

        for (episode, link) in map {
            items[index].knownEpisodes[episode] = link
            var media = items[index].mediaMap ?? [:]
            media[episode] = link
            items[index].mediaMap = media
        }
        for (episode, link) in pageMap {
            var pages = items[index].episodePageMap ?? [:]
            pages[episode] = link
            items[index].episodePageMap = pages
        }
        items[index].lastCheckedAt = Date()
        items[index].failureCount = 0
        if items[index].lastSeenEpisode == nil {
            items[index].lastSeenEpisode = items[index].latestEpisode
        }
        let seen = items[index].seenEdge

        if pageLatest > seen {
            items[index].lastSeenEpisode = pageLatest
            items[index].latestEpisode = max(items[index].latestEpisode, pageLatest)
            if let link = map[pageLatest] { items[index].latestEpisodeURL = link }
            let fresh = newRange.filter { $0 > 0 }
            items[index].pendingNewEpisodes = (items[index].pendingNewEpisodes ?? []) + fresh
            items[index].hasUnread = true
            FollowNotifier.notifyEpisodes(series: items[index].seriesTitle,
                                          episodes: fresh,
                                          itemID: items[index].id)
            FollowNotifier.updateBadge(unreadCount: unreadCount)
            DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle + "》新增 "
                                 + fresh.map { "第" + String($0) + "集" }.joined(separator: "、"))
        } else {
            if pageLatest < seen {
                items[index].lastSeenEpisode = pageLatest
                DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle
                                     + "》集号回退，基准调整为 " + String(pageLatest))
            }
            if let link = map[pageLatest], items[index].latestEpisodeURL == nil {
                items[index].latestEpisodeURL = link
            }
        }

        if !urlChanged.isEmpty {
            items[index].urlChangedEpisodes = urlChanged
            DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle + "》地址已更新："
                                 + urlChanged.map { "第" + String($0) + "集" }.joined(separator: "、"))
        }
        persist()
    }

    /// 标记某集已处理（下载/已读），并从待处理列表移除
    func markEpisodeHandled(id: UUID, episode: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].pendingNewEpisodes = (items[index].pendingNewEpisodes ?? []).filter { $0 != episode }
        items[index].hasUnread = !(items[index].pendingNewEpisodes ?? []).isEmpty
        FollowNotifier.updateBadge(unreadCount: unreadCount)
        persist()
    }

    /// 因名额不足未做兜底：不计失败、不改 lastCheckedAt，保持"待兜底"
    func markPendingFallback(id: UUID, reason: String? = nil) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].pendingFallback = true
        if let reason { items[index].lastFailureReason = reason }
        persist()
    }

    /// 记录本轮已消耗兜底名额（用于轮转）
    func markFallbackAttempt(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastFallbackAt = Date()
        items[index].pendingFallback = false
        persist()
    }

    func markFailure(id: UUID, reason: String? = nil) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastCheckedAt = Date()
        items[index].failureCount += 1
        if let reason { items[index].lastFailureReason = reason }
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
        items = list.map { item in
            var migrated = item
            if migrated.mediaMap == nil && migrated.episodePageMap == nil {
                var media: [Int: String] = [:]
                var pages: [Int: String] = [:]
                for (episode, url) in item.knownEpisodes {
                    if url.lowercased().contains(".m3u8") { media[episode] = url } else { pages[episode] = url }
                }
                if !media.isEmpty { migrated.mediaMap = media }
                if !pages.isEmpty { migrated.episodePageMap = pages }
            }
            return migrated
        }
        FollowNotifier.updateBadge(unreadCount: unreadCount)
    }

    /// 回填某一集的媒体地址（浏览器嗅探到后调用）
    func setMedia(id: UUID, episode: Int, url: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var map = items[index].mediaMap ?? [:]
        map[episode] = url
        items[index].mediaMap = map
        items[index].knownEpisodes[episode] = url
        persist()
        DiagnosticsLog.write("[追更] 回填媒体地址 第" + String(episode) + "集")
    }

    func clearMedia(id: UUID, episode: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var map = items[index].mediaMap ?? [:]
        map.removeValue(forKey: episode)
        items[index].mediaMap = map
        items[index].knownEpisodes.removeValue(forKey: episode)
        persist()
    }
}
