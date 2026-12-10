import Foundation
import SwiftUI

/// 追更检查调度（前台）
@MainActor
final class FollowScheduler {
    static let shared = FollowScheduler()

    /// 发现新集且订阅开了"自动下载"时回调（由 ContentView 注入）
    var onAutoDownload: ((FollowItem, Int, String) -> Void)?

    private var running = false
    private var lastLaunchCheck: Date?

    /// App 启动/回前台：节流 10 分钟，只检查"到期"的订阅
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

    private func checkOne(_ item: FollowItem) async {
        let result = await FollowScout.check(item)
        guard result.ok else {
            FollowStore.shared.markFailure(id: item.id)
            return
        }
        let before = item.latestEpisode
        FollowStore.shared.apply(latest: result.latest, url: result.url, map: result.episodeMap, id: item.id)
        let auto = item.autoDownload || FeatureFlags.followAutoDownloadEnabled
        if result.latest > before, auto, let text = result.url, let url = URL(string: text) {
            DownloadManager.shared.start(url: url,
                                         title: item.seriesTitle + " 第" + String(result.latest) + "集")
            DiagnosticsLog.write("[追更] 自动下载 第 " + String(result.latest) + " 集")
            onAutoDownload?(item, result.latest, text)
        }
    }
}
