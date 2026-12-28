import Foundation
import SwiftUI

/// 追更「未看完待看集数」窗口管理：
/// - N = 未看完待看集数（不是库内该剧总集数），同时库内该剧在可维持时保持 N 集总数
/// - 已看完的集先作为“已看完占位”保留，不立即删除
/// - 新集下载成功入库、库内总数超过 N 时，才删除最早的已看完占位；未看完的集永不自动删除
/// - 补下顺序：从观看进度往后，按集号顺序保持接下来 N 集未看完
/// - 未看完已满 N 时新集挂起为待下载；看完一集后补一集（下载成功后才替换旧已看完占位）
/// - 现有「补下缺失集」逻辑保持不变，不依赖也不修改本窗口数据
@MainActor
final class FollowWindowManager: ObservableObject {
    static let shared = FollowWindowManager()

    weak var library: VideoLibrary?

    /// UI 刷新信号（库内条目变更 / 窗口状态变化时递增）
    @Published private(set) var revision = 0

    private var pendingDeletionIDs: [UUID] = []
    /// 因已看完占位暂受保护（播放中/剪辑引用）而等待后续重试的超额清理剧集
    private var pendingTrimFollowIDs: Set<UUID> = []
    private var didStartupReconcile = false

    private init() {}

    private var currentLibrary: VideoLibrary? {
        library ?? DownloadManager.shared.library ?? FollowScheduler.shared.library
    }

    private func bump() { revision &+= 1 }

    // MARK: - 配置与状态查询

    nonisolated func keepCount(for item: FollowItem) -> Int {
        min(99, max(0, item.keepUnwatched ?? 0))
    }

    func isUnwatched(_ video: VideoItem, item: FollowItem) -> Bool {
        guard video.followItemID == item.id, let episode = video.followEpisode else { return false }
        if video.watchedAt != nil { return false }
        if (item.watchedEpisodes ?? []).contains(episode) { return false }
        if (item.manuallyRemovedEpisodes ?? []).contains(episode) { return false }
        return true
    }

    func unwatchedItems(for item: FollowItem) -> [VideoItem] {
        (currentLibrary?.items ?? []).filter { isUnwatched($0, item: item) }
    }

    /// 该追更管理的库内条目（包含保留的已看完占位）
    func managedItems(for item: FollowItem) -> [VideoItem] {
        (currentLibrary?.items ?? []).filter { $0.followItemID == item.id }
    }

    /// 库内尚未纳入追更管理、但按标题可匹配该剧的条目（首次开启窗口时展示/接管）
    func matchingExistingItems(for item: FollowItem) -> [VideoItem] {
        guard let library = currentLibrary else { return [] }
        let targetKey = seriesKey(item.seriesTitle)
        guard !targetKey.isEmpty else { return [] }
        return library.items.filter { video in
            guard video.followItemID == nil else { return false }
            let parsed = EpisodeIndex.parse(video.title)
            guard parsed.episode != nil else { return false }
            let key = seriesKey(parsed.key.isEmpty ? video.title : parsed.key)
            return !key.isEmpty && (key == targetKey || key.contains(targetKey) || targetKey.contains(key))
        }
    }

    private func seriesKey(_ text: String) -> String {
        let parsed = EpisodeIndex.parse(text)
        let base = parsed.key.isEmpty ? text : parsed.key
        return normalizeKey(base)
    }

    private func normalizeKey(_ text: String) -> String {
        EpisodeIndex.normalize(text)
            .replacingOccurrences(of: "第", with: "")
            .replacingOccurrences(of: "季", with: "")
    }

    // MARK: - 配置窗口

    func setKeepUnwatched(itemID: UUID, count: Int) {
        guard let item = FollowStore.shared.items.first(where: { $0.id == itemID }) else { return }
        let clamped = min(99, max(0, count))
        FollowStore.shared.setKeepUnwatched(id: itemID, count: clamped > 0 ? clamped : nil)
        guard clamped > 0 else {
            FollowStore.shared.setPendingAutoEpisodes(id: itemID, episodes: [])
            bump()
            return
        }
        if !item.autoDownload {
            FollowStore.shared.update(id: itemID) { $0.autoDownload = true }
        }
        adoptExistingItems(for: item, keep: clamped)
        reconcile(itemID: itemID, reason: "设置保留未看完 \(clamped) 集")
        if needsLinkRefresh(itemID: itemID) {
            FollowScheduler.shared.refreshForWindow(itemID: itemID)
        }
        bump()
    }

