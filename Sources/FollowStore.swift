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
    /// 最近一次"检测到新集"的时间（用于列表排序）
    var lastUpdatedAt: Date?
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
    /// 集号 → 直链写入时间（用于判断鉴权是否过期）
    var mediaAddedAt: [Int: Double]?
    /// 是否识别为已完结（粘性：一旦识别保持，除非手动取消）
    var isCompleted: Bool? = nil
    /// 已完结总集数（从「全N集 / N集全 / N集已完结」解析）
    var completionTotal: Int? = nil
    /// 展示文案（如「已完结 · 全24集」）
    var completionBadge: String? = nil
    /// 首次识别为已完结的时间
    var completedAt: Date? = nil
    /// 用户手动取消完结标记后为 true（暂停自动识别，避免下次检查又标回）
    var completionDismissed: Bool? = nil
    /// 保留未看完集数（nil/0 = 不启用窗口；正整数 = 从观看进度往后保持接下来 N 集未看完）
    var keepUnwatched: Int? = nil
    /// 已看完集号（删集后仍保留，用于计算进度与防重复下载）
    var watchedEpisodes: [Int]? = nil
    /// 因未看完已满或暂缺直链挂起的待下载集
    var pendingAutoEpisodes: [Int]? = nil
    /// 用户手动删除的未看集（不自动补回）
    var manuallyRemovedEpisodes: [Int]? = nil

    /// 直链有效期（秒）：带 auth 的地址通常 1 小时内失效，留余量
    static let mediaTTL: Double = 45 * 60

    func mediaURL(_ episode: Int) -> String? {
        guard let value = mediaMap?[episode], !value.isEmpty else { return nil }
        if isMediaStale(episode) { return nil }
        return value
    }

    /// 原始直链（不管是否过期，供下载失败诊断用）
    func rawMediaURL(_ episode: Int) -> String? {
        guard let value = mediaMap?[episode], !value.isEmpty else { return nil }
        return value
    }

    func isMediaStale(_ episode: Int) -> Bool {
        guard let stamp = mediaAddedAt?[episode] else { return false }
        return Date().timeIntervalSince1970 - stamp > FollowItem.mediaTTL
    }

    func pageURL(_ episode: Int) -> String? {
        if let value = episodePageMap?[episode], !value.isEmpty { return value }
        // 兼容旧数据：knownEpisodes 里非 .m3u8 的当页面地址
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
            // 合并重新识别到的集地址，避免重新添加追更后仍缺少旧集信息
            if let incomingMedia = item.mediaMap, !incomingMedia.isEmpty {
                var media = items[index].mediaMap ?? [:]
                var stamps = items[index].mediaAddedAt ?? [:]
                let now = Date().timeIntervalSince1970
                for (episode, link) in incomingMedia where !link.isEmpty {
                    media[episode] = link
                    stamps[episode] = now
                    items[index].knownEpisodes[episode] = link
                }
                items[index].mediaMap = media
                items[index].mediaAddedAt = stamps
            }
            if let incomingPages = item.episodePageMap, !incomingPages.isEmpty {
                var pages = items[index].episodePageMap ?? [:]
                for (episode, link) in incomingPages where !link.isEmpty {
                    pages[episode] = link
                    if items[index].knownEpisodes[episode] == nil {
                        items[index].knownEpisodes[episode] = link
                    }
                }
                items[index].episodePageMap = pages
            }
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
        // 标记已读即终结当前所有未读新集；否则后续下载/看完按 pendingNewEpisodes 重算会把 NEW 重新点亮
        items[index].pendingNewEpisodes = nil
        persist()
        FollowNotifier.updateBadge(unreadCount: unreadCount)
    }

    func update(id: UUID, _ mutate: (inout FollowItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[index])
        persist()
    }

    /// 手动取消完结标记：同时暂停自动识别，避免下次检查又标回来
    func clearCompletion(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isCompleted = nil
        items[index].completionTotal = nil
        items[index].completionBadge = nil
        items[index].completedAt = nil
        items[index].completionDismissed = true
        persist()
        DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle + "》手动取消完结标记")
    }

    /// 清除「手动取消」标记，恢复自动识别（下次检查可重新标完结）
    func restoreCompletionDetection(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].completionDismissed = nil
        persist()
        DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle + "》恢复完结自动识别")
    }

    /// 应用一次检查结果：更新页面集号/地址，并按"上次最新集+1…本次最新集"精确记录新增
    func apply(pageLatest: Int, newRange: [Int], urlChanged: [Int],
               map: [Int: String], pageMap: [Int: String] = [:],
               completion: FollowScout.CompletionInfo? = nil, id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let oldLatest = items[index].latestEpisode

        if !map.isEmpty {
            var media = items[index].mediaMap ?? [:]
            var stamps = items[index].mediaAddedAt ?? [:]
            let now = Date().timeIntervalSince1970
            for (episode, link) in map {
                media[episode] = link
                stamps[episode] = now
                items[index].knownEpisodes[episode] = link
            }
            items[index].mediaMap = media
            items[index].mediaAddedAt = stamps
        }
        if !pageMap.isEmpty {
            var pages = items[index].episodePageMap ?? [:]
            for (episode, link) in pageMap {
                pages[episode] = link
                if items[index].knownEpisodes[episode] == nil {
                    items[index].knownEpisodes[episode] = link
                }
            }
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
            items[index].lastUpdatedAt = Date()
            if let link = map[pageLatest] { items[index].latestEpisodeURL = link }
            let fresh = newRange.filter { $0 > 0 }
            let merged = Array(Set((items[index].pendingNewEpisodes ?? []) + fresh)).sorted()
            items[index].pendingNewEpisodes = merged.isEmpty ? nil : merged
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

        if let completion {
            // 用户手动取消过自动识别 → 不再自动标完结
            if !(items[index].completionDismissed ?? false) {
                if completion.completed {
                    if items[index].isCompleted != true {
                        items[index].isCompleted = true
                        items[index].completedAt = Date()
                        let badge = completion.badge ?? "已完结"
                        DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle
                                             + "》识别为已完结（" + badge
                                             + "，来源=" + completion.source + "）")
                    }
                    if let total = completion.totalEpisodes { items[index].completionTotal = total }
                    if let badge = completion.badge { items[index].completionBadge = badge }
                } else if items[index].isCompleted == true, pageLatest > oldLatest {
                    // 粘性保持：完结后若页面又冒出新集，记录但不自动清除
                    DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle
                                         + "》已完结后检查到更多集（第" + String(pageLatest) + "集），保持完结标记")
                }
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

    // MARK: - 保留未看完窗口状态

    func setKeepUnwatched(id: UUID, count: Int?) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].keepUnwatched = count
        persist()
        DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle + "》保留未看完集数="
                             + (count.map { String($0) } ?? "0"))
    }

    /// 标记某集已看完；返回是否为新增记录
    @discardableResult
    func markEpisodeWatched(id: UUID, episode: Int) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        var watched = items[index].watchedEpisodes ?? []
        let isNew = !watched.contains(episode)
        if isNew {
            watched.append(episode)
            watched.sort()
            items[index].watchedEpisodes = watched
        }
        items[index].pendingNewEpisodes = (items[index].pendingNewEpisodes ?? []).filter { $0 != episode }
        items[index].pendingAutoEpisodes = (items[index].pendingAutoEpisodes ?? []).filter { $0 != episode }
        items[index].manuallyRemovedEpisodes = (items[index].manuallyRemovedEpisodes ?? []).filter { $0 != episode }
        items[index].hasUnread = !(items[index].pendingNewEpisodes ?? []).isEmpty
        persist()
        FollowNotifier.updateBadge(unreadCount: unreadCount)
        return isNew
    }

    func setPendingAutoEpisodes(id: UUID, episodes: [Int]) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let sorted = Array(Set(episodes)).sorted()
        let newValue: [Int]? = sorted.isEmpty ? nil : sorted
        guard items[index].pendingAutoEpisodes != newValue else { return }
        items[index].pendingAutoEpisodes = newValue
        persist()
    }

    func removePendingAutoEpisode(id: UUID, episode: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard (items[index].pendingAutoEpisodes ?? []).contains(episode) else { return }
        items[index].pendingAutoEpisodes = (items[index].pendingAutoEpisodes ?? []).filter { $0 != episode }
        if items[index].pendingAutoEpisodes?.isEmpty == true { items[index].pendingAutoEpisodes = nil }
        persist()
    }

    /// 标记某集被用户手动删除（不算已看完，之后不自动补回）
    func markManuallyRemoved(id: UUID, episode: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var list = items[index].manuallyRemovedEpisodes ?? []
        guard !list.contains(episode) else { return }
        list.append(episode)
        list.sort()
        items[index].manuallyRemovedEpisodes = list
        items[index].pendingAutoEpisodes = (items[index].pendingAutoEpisodes ?? []).filter { $0 != episode }
        if items[index].pendingAutoEpisodes?.isEmpty == true { items[index].pendingAutoEpisodes = nil }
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
            // 清理旧版本遗留的“已读但仍有 pendingNewEpisodes”不一致状态
            if !migrated.hasUnread {
                migrated.pendingNewEpisodes = nil
            } else if migrated.pendingNewEpisodes?.isEmpty == true {
                migrated.pendingNewEpisodes = nil
            }
            return migrated
        }
        FollowNotifier.updateBadge(unreadCount: unreadCount)
    }

    /// 回填某一集的媒体地址（浏览器嗅探到后调用）：只写 mediaMap，绝不覆盖页面地址
    func setMedia(id: UUID, episode: Int, url: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var map = items[index].mediaMap ?? [:]
        map[episode] = url
        items[index].mediaMap = map
        items[index].knownEpisodes[episode] = url
        var stamps = items[index].mediaAddedAt ?? [:]
        stamps[episode] = Date().timeIntervalSince1970
        items[index].mediaAddedAt = stamps
        persist()
        DiagnosticsLog.write("[追更] 回填媒体地址 第" + String(episode) + "集（页面地址保留）")
    }

    /// 写入剧集页面地址：只补空缺，不覆盖已有
    func setPage(id: UUID, episode: Int, url: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var pages = items[index].episodePageMap ?? [:]
        if pages[episode] == nil { pages[episode] = url }
        items[index].episodePageMap = pages
        persist()
    }

    /// 回收失效直链（保留页面地址）
    func invalidateMedia(id: UUID, episode: Int, reason: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var map = items[index].mediaMap ?? [:]
        guard map[episode] != nil else { return }
        map.removeValue(forKey: episode)
        items[index].mediaMap = map
        if var stamps = items[index].mediaAddedAt { stamps.removeValue(forKey: episode); items[index].mediaAddedAt = stamps }
        persist()
        DiagnosticsLog.write("[追更] 第" + String(episode) + "集直链已回收（" + reason + "），保留页面地址")
    }

    func clearMedia(id: UUID, episode: Int) {
        invalidateMedia(id: id, episode: episode, reason: "手动清除")
    }

    /// 恢复为"刚添加追更时"的状态：清空全部直链，只保留剧集页面地址
    func resetToPageOnly(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let cleared = (items[index].mediaMap ?? [:]).count
        items[index].mediaMap = nil
        items[index].mediaAddedAt = nil
        // 老数据清理：knownEpisodes 里遗留的 m3u8 条目
        items[index].knownEpisodes = items[index].knownEpisodes.filter {
            !$0.value.lowercased().contains(".m3u8")
        }
        persist()
        DiagnosticsLog.write("[追更] 《" + items[index].seriesTitle
                             + "》已恢复为页面地址模式（清空 " + String(cleared) + " 条直链）")
    }

    /// 列表排序：只把"有更新（NEW）"的提到最前；其余保持添加顺序，不因检查时间重排
    var sortedItems: [FollowItem] {
        items.enumerated()
            .sorted { a, b in
                let aNew = a.element.hasUnread
                let bNew = b.element.hasUnread
                if aNew != bNew { return aNew }
                if aNew {
                    let at = a.element.lastUpdatedAt ?? .distantPast
                    let bt = b.element.lastUpdatedAt ?? .distantPast
                    if at != bt { return at > bt }
                }
                return a.offset < b.offset
            }
            .map { $0.element }
    }
}
