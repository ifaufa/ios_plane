import Foundation
import SwiftUI
import UIKit

/// libtorrent 的 Swift 包装：任务管理、所选文件、持久化/恢复、断点续传
@MainActor
final class BtEngine: ObservableObject {
    static let shared = BtEngine()

    struct FileInfo: Identifiable {
        let id: Int
        let path: String
        let size: Int64
        var offset: Int64 = 0
    }

    struct TaskState: Identifiable {
        let id: String
        var magnet: String
        var name: String = ""
        var hasMetadata: Bool = false
        var state: Int = 0
        var total: Int64 = 0
        var downloaded: Int64 = 0
        var peers: Int = 0
        var connectedPeers: Int = 0
        var seedPeers: Int = 0
        var unchokedPeers: Int = 0
        var connectingPeers: Int = 0
        var handshakingPeers: Int = 0
        var rate: Int64 = 0
        var error: String = ""
        var files: [FileInfo] = []
        var selected: Set<Int> = []
        var completed: Bool = false
        var selectionApplied: Bool = false
        var paused: Bool = false
        var addedAt: Date = Date()
        var lastPlayedAt: Date?
        var hint: String = ""
    }

    @Published var tasks: [TaskState] = []
    private var started = false
    private var pauseIntentUntil: [String: Date] = [:]
    private var progressTrack: [String: (downloaded: Int64, state: Int, at: Date)] = [:]
    private var metadataWaitSince: [String: Date] = [:]
    private var lastErrorLogged: [String: String] = [:]

    private init() {}

