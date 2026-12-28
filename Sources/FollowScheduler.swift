import Foundation
import SwiftUI

/// 追更检查调度（前台）
@MainActor
final class FollowScheduler: ObservableObject {
    static let shared = FollowScheduler()

    static let fallbackCountKey = "follow.fallbackCount"
    static let fallbackTimeoutKey = "follow.fallbackTimeout"

    /// 由 App 注入，用于判断"库内已拥有到第几集"
    weak var library: VideoLibrary?

    @Published private(set) var progressText: String?

    var onAutoDownload: ((FollowItem, Int, String) -> Void)?

    private var running = false
    private var lastLaunchCheck: Date?
    private var launchTask: Task<Void, Never>?
    private var windowRefreshing: Set<UUID> = []

    private var fallbackLimit: Int {
        min(6, max(1, (UserDefaults.standard.object(forKey: Self.fallbackCountKey) as? Int) ?? 2))
    }

    private var fallbackTimeout: TimeInterval {
        let value = (UserDefaults.standard.object(forKey: Self.fallbackTimeoutKey) as? Int) ?? 60
        return TimeInterval(min(180, max(30, value)))
    }

    func checkOnLaunch() {
        guard FeatureFlags.followEnabled else { return }
        if let last = lastLaunchCheck, Date().timeIntervalSince(last) < 600 { return }
        lastLaunchCheck = Date()
        launchTask?.cancel()
        launchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            DiagnosticsLog.write("[追更] 延迟启动 30s 后开始检查")
            await self.checkAll(force: false)
        }
    }

    func checkAll(force: Bool = true) async {
        guard FeatureFlags.followEnabled, !running else { return }
        running = true
        defer {
            running = false
            progressText = nil
        }

        let items = FollowStore.shared.items.filter { $0.enabled && isDue($0, force: force) }
        guard !items.isEmpty else { return }

        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let limit = lowPower ? 0 : fallbackLimit
        let allowed = fallbackCandidates(from: items, limit: limit)
        let timeout = fallbackTimeout

        DiagnosticsLog.write("[追更] 检查 " + String(items.count) + " 条"
                             + (lowPower ? "（低电量：跳过兜底）"
                                         : "（本轮兜底 \(allowed.count)/\(limit) 条，超时 \(Int(timeout))s）"))

        var done = 0
        var index = 0
        while index < items.count {
            let batch = Array(items[index..<min(index + 2, items.count)])
            await withTaskGroup(of: Void.self) { group in
                for item in batch {
                    let allow = allowed.contains(item.id)
                    group.addTask { @MainActor in
                        await self.checkOne(item, force: force, allowFallback: allow, timeout: timeout)
                    }
                }
            }
            done += batch.count
            index += 2
            if force {
                progressText = "检查中 " + String(done) + "/" + String(items.count)
            }
            if index < items.count {
                try? await Task.sleep(nanoseconds: UInt64(Double.random(in: 1.0...2.0) * 1_000_000_000))
            }
        }

        if force { progressText = nil }
    }

    /// 挑本轮有兜底名额的条目：待兜底优先 → CF 失败优先 → 最久没轮到者优先
    private func fallbackCandidates(from items: [FollowItem], limit: Int) -> Set<UUID> {
        guard limit > 0 else { return [] }
        let sorted = items.sorted { a, b in
            let ap = (a.pendingFallback == true) ? 0 : 1
            let bp = (b.pendingFallback == true) ? 0 : 1
            if ap != bp { return ap < bp }

            let ac = (a.lastFailureReason == FollowScout.Failure.challenged.rawValue) ? 0 : 1
            let bc = (b.lastFailureReason == FollowScout.Failure.challenged.rawValue) ? 0 : 1
            if ac != bc { return ac < bc }

            let ad = a.lastFallbackAt ?? .distantPast
            let bd = b.lastFallbackAt ?? .distantPast
            return ad < bd
        }
        return Set(sorted.prefix(limit).map { $0.id })
    }

    private func isDue(_ item: FollowItem, force: Bool) -> Bool {
        if force { return true }
        if item.pendingFallback == true { return true }
        guard let last = item.lastCheckedAt else { return true }
        let base: TimeInterval = item.failureCount >= 3 ? 6 * 3600 : 30 * 60
        return Date().timeIntervalSince(last) >= base
    }

    /// 看完删集后为保留窗口触发单条快速检查（不占浏览器兜底名额）
    func refreshForWindow(itemID: UUID) {
        guard FeatureFlags.followEnabled, !windowRefreshing.contains(itemID) else { return }
        guard let item = FollowStore.shared.items.first(where: { $0.id == itemID }), item.enabled else { return }
        windowRefreshing.insert(itemID)
        Task { @MainActor in
            defer { self.windowRefreshing.remove(itemID) }
            await self.checkOne(item, force: false, allowFallback: false,
                                timeout: self.fallbackTimeout, recordFailure: false)
        }
    }

    // MARK: - 单条检查

    private func checkOne(_ item: FollowItem, force: Bool, allowFallback: Bool,
                          timeout: TimeInterval, recordFailure: Bool = true) async {
        if force {
            progressText = allowFallback ? ("验证中：" + item.seriesTitle) : ("检查中：" + item.seriesTitle)
        }
        let result = await FollowScout.check(item, allowFallback: allowFallback, timeout: timeout)
        guard result.ok else {
            let reason = result.failure
            let challengeLike = (reason == .challenged || reason == .rejected)
            if challengeLike, !allowFallback {
                if recordFailure {
                    // 名额不足：不算失败，保持待兜底，下一轮优先
                    FollowStore.shared.markPendingFallback(id: item.id, reason: reason?.rawValue)
                    DiagnosticsLog.write("[追更] 《" + item.seriesTitle + "》待兜底（本轮名额已用完，顺延下一轮）")
                } else {
                    DiagnosticsLog.write("[追更] 保留窗口刷新遇验证拦截，等待下次检查")
                }
                return
            }
            if recordFailure {
                FollowStore.shared.markFailure(id: item.id, reason: reason?.rawValue)
                if let reason {
                    DiagnosticsLog.write("[追更] 《" + item.seriesTitle + "》检查失败：" + reason.rawValue)
                }
            } else {
                DiagnosticsLog.write("[追更] 保留窗口刷新失败（不计失败次数）："
                                     + (reason?.rawValue ?? "未知"))
            }
            return
        }

        if allowFallback {
            FollowStore.shared.markFallbackAttempt(id: item.id)
        }

        if !result.cookies.isEmpty {
            FollowStore.shared.update(id: item.id) { stored in
                stored.cookies = result.cookies
                if let ua = result.userAgent, !ua.isEmpty { stored.userAgent = ua }
                stored.lastFailureReason = nil
                stored.pendingFallback = false
            }
        } else {
            FollowStore.shared.update(id: item.id) {
                $0.lastFailureReason = nil
                $0.pendingFallback = false
            }
        }

        // 封面缺失时顺手补一次
        if item.coverFile == nil, let poster = item.coverURL {
            let id = item.id
            let referer = item.pageURL
            let ua = item.userAgent
            let cookies = item.cookies
            Task {
                if let file = await FollowCoverStore.fetchAndStore(url: poster,
                                                                   referer: referer,
                                                                   userAgent: ua,
                                                                   cookies: cookies,
                                                                   id: id) {
                    FollowStore.shared.update(id: id) { $0.coverFile = file }
                }
            }
        }

        let pageLatest = result.latest
        let seen = item.seenEdge
        let newRange = pageLatest > seen ? Array((seen + 1)...pageLatest) : []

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
                                 pageMap: result.episodePages,
                                 completion: result.completion,
                                 id: item.id)

        // 保留未看完窗口：按观看进度后的接下来 N 集补下；满额时只挂起待下载
        let updated = FollowStore.shared.items.first(where: { $0.id == item.id }) ?? item
        if FollowWindowManager.shared.keepCount(for: updated) > 0 {
            FollowWindowManager.shared.reconcile(itemID: item.id,
                                                 freshLinks: result.episodeMap,
                                                 latestOverride: pageLatest,
                                                 newRange: newRange,
                                                 reason: "追更检查")
            return
        }

        guard item.autoDownload || FeatureFlags.followAutoDownloadEnabled else { return }
        let owned = ownedEpisodes(seriesTitle: item.seriesTitle)
        var queue: [(Int, String)] = []
        for episode in newRange {
            guard episode > (owned.max() ?? 0),
                  let link = result.episodeMap[episode] else { continue }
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

    func maxOwnedEpisode(seriesTitle: String) -> Int {
        ownedEpisodes(seriesTitle: seriesTitle).max() ?? 0
    }

    func availableEpisodes(for item: FollowItem) -> [(episode: Int, media: String?, page: String?)] {
        let ownedMax = maxOwnedEpisode(seriesTitle: item.seriesTitle)
        let latest = max(item.latestEpisode, item.seenEdge)
        guard latest > ownedMax else { return [] }
        return (ownedMax + 1...latest).map {
            ($0, item.mediaURL($0), item.pageURL($0))
        }
    }

    func episodeRows(for item: FollowItem) -> [(episode: Int, media: String?, page: String?, owned: Bool)] {
        let owned = ownedEpisodes(seriesTitle: item.seriesTitle)
        let knownMax = max(item.knownEpisodes.keys.max() ?? 0,
                           item.mediaMap?.keys.max() ?? 0,
                           item.episodePageMap?.keys.max() ?? 0)
        let latest = max(item.latestEpisode, item.seenEdge, knownMax)
        guard latest >= 1 else { return [] }
        // 以 1...latest 作为完整集号框架，避免只列出添加追更时解析到的 knownEpisodes 旧快照
        return (1...latest).map { episode in
            (episode, item.mediaURL(episode), item.pageURL(episode), owned.contains(episode))
        }
    }

    private func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
            .replacingOccurrences(of: "第", with: "")
            .replacingOccurrences(of: "季", with: "")
    }
}
