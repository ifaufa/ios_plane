import Foundation
import SwiftUI

/// libtorrent 的 Swift 包装（Phase 0：加磁力 → 元数据 → 进度）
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
        var rate: Int64 = 0
        var error: String = ""
        var files: [FileInfo] = []
    }

    @Published var tasks: [TaskState] = []
    private var started = false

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
        BtBridge.start(withSaveRoot: root.path)
        DiagnosticsLog.write("[BT] 引擎启动 saveRoot=" + root.path)
    }

    @discardableResult
    func add(magnet: String) -> String? {
        var text = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("magnet:") else { return nil }
        ensureStarted()
        // 纯 btih 磁力（没有 tr=）自动补公共 tracker，避免完全依赖 DHT
        if !text.contains("tr=") {
            let trackers = [
                "udp://tracker.opentrackr.org:1337/announce",
                "udp://open.stealth.si:80/announce",
                "udp://tracker.torrent.eu.org:451/announce"
            ]
            for tracker in trackers {
                if let encoded = tracker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                    text += "&tr=" + encoded
                }
            }
            DiagnosticsLog.write("[BT] 磁力未带 tracker，已自动补 " + String(trackers.count) + " 个公共 tracker")
        }
        let id = UUID().uuidString
        tasks.insert(TaskState(id: id, magnet: text), at: 0)
        BtBridge.addMagnet(text, taskId: id)
        DiagnosticsLog.write("[BT] 添加磁力 " + String(text.prefix(80)))
        return id
    }

    func remove(id: String) {
        BtBridge.removeTask(id)
        BtScheduler.shared.clear(taskId: id)
        BtLayoutStore.shared.remove(taskId: id)
        tasks.removeAll { $0.id == id }
        DiagnosticsLog.write("[BT] 移除任务 " + id)
    }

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
        }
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
        refreshLayout(taskId: taskId)
        DiagnosticsLog.write("[BT] 元数据就绪 " + name + " 文件 " + String(tasks[idx].files.count) + " 个")
    }

    private func applyStatus(taskId: String, status: [String: Any]) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        if let err = status["error"] as? String, !err.isEmpty {
            tasks[idx].error = err
            DiagnosticsLog.write("[BT] 错误 " + err)
            return
        }
        if let v = status["name"] as? String, !v.isEmpty { tasks[idx].name = v }
        if let v = status["hasMetadata"] as? Bool { tasks[idx].hasMetadata = v }
        if tasks[idx].hasMetadata, BtLayoutStore.shared.layout(taskId: taskId) == nil {
            refreshLayout(taskId: taskId)
        }
        if let v = status["state"] as? Int { tasks[idx].state = v }
        tasks[idx].total = (status["total"] as? NSNumber)?.int64Value ?? 0
        tasks[idx].downloaded = (status["downloaded"] as? NSNumber)?.int64Value ?? 0
        tasks[idx].peers = (status["peers"] as? Int) ?? 0
        tasks[idx].rate = (status["rate"] as? NSNumber)?.int64Value ?? 0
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
}
