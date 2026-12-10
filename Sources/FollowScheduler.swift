import Foundation
import SwiftUI

/// 追更检查调度（前台）
@MainActor
final class FollowScheduler {
    static let shared = FollowScheduler()

    /// 由 App 注入，用于判断"库内已拥有到第几集"
    weak var library: VideoLibrary?

    /// 发现新集且订阅开了"自动下载"时回调（由界面注入，可空）
    var onAutoDownload: ((FollowItem, Int, String) -> Void)?

    private var running = false
    private var lastLaunchCheck: Date?

    func checkOnLaunch() {
        guard FeatureFlags.followEnabled else { return }
        if let last = lastLaunchCheck, Date().timeIntervalSince(last) < 600 { return }
        lastLaunchCheck = Date()
        Task { await checkAll(force: false) }
    }

    func checkAll(force: Bool = true) async {
        guard FeatureFlags.followEnabled, !running else { return }
        running = true
        defer { running = false }

        let items = FollowStore.shared.items.filter { $0.enabled && isDue($0, force: force) }
        guard !items.isEmpty else { return }
        DiagnosticsLog.write("[追更] 检查 " + String(items.count) + " 条")

        var index = 0
        while index < items.count {
            let batch = Array(items[index..<min(index + 2, items.count)])
            await withTaskGroup(of: Void.self) { group in
                for item in batch {
                    group.addTask { @MainActor in
                        await self.checkOne(item)
                    }
                }
            }
            index += 2
            if index < items.count {
                try? await Task.sleep(nanoseconds: UInt64(Double.random(in: 1.0...2.0) * 1_000_000_000))
            }
        }
    }

    private func isDue(_ item: FollowItem, force: Bool) -> Bool {
        if force { return true }
        guard let last = item.lastCheckedAt else { return true }
        let base: TimeInterval = item.failureCount >= 3 ? 6 * 3600 : 30 * 60
        return Date().timeIntervalSince(last) >= base
    }

    // MARK: - 单条检查

    private func checkOne(_ item: FollowItem) async {
        let result = await FollowScout.check(item)
        guard result.ok else {
            let reason = result.failure?.rawValue
            FollowStore.shared.markFailure(id: item.id, reason: reason)
            if let reason {
                DiagnosticsLog.write("[追更] 《" + item.seriesTitle + "》检查失败：" + reason)
            }
            return
        }
        FollowStore.shared.update(id: item.id) { $0.lastFailureReason = nil }

        let pageLatest = result.latest
        let seen = item.seenEdge
        let newRange = pageLatest > seen ? Array((seen + 1)...pageLatest) : []

        // 地址变更（同集号不同地址）
        var changed: [Int] = []
        for (episode, link) in result.episodeMap {
            if let old = item.knownEpisodes[episode], old != link, episode <= min(pageLatest, seen) {
                changed.append(episode)
            }
        }
        changed.sort()

        FollowStore.shared.apply(pageLatest: pageLatest,
                                 newRange: newRange,
                                 urlChanged: changed,
                                 map: result.episodeMap,
                                 id: item.id)

        // 自动下载：仅本次新增集，跳过库内已拥有，单次最多 5 集
        guard item.autoDownload || FeatureFlags.followAutoDownloadEnabled else { return }
        let owned = ownedEpisodes(seriesTitle: item.seriesTitle)
        var queue: [(Int, String)] = []
        for episode in newRange {
            guard episode > (owned.max() ?? 0),
                  let link = result.episodeMap[episode] ?? item.knownEpisodes[episode] else { continue }
            queue.append((episode, link))
        }
        let limited = queue.prefix(5)
        for (episode, link) in limited {
            if let url = URL(string: link) {
                DownloadManager.shared.start(url: url,
                                             title: item.seriesTitle + " 第" + String(episode) + "集")
                FollowStore.shared.markEpisodeHandled(id: item.id, episode: episode)
                DiagnosticsLog.write("[追更] 自动下载 第 " + String(episode) + " 集")
                onAutoDownload?(item, episode, link)
            }
        }
        if queue.count > limited.count {
            DiagnosticsLog.write("[追更] 本次新增 " + String(queue.count)
                                 + " 集，已自动下载 5 集，其余请手动确认")
        }
    }

    // MARK: - 库内已有集

    /// 库里该系列已有的集号集合（按 EpisodeIndex 归一化剧名匹配）
    func ownedEpisodes(seriesTitle: String) -> Set<Int> {
        guard let library else { return [] }
        let target = EpisodeIndex.parse(seriesTitle)
        let targetKey = normalize(target.key.isEmpty ? seriesTitle : target.key)
        var result: Set<Int> = []
        for item in library.items {
            let parsed = EpisodeIndex.parse(item.title)
            guard let episode = parsed.episode else { continue }
            let key = normalize(parsed.key.isEmpty ? item.title : parsed.key)
            if key == targetKey || key.contains(targetKey) || targetKey.contains(key) {
                result.insert(episode)
            }
        }
        return result
    }

    /// 库内已拥有的最大集号（没有则为 0）
    func maxOwnedEpisode(seriesTitle: String) -> Int {
        ownedEpisodes(seriesTitle: seriesTitle).max() ?? 0
    }

    /// 列表用：库内最大集号 + 1 … 页面最新集
    func availableEpisodes(for item: FollowItem) -> [(episode: Int, url: String?)] {
        let ownedMax = maxOwnedEpisode(seriesTitle: item.seriesTitle)
        let latest = max(item.latestEpisode, item.seenEdge)
        guard latest > ownedMax else { return [] }
        return (ownedMax + 1...latest).map { ($0, item.knownEpisodes[$0]) }
    }

    /// 补下缺失集用：1 … 页面最新集 逐集状态
    func episodeRows(for item: FollowItem) -> [(episode: Int, url: String?, owned: Bool)] {
        let owned = ownedEpisodes(seriesTitle: item.seriesTitle)
        let latest = max(item.latestEpisode, item.seenEdge)
        return item.knownEpisodes.keys
            .filter { $0 <= latest }
            .sorted()
            .map { ($0, item.knownEpisodes[$0], owned.contains($0)) }
    }

    private func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
            .replacingOccurrences(of: "第", with: "")
            .replacingOccurrences(of: "季", with: "")
    }
}