    /// 把库内已有该剧条目纳入追更管理（仅写来源与集号，不删除、不下载）
    private func adoptExistingItems(for item: FollowItem, keep: Int) {
        guard keep > 0, let library = currentLibrary else { return }
        let matches = matchingExistingItems(for: item)
        guard !matches.isEmpty else { return }
        var adopted = 0
        for video in matches {
            guard let episode = EpisodeIndex.parse(video.title).episode else { continue }
            library.attachFollowOrigin(id: video.id, followItemID: item.id, episode: episode)
            adopted += 1
        }
        if adopted > 0 {
            DiagnosticsLog.write("[追更] 《" + item.seriesTitle + "》纳入已有条目 " + String(adopted) + " 集")
        }
    }

    // MARK: - 窗口计算

    private func progressAnchor(for item: FollowItem, managed: [VideoItem], keep: Int, latest: Int) -> Int {
        if let maxWatched = (item.watchedEpisodes ?? []).max() { return maxWatched }
        if let minOwned = managed.compactMap({ $0.followEpisode }).min() { return max(0, minOwned - 1) }
        return max(0, latest - keep)
    }

    private func targetEpisodes(for item: FollowItem, managed: [VideoItem], keep: Int, latest: Int) -> [Int] {
        guard keep > 0 else { return [] }
        let anchor = progressAnchor(for: item, managed: managed, keep: keep, latest: latest)
        let start = anchor + 1
        let end = min(latest, anchor + keep)
        guard start <= end else { return [] }
        return Array(start...end)
    }

    private func linkedEpisodeMap(for item: FollowItem, fresh: [Int: String]? = nil) -> [Int: String] {
        var result: [Int: String] = [:]
        if let media = item.mediaMap {
            for (episode, link) in media where !link.isEmpty && !item.isMediaStale(episode) {
                result[episode] = link
            }
        }
        if let fresh {
            for (episode, link) in fresh where !link.isEmpty {
                result[episode] = link
            }
        }
        return result
    }

    // MARK: - 对账 / 补下

    /// 根据当前未看完库存与目标窗口补下（下载完成、追更检查、看完删除后调用）
    func reconcile(itemID: UUID,
                   freshLinks: [Int: String]? = nil,
                   latestOverride: Int? = nil,
                   newRange: [Int] = [],
                   reason: String = "") {
        guard let library = currentLibrary,
              let item = FollowStore.shared.items.first(where: { $0.id == itemID }) else { return }
        let keep = keepCount(for: item)
        guard keep > 0 else { return }

        let managed = library.items.filter { $0.followItemID == item.id }
        let unwatched = managed.filter { isUnwatched($0, item: item) }
        let ownedEps = Set(unwatched.compactMap { $0.followEpisode })
        let watchedEps = Set(item.watchedEpisodes ?? [])
        let removedEps = Set(item.manuallyRemovedEpisodes ?? [])
        let latest = max(latestOverride ?? 0,
                         item.latestEpisode,
                         item.seenEdge,
                         managed.compactMap { $0.followEpisode }.max() ?? 0)
        let links = linkedEpisodeMap(for: item, fresh: freshLinks)
        let target = targetEpisodes(for: item, managed: managed, keep: keep, latest: latest)

        let need = max(0, keep - ownedEps.count)
        let budget = min(need, 5)
        var queued: [Int] = []
        for episode in target {
            guard queued.count < budget else { break }
            guard !ownedEps.contains(episode),
                  !watchedEps.contains(episode),
                  !removedEps.contains(episode) else { continue }
            guard let link = links[episode], let url = URL(string: link),
                  !DownloadManager.shared.hasTask(followItemID: item.id, episode: episode) else { continue }
            DownloadManager.shared.start(url: url,
                                         title: item.seriesTitle + " 第" + String(episode) + "集",
                                         origin: DownloadOrigin(followItemID: item.id, episode: episode))
            FollowStore.shared.markEpisodeHandled(id: item.id, episode: episode)
            queued.append(episode)
            DiagnosticsLog.write("[追更] 保留窗口补下 第" + String(episode) + "集（" + reason + "）")
        }

        // 挂起待下载：目标窗口缺失 + 本次新增但暂未下载的集
        let current = FollowStore.shared.items.first(where: { $0.id == itemID }) ?? item
        var candidates = Set(target)
        candidates.formUnion(item.pendingAutoEpisodes ?? [])
        candidates.formUnion(newRange)
        candidates.formUnion(current.pendingNewEpisodes ?? [])
        let anchor = progressAnchor(for: item, managed: managed, keep: keep, latest: latest)
        let pending = candidates.filter { episode in
            guard episode > anchor, episode <= latest else { return false }
            if ownedEps.contains(episode) || watchedEps.contains(episode) || removedEps.contains(episode) {
                return false
            }
            if DownloadManager.shared.hasTask(followItemID: item.id, episode: episode) { return false }
            return true
        }
        FollowStore.shared.setPendingAutoEpisodes(id: item.id, episodes: Array(pending))
        bump()
    }