    func ensureStarted() {
        guard !started else { return }
        started = true
        NSSetUncaughtExceptionHandler(btUncaughtExceptionHandler)
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BtCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        BtBridge.onLog = { message in
            DiagnosticsLog.write(message)
        }
        BtBridge.onMetadata = { [weak self] taskId, name, files in
            let rows = files.compactMap { $0 as? [String: Any] }
            Task { @MainActor in
                self?.applyMetadata(taskId: taskId, name: name, rows: rows)
            }
        }
        BtBridge.onStatus = { [weak self] taskId, status in
            let dict = status as? [String: Any] ?? [:]
            Task { @MainActor in
                self?.applyStatus(taskId: taskId, status: dict)
            }
        }

        // 先加载持久化的任务记录（恢复列表 + 布局）
        let records = BtTaskStore.shared.records
        tasks = records.map { record in
            var t = TaskState(id: record.id, magnet: record.magnet)
            t.name = record.name
            t.hasMetadata = record.hasMetadata
            t.selected = Set(record.selected)
            t.completed = record.completed
            t.addedAt = record.addedAt
            t.lastPlayedAt = record.lastPlayedAt
            t.paused = record.paused ?? false
            t.files = record.files.map { FileInfo(id: $0.index, path: $0.path, size: $0.size, offset: $0.offset) }
            if record.pieceLength > 0, !record.files.isEmpty {
                let layoutFiles = record.files.map {
                    BtLayout.File(index: $0.index, path: $0.path, size: $0.size, offset: $0.offset)
                }
                BtLayoutStore.shared.set(taskId: record.id,
                                         layout: BtLayout(pieceLength: record.pieceLength, files: layoutFiles))
            }
            if record.completed, record.files.count > 0 {
                t.state = 4
                let fileList = t.files
                let sel = t.selected
                let selectedSum = fileList.filter { sel.contains($0.id) }.reduce(0) { $0 + $1.size }
                let totalSum = fileList.reduce(0) { $0 + $1.size }
                t.total = selectedSum > 0 ? selectedSum : totalSum
                t.downloaded = t.total
            }
            return t
        }

        BtBridge.start(withSaveRoot: root.path)
        DiagnosticsLog.write("[BT] 引擎启动 saveRoot=" + root.path + " 恢复任务 " + String(records.count) + " 个")

        // 逐个恢复会话任务（优先 resume.dat，其次 magnet）；暂停状态一并恢复
        for record in records {
            if !record.hasMetadata {
                metadataWaitSince[record.id] = Date()
            }
            BtBridge.addRestoredTask(record.id, magnet: record.magnet, paused: record.paused ?? false)
        }

        CompletionFeedback.requestAuthorizationIfNeeded()

        DispatchQueue.main.async { [weak self] in
            self?.enforceCacheLimit()
        }

        // 退后台前保存 resume 与任务记录，并暂停下载；回前台恢复
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.saveBeforeBackground()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.resumeAfterForeground()
            }
        }
    }

    private func saveBeforeBackground() {
        BtTaskStore.shared.persist()
        for task in tasks where !task.completed {
            BtBridge.requestSaveResume(task.id)
        }
        BtBridge.pauseAllForBackground()
        DiagnosticsLog.write("[BT] 退后台：保存任务记录并请求 resume，暂停后台下载")
    }

    private func resumeAfterForeground() {
        BtBridge.resumeAllFromBackground()
        DiagnosticsLog.write("[BT] 回前台：恢复后台暂停的任务")
    }

    // MARK: - 添加 / 删除

    @discardableResult
    func add(magnet: String) -> String? {
        var text = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("magnet:") else { return nil }
        guard (UserDefaults.standard.object(forKey: "bt.enabled") as? Bool) ?? true else {
            DiagnosticsLog.write("[BT] 磁力下载已在设置中关闭，拒绝新增任务")
            return nil
        }
        ensureStarted()
        // 纯 btih 磁力（没有 tr=）自动补公共 tracker，避免完全依赖 DHT；
        // 实验开关：始终追加公共 tracker（即使磁力自带 tr=）
        let alwaysAddTrackers = (UserDefaults.standard.object(forKey: "bt.exp.alwaysAddTrackers") as? Bool) ?? false
        if !text.contains("tr=") || alwaysAddTrackers {
            let trackers = [
                "udp://tracker.opentrackr.org:1337/announce",
                "udp://open.stealth.si:80/announce",
                "udp://tracker.torrent.eu.org:451/announce"
            ]
            let lowerOriginal = text.lowercased()
            var addedTrackers = 0
            for tracker in trackers {
                let lowerTracker = tracker.lowercased()
                if lowerOriginal.contains(lowerTracker) { continue }
                guard let encoded = tracker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { continue }
                if lowerOriginal.contains(encoded.lowercased()) { continue }
                text += "&tr=" + encoded
                addedTrackers += 1
            }
            if addedTrackers > 0 {
                DiagnosticsLog.write("[BT] " + (alwaysAddTrackers ? "始终追加" : "磁力未带 tracker，已自动补")
                                     + " " + String(addedTrackers) + " 个公共 tracker")
            }
        }
        let id = UUID().uuidString
        let now = Date()
        var state = TaskState(id: id, magnet: text)
        state.addedAt = now
        tasks.insert(state, at: 0)
        metadataWaitSince[id] = now
        let record = BtTaskRecord(id: id, magnet: text, addedAt: now)
        BtTaskStore.shared.upsert(record)
        BtBridge.addMagnet(text, taskId: id)
        DiagnosticsLog.write("[BT] 添加磁力 " + String(text.prefix(80)))
        DispatchQueue.main.async { [weak self] in
            self?.enforceCacheLimit()
        }
        return id
    }

    func togglePause(id: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        let next = !tasks[idx].paused
        tasks[idx].paused = next
        tasks[idx].hint = ""
        pauseIntentUntil[id] = Date().addingTimeInterval(1.5)
        progressTrack[id] = (tasks[idx].downloaded, tasks[idx].state, Date())
        BtBridge.setPaused(id, paused: next)
        BtTaskStore.shared.update(id: id) { $0.paused = next }
        DiagnosticsLog.write("[BT] " + (next ? "暂停" : "继续") + "任务 " + id)
    }

    /// 无源/元数据卡住时的「重试」：强制重新通告 tracker 与 DHT，并重置等待计时
    func retryTask(id: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        BtBridge.retryTask(id)
        metadataWaitSince[id] = Date()
        progressTrack[id] = (tasks[idx].downloaded, tasks[idx].state, Date())
        tasks[idx].hint = ""
        DiagnosticsLog.write("[BT] 重试任务 " + id)
    }

    func markPlayed(taskId: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[idx].lastPlayedAt = Date()
        BtTaskStore.shared.update(id: taskId) { $0.lastPlayedAt = Date() }
    }

    // MARK: - 缓存上限

    static var cacheLimitBytes: Int64 {
        let gb = UserDefaults.standard.integer(forKey: "bt.cacheLimitGB")
        return Int64(gb > 0 ? gb : 5) * 1024 * 1024 * 1024
    }

    static var cacheLimitGB: Int {
        let gb = UserDefaults.standard.integer(forKey: "bt.cacheLimitGB")
        return gb > 0 ? gb : 5
    }

    private static func directorySize(_ dir: URL) -> Int64 {
        var total: Int64 = 0
        if let en = FileManager.default.enumerator(at: dir,
                                                   includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                                   options: []) {
            for case let url as URL in en {
                if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   values.isRegularFile == true {
                    total += Int64(values.fileSize ?? 0)
                }
            }
        }
        return total
    }

    /// 缓存超上限时：清理「已完成且最久未播放」的任务（正在播放/下载的绝不删）
    func enforceCacheLimit() {
        let root = BtLayoutStore.cacheRoot()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return }
        var sizes: [String: Int64] = [:]
        for url in entries {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDir { sizes[url.lastPathComponent] = Self.directorySize(url) }
        }
        var total = sizes.values.reduce(0, +)
        let limit = Self.cacheLimitBytes
        guard total > limit else { return }
        var candidates = tasks.filter { task in
            guard task.completed else { return false }
            if BtPlaybackCoordinator.shared.prep?.taskId == task.id { return false }
            return true
        }
        candidates.sort { a, b in
            let at = a.lastPlayedAt ?? a.addedAt
            let bt = b.lastPlayedAt ?? b.addedAt
            return at < bt
        }
        var cleaned = 0
        for task in candidates {
            if total <= limit { break }
            let size = sizes[task.id] ?? 0
            remove(id: task.id)
            total -= size
            cleaned += 1
            DiagnosticsLog.write("[BT] 缓存超限：清理已完成任务 " + task.name)
        }
        if cleaned > 0 {
            DiagnosticsLog.write("[BT] 缓存清理完成 共 \(cleaned) 个，当前约 \(Self.sizeText(total))")
        }
    }

    func remove(id: String) {
        BtPlaybackCoordinator.shared.cancelTask(taskId: id)
        BtBridge.removeTask(id)
        BtScheduler.shared.clear(taskId: id)
        BtLayoutStore.shared.remove(taskId: id)
        BtTaskStore.shared.remove(id: id)
        // 清理该任务缓存目录（避免孤儿文件占空间）
        let dir = BtLayoutStore.cacheRoot().appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        pauseIntentUntil.removeValue(forKey: id)
        progressTrack.removeValue(forKey: id)
        metadataWaitSince.removeValue(forKey: id)
        lastErrorLogged.removeValue(forKey: id)
        tasks.removeAll { $0.id == id }
        DiagnosticsLog.write("[BT] 移除任务 " + id)
    }

    // MARK: - 文件选择（只下所选文件）

    func isSelected(taskId: String, fileIndex: Int) -> Bool {
        tasks.first { $0.id == taskId }?.selected.contains(fileIndex) ?? false
    }

    func setSelected(taskId: String, fileIndex: Int, selected: Bool) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        if selected {
            tasks[idx].selected.insert(fileIndex)
        } else {
            tasks[idx].selected.remove(fileIndex)
        }
        tasks[idx].selectionApplied = false
        applySelectionIfNeeded(taskId: taskId)
        BtTaskStore.shared.update(id: taskId) { record in
            record.selected = Array(tasks[idx].selected).sorted()
        }
        if selected,
           let file = tasks[idx].files.first(where: { $0.id == fileIndex }),
           Self.isPlayable(file.path) {
            BtPlaybackCoordinator.shared.autoPrefetch(taskId: taskId,
                                                      fileIndex: fileIndex,
                                                      title: tasks[idx].name)
        }
        DiagnosticsLog.write("[BT] 选择文件 task=\(String(taskId.prefix(8))) file=\(fileIndex) selected=\(selected)")
    }

    /// 应用选择到 libtorrent（优先：默认选最大视频/最大文件），并按需自动预取
    private func applySelectionIfNeeded(taskId: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        guard tasks[idx].hasMetadata,
              BtLayoutStore.shared.layout(taskId: taskId) != nil,
              !tasks[idx].files.isEmpty else { return }
        if tasks[idx].selected.isEmpty {
            // 默认：最大的视频文件；没有视频则最大的文件
            let videos = tasks[idx].files.filter { Self.isPlayable($0.path) }
            let candidates = videos.isEmpty ? tasks[idx].files : videos
            if let best = candidates.max(by: { $0.size < $1.size }) {
                tasks[idx].selected = [best.id]
                let selectedList = Array(tasks[idx].selected).sorted()
                BtTaskStore.shared.update(id: taskId) { $0.selected = selectedList }
                DiagnosticsLog.write("[BT] 默认选文件 \(best.path)（\(Self.sizeText(best.size))）")
            }
        }
        if !tasks[idx].selectionApplied {
            let arr = tasks[idx].selected.sorted().map { NSNumber(value: $0) }
            BtBridge.setSelectedFiles(taskId, indexes: arr)
            tasks[idx].selectionApplied = true
        }
        // 自动预取：选中的 mp4 文件（让「播放」按钮尽快亮起）
        if let file = tasks[idx].files.first(where: { tasks[idx].selected.contains($0.id) && Self.isPlayable($0.path) }) {
            BtPlaybackCoordinator.shared.autoPrefetch(taskId: taskId,
                                                      fileIndex: file.id,
                                                      title: tasks[idx].name)
        }
    }

    // MARK: - 元数据 / 状态回调

    /// 从桥接读取文件布局（offset/pieceLength）并写入线程安全缓存 + 任务文件列表
    private func refreshLayout(taskId: String) {
        guard let dict = BtBridge.streamLayout(taskId) as? [String: Any],
              let pieceLength = (dict["pieceLength"] as? NSNumber)?.int64Value,
              pieceLength > 0,
              let rows = dict["files"] as? [[String: Any]] else { return }
        let layoutFiles: [BtLayout.File] = rows.compactMap { row in
            guard let index = row["index"] as? Int else { return nil }
            return BtLayout.File(index: index,
                                 path: row["path"] as? String ?? "",
                                 size: (row["size"] as? NSNumber)?.int64Value ?? 0,
                                 offset: (row["offset"] as? NSNumber)?.int64Value ?? 0)
        }
        guard !layoutFiles.isEmpty else { return }
        BtLayoutStore.shared.set(taskId: taskId,
                                 layout: BtLayout(pieceLength: pieceLength, files: layoutFiles))
        if let idx = tasks.firstIndex(where: { $0.id == taskId }) {
            tasks[idx].files = layoutFiles.map { FileInfo(id: $0.index, path: $0.path, size: $0.size, offset: $0.offset) }
            BtTaskStore.shared.update(id: taskId) { record in
                record.pieceLength = pieceLength
                record.files = layoutFiles.map {
                    BtFileRecord(index: $0.index, path: $0.path, size: $0.size, offset: $0.offset)
                }
                record.hasMetadata = true
                record.name = tasks[idx].name
            }
        }
        applySelectionIfNeeded(taskId: taskId)
        DiagnosticsLog.write("[BT] 布局就绪 分片=\(pieceLength) 文件=\(layoutFiles.count)")
    }

    private func applyMetadata(taskId: String, name: String, rows: [[String: Any]]) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        tasks[idx].name = name
        tasks[idx].hasMetadata = true
        tasks[idx].files = rows.compactMap { row in
            guard let index = row["index"] as? Int else { return nil }
            return FileInfo(id: index,
                            path: row["path"] as? String ?? "",
                            size: (row["size"] as? NSNumber)?.int64Value ?? 0)
        }
        BtTaskStore.shared.update(id: taskId) { record in
            record.name = name
            record.hasMetadata = true
        }
        refreshLayout(taskId: taskId)
        metadataWaitSince.removeValue(forKey: taskId)
        tasks[idx].hint = ""
        DiagnosticsLog.write("[BT] 元数据就绪 " + name + " 文件 " + String(tasks[idx].files.count) + " 个")
    }

    private func applyStatus(taskId: String, status: [String: Any]) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        // 错误信息（可能是只含 error 的部分回调）
        if let err = status["error"] as? String {
            if err.isEmpty {
                tasks[idx].error = ""
                lastErrorLogged.removeValue(forKey: taskId)
            } else {
                tasks[idx].error = err
                if lastErrorLogged[taskId] != err {
                    lastErrorLogged[taskId] = err
                    DiagnosticsLog.write("[BT] 错误 " + err)
                }
            }
        }
        // 只含 error 的部分状态：后面的字段不更新
        guard status["state"] != nil else { return }
        if let v = status["name"] as? String, !v.isEmpty { tasks[idx].name = v }
        if let v = status["hasMetadata"] as? Bool { tasks[idx].hasMetadata = v }
        if tasks[idx].hasMetadata, BtLayoutStore.shared.layout(taskId: taskId) == nil {
            refreshLayout(taskId: taskId)
        }
        if let v = status["state"] as? Int { tasks[idx].state = v }
        if let v = status["total"] as? NSNumber { tasks[idx].total = v.int64Value }
        if let v = status["downloaded"] as? NSNumber { tasks[idx].downloaded = v.int64Value }
        if let v = status["peers"] as? Int { tasks[idx].peers = v }
        if let v = status["connectedPeers"] as? Int { tasks[idx].connectedPeers = v }
        if let v = status["seedPeers"] as? Int { tasks[idx].seedPeers = v }
        if let v = status["unchokedPeers"] as? Int { tasks[idx].unchokedPeers = v }
        if let v = status["connectingPeers"] as? Int { tasks[idx].connectingPeers = v }
        if let v = status["handshakingPeers"] as? Int { tasks[idx].handshakingPeers = v }
        if let v = status["rate"] as? NSNumber { tasks[idx].rate = v.int64Value }
        // 暂停状态：用户点击后 1.5 秒内忽略旧快照，避免按钮闪变
        if let v = status["paused"] as? Bool {
            if let until = pauseIntentUntil[taskId], Date() < until {
                // 保留本地意图
            } else {
                tasks[idx].paused = v
            }
        }
        if tasks[idx].hasMetadata, !tasks[idx].selectionApplied {
            applySelectionIfNeeded(taskId: taskId)
        }
        updateHints(idx: idx)
        // 完成判定：state 4 finished / 5 seeding
        let finished = (tasks[idx].state == 4 || tasks[idx].state == 5)
        if finished, !tasks[idx].completed {
            tasks[idx].completed = true
            tasks[idx].hint = ""
            BtTaskStore.shared.update(id: taskId) {
                $0.completed = true
                $0.paused = false
            }
            BtBridge.requestSaveResume(taskId)
            let name = tasks[idx].name
            let size = Self.sizeText(tasks[idx].total)
            DiagnosticsLog.write("[BT] 任务完成 " + name)
            CompletionFeedback.playCompletionSound()
            CompletionFeedback.notifyCompleted(title: name, sizeText: size)
        }
    }

    private func updateHints(idx: Int) {
        let taskId = tasks[idx].id
        let now = Date()
        if tasks[idx].completed || tasks[idx].paused {
            tasks[idx].hint = ""
            progressTrack[taskId] = (tasks[idx].downloaded, tasks[idx].state, now)
            return
        }
        if !tasks[idx].hasMetadata {
            progressTrack.removeValue(forKey: taskId)
            let since = metadataWaitSince[taskId] ?? tasks[idx].addedAt
            let waited = now.timeIntervalSince(since)
            if waited > 60 {
                if tasks[idx].peers == 0 {
                    tasks[idx].hint = "暂无可用源：已等待 \(Int(waited)) 秒未获取到元数据（可点重试）"
                } else {
                    tasks[idx].hint = "已连接 peer 但未获取到元数据（可点重试）"
                }
            } else {
                tasks[idx].hint = ""
            }
            return
        }
        if tasks[idx].rate > 0 {
            tasks[idx].hint = ""
            progressTrack[taskId] = (tasks[idx].downloaded, tasks[idx].state, now)
            return
        }
        if let t = progressTrack[taskId],
           t.downloaded == tasks[idx].downloaded, t.state == tasks[idx].state {
            let idle = now.timeIntervalSince(t.at)
            if idle > 45 {
                tasks[idx].hint = "等待数据：已 \(Int(idle)) 秒无进展（源较慢或暂无可用 peer）"
            }
        } else {
            tasks[idx].hint = ""
            progressTrack[taskId] = (tasks[idx].downloaded, tasks[idx].state, now)
        }
    }

    /// libtorrent 2.0 的 state_t 从 1 开始：
    /// 1 checking_files, 2 downloading_metadata, 3 downloading,
    /// 4 finished, 5 seeding, 7 checking_resume_data
    func stateText(_ state: Int) -> String {
        switch state {
        case 1: return "检查文件"
        case 2: return "获取元数据"
        case 3: return "下载中"
        case 4: return "已完成"
        case 5: return "做种中"
        case 7: return "读取断点"
        default: return "状态 \(state)"
        }
    }

    static func isPlayable(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v")
    }

    static func isUnsupportedVideo(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["mkv", "ts", "m2ts", "avi", "mov", "wmv", "flv", "rmvb", "webm"].contains(ext)
    }

    static func sizeText(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: value)
    }
}