    private func needsLinkRefresh(itemID: UUID) -> Bool {
        guard let library = currentLibrary,
              let item = FollowStore.shared.items.first(where: { $0.id == itemID }) else { return false }
        let keep = keepCount(for: item)
        guard keep > 0 else { return false }
        let managed = library.items.filter { $0.followItemID == item.id }
        let unwatched = managed.filter { isUnwatched($0, item: item) }
        let owned = Set(unwatched.compactMap { $0.followEpisode })
        let watched = Set(item.watchedEpisodes ?? [])
        let removed = Set(item.manuallyRemovedEpisodes ?? [])
        let latest = max(item.latestEpisode, item.seenEdge,
                         managed.compactMap { $0.followEpisode }.max() ?? 0)
        guard keep - owned.count > 0 else { return false }
        let target = targetEpisodes(for: item, managed: managed, keep: keep, latest: latest)
        let links = linkedEpisodeMap(for: item)
        let missing = target.filter { episode in
            !owned.contains(episode)
                && !watched.contains(episode)
                && !removed.contains(episode)
                && !DownloadManager.shared.hasTask(followItemID: item.id, episode: episode)
        }
        return !missing.isEmpty && missing.contains { links[$0] == nil }
    }

    // MARK: - 下载完成回调

    func handleDownloadCompleted(item: VideoItem, origin: DownloadOrigin) {
        if let episode = item.followEpisode {
            FollowStore.shared.markEpisodeHandled(id: origin.followItemID, episode: episode)
            FollowStore.shared.removePendingAutoEpisode(id: origin.followItemID, episode: episode)
        }
        // 新集已入库：只有此时才按库内总数超额清理已看完占位（下载成功后才替换旧集）
        enqueueWatchedExcess(for: origin.followItemID)
        processPendingDeletions()
        reconcile(itemID: origin.followItemID, reason: "新集下载完成")
        bump()
    }

    // MARK: - 看完判定与安全删除

    func handleEpisodeWatched(videoID: UUID) {
        guard let library = currentLibrary,
              let video = library.items.first(where: { $0.id == videoID }),
              let followID = video.followItemID,
              let episode = video.followEpisode,
              let item = FollowStore.shared.items.first(where: { $0.id == followID }),
              keepCount(for: item) > 0 else { return }

        let newly = FollowStore.shared.markEpisodeWatched(id: followID, episode: episode)
        if video.watchedAt == nil { library.markWatched(id: videoID) }
        if newly {
            DiagnosticsLog.write("[追更] 《" + item.seriesTitle + "》已看完 第" + String(episode) + "集")
        }
        // 已看完先保留为占位，不立即删除；有新集下载成功入库后才按超额替换清理
        reconcile(itemID: followID, reason: "看完第" + String(episode) + "集")
        if needsLinkRefresh(itemID: followID) {
            FollowScheduler.shared.refreshForWindow(itemID: followID)
        }
        bump()
    }

    /// 仅当库内该追更条目总数超过 N 时，挑选最早的已看完占位加入删除队列（未看完永不删除）
    private func enqueueWatchedExcess(for itemID: UUID) {
        guard let library = currentLibrary,
              let item = FollowStore.shared.items.first(where: { $0.id == itemID }) else { return }
        let keep = keepCount(for: item)
        guard keep > 0 else {
            pendingTrimFollowIDs.remove(itemID)
            return
        }
        let managed = library.items.filter { $0.followItemID == item.id }
        let excess = managed.count - keep
        guard excess > 0 else {
            pendingTrimFollowIDs.remove(itemID)
            return
        }
        let playing = Set([PlaybackStore.shared.currentVideo?.id,
                           PlaybackStore.shared.countdownNext?.id].compactMap { $0 })
        let editing = Set(SegmentEditStore.shared.clips.map { $0.sourceID })
        let watchedSet = Set(item.watchedEpisodes ?? [])
        let watchedManaged = managed.filter { video in
            guard let episode = video.followEpisode else { return false }
            return video.watchedAt != nil || watchedSet.contains(episode)
        }
        let candidates = watchedManaged.filter { video in
            !playing.contains(video.id) && !editing.contains(video.id)
        }.sorted { lhs, rhs in
            let le = lhs.followEpisode ?? 0
            let re = rhs.followEpisode ?? 0
            if le != re { return le < re }
            return lhs.createdAt < rhs.createdAt
        }
        var selected = 0
        for video in candidates {
            guard selected < excess else { break }
            if !pendingDeletionIDs.contains(video.id) {
                pendingDeletionIDs.append(video.id)
            }
            selected += 1
        }
        let protectedWatched = watchedManaged.count - candidates.count
        if selected < excess && protectedWatched > 0 {
            pendingTrimFollowIDs.insert(itemID)
        } else {
            pendingTrimFollowIDs.remove(itemID)
        }
    }

    /// 处理延迟删除队列（跳过正在播放 / 倒计时下一集 / 剪辑清单引用的条目）
    /// 仅删除由“新集入库后超额清理”加入的已看完占位；受保护条目保留待后续重试
    func processPendingDeletions() {
        guard let library = currentLibrary else { return }
        var changed = false
        for pass in 0..<2 {
            let playing = Set([PlaybackStore.shared.currentVideo?.id,
                               PlaybackStore.shared.countdownNext?.id].compactMap { $0 })
            let editing = Set(SegmentEditStore.shared.clips.map { $0.sourceID })
            var keepPending: [UUID] = []
            var deletable: Set<UUID> = []
            for id in pendingDeletionIDs {
                guard let video = library.items.first(where: { $0.id == id }) else { continue }
                if playing.contains(id) || editing.contains(id) {
                    keepPending.append(id)
                    continue
                }
                let watchedByFollow: Bool = {
                    guard let followID = video.followItemID, let episode = video.followEpisode,
                          let item = FollowStore.shared.items.first(where: { $0.id == followID }) else { return false }
                    return (item.watchedEpisodes ?? []).contains(episode)
                }()
                guard video.watchedAt != nil || watchedByFollow else { continue }
                if video.watchedAt == nil { library.markWatched(id: id) }
                deletable.insert(id)
            }
            pendingDeletionIDs = keepPending
            if !deletable.isEmpty {
                let titles = library.items.filter { deletable.contains($0.id) }.map { $0.title }
                library.remove(ids: deletable)
                DiagnosticsLog.write("[追更] 新集替换清理已看完占位 " + String(deletable.count) + " 集："
                                     + titles.joined(separator: "、"))
                changed = true
            }
            if pass == 0, !pendingTrimFollowIDs.isEmpty {
                let trimIDs = pendingTrimFollowIDs
                pendingTrimFollowIDs.removeAll()
                for id in trimIDs { enqueueWatchedExcess(for: id) }
                if pendingDeletionIDs.isEmpty { break }
                continue
            }
            break
        }
        if changed { bump() }
    }

    /// App 启动后的对账：只处理库内总数超过 N 的已看完占位，不再因“已看完”直接删除
    func startupReconcile() {
        guard currentLibrary != nil else { return }
        guard !didStartupReconcile else { return }
        didStartupReconcile = true
        for item in FollowStore.shared.items where item.enabled && keepCount(for: item) > 0 {
            enqueueWatchedExcess(for: item.id)
            reconcile(itemID: item.id, reason: "启动对账")
        }
        processPendingDeletions()
        bump()
    }
}
