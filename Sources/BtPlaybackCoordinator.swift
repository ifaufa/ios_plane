import Foundation
import AVFoundation
import Combine

/// 磁力任务的边下边播：
///  · 准备阶段（等首段 → 定位/下载 moov）对外发布进度，UI 显示进度卡片
///  · 元数据就绪后可静默预取（autoPrefetch），让文件行尽快变成「播放」
///  · 就绪后由 UI 关闭弹层，再调用 presentPlayer 打开播放器
@MainActor
final class BtPlaybackCoordinator: ObservableObject {
    static let shared = BtPlaybackCoordinator()

    enum Phase: Equatable {
        case idle
        case waitingHead
        case locatingMoov
        case waitingMoov
        case ready
        case failed
        case cancelled
    }

    struct Prep: Identifiable, Equatable {
        var id: String { BtPlaybackCoordinator.key(taskId, fileIndex) }
        let taskId: String
        let fileIndex: Int
        let title: String
        var phase: Phase = .idle
        var progress: Double = 0
        var detail: String = ""
    }

    /// 当前全屏准备（进度卡片数据源；nil 表示没有在进行中的弹窗）
    @Published var prep: Prep?
    /// 每个文件的就绪状态（用于按钮「缓冲 xx% / 播放」显示）
    @Published var readiness: [String: Prep] = [:]

    private var jobs: [String: Task<Void, Never>] = [:]

    private init() {}

    nonisolated static func key(_ taskId: String, _ fileIndex: Int) -> String {
        "\(taskId)/\(fileIndex)"
    }

    func readyPrep(taskId: String, fileIndex: Int) -> Prep? {
        readiness[Self.key(taskId, fileIndex)]
    }

    func isReady(taskId: String, fileIndex: Int) -> Bool {
        readiness[Self.key(taskId, fileIndex)]?.phase == .ready
    }

    /// 点击播放按钮：开始准备（不关闭弹层；由 UI 监听 prep.phase == .ready）
    func beginPlayback(taskId: String, fileIndex: Int, title: String) {
        let k = Self.key(taskId, fileIndex)
        if isReady(taskId: taskId, fileIndex: fileIndex) {
            prep = Prep(taskId: taskId, fileIndex: fileIndex, title: title,
                        phase: .ready, progress: 1.0, detail: "首段已就绪")
            return
        }
        jobs[k]?.cancel()
        var initial = Prep(taskId: taskId, fileIndex: fileIndex, title: title,
                           phase: .waitingHead, progress: 0, detail: "开始准备…")
        initial.phase = .waitingHead
        prep = initial
        readiness[k] = initial
        let job = Task { [weak self] in
            guard let self else { return }
            await self.prepare(taskId: taskId, fileIndex: fileIndex, title: title, silent: false)
        }
        jobs[k] = job
    }

    /// 元数据就绪后静默预取（只更新 readiness，不弹进度卡片）
    func autoPrefetch(taskId: String, fileIndex: Int, title: String) {
        let k = Self.key(taskId, fileIndex)
        if let existing = jobs[k], !existing.isCancelled {
            if readiness[k]?.phase == .ready || isActivePhase(readiness[k]?.phase) { return }
        }
        if isReady(taskId: taskId, fileIndex: fileIndex) { return }
        let job = Task { [weak self] in
            guard let self else { return }
            await self.prepare(taskId: taskId, fileIndex: fileIndex, title: title, silent: true)
        }
        jobs[k] = job
    }

    private func isActivePhase(_ phase: Phase?) -> Bool {
        switch phase ?? .idle {
        case .waitingHead, .locatingMoov, .waitingMoov: return true
        default: return false
        }
    }

    /// 取消当前弹窗中的准备
    func cancelPrep() {
        guard let p = prep else { return }
        let k = Self.key(p.taskId, p.fileIndex)
        jobs[k]?.cancel()
        jobs.removeValue(forKey: k)
        let cancelled = Prep(taskId: p.taskId, fileIndex: p.fileIndex, title: p.title,
                             phase: .cancelled, progress: 0, detail: "已取消")
        readiness[k] = cancelled
        prep = nil
        DiagnosticsLog.write("[BT流] 已取消准备 文件=\(p.fileIndex)")
    }

    /// UI 在看到 ready 后调用：清掉进度卡片（保留 readiness=ready）
    func clearPrep() {
        prep = nil
    }

    /// 删除任务时清理其准备任务与状态
    func cancelTask(taskId: String) {
        let prefix = taskId + "/"
        for (k, job) in jobs where k.hasPrefix(prefix) {
            job.cancel()
            jobs.removeValue(forKey: k)
        }
        readiness = readiness.filter { !$0.key.hasPrefix(prefix) }
        if prep?.taskId == taskId { prep = nil }
    }

    /// 真正打开播放器（调用前 UI 需先关闭弹层并等待 dismiss 完成）
    func presentPlayer(taskId: String, fileIndex: Int, title: String) async {
        guard let file = BtLayoutStore.shared.file(taskId: taskId, fileIndex: fileIndex) else {
            DiagnosticsLog.write("[BT流] 起播失败：缺少文件布局")
            return
        }
        do {
            let port = try BtStreamServer.shared.ensureStarted()
            guard let url = BtStreamServer.shared.streamURL(taskId: taskId, fileIndex: fileIndex) else { return }
            let item = VideoItem(id: UUID(),
                                 title: title,
                                 sourceURL: "bt://\(taskId)/\(fileIndex)",
                                 fileName: file.path,
                                 duration: 0,
                                 fileSize: file.size,
                                 createdAt: Date(),
                                 lastPosition: nil)
            DiagnosticsLog.write("[BT流] 开始播放 URL=\(url.absoluteString) 端口=\(port) 文件=\(file.path)")
            BtEngine.shared.markPlayed(taskId: taskId)
            BtScheduler.shared.clear(taskId: taskId)
            PlaybackStore.shared.open(video: item, url: url)
            PlaybackStore.shared.enterFullscreen()
        } catch {
            DiagnosticsLog.write("[BT流] 流服务启动失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 准备流程

    private func update(taskId: String, fileIndex: Int, title: String,
                        phase: Phase, progress: Double, detail: String,
                        silent: Bool) {
        let p = Prep(taskId: taskId, fileIndex: fileIndex, title: title,
                     phase: phase, progress: min(1, max(0, progress)), detail: detail)
        readiness[Self.key(taskId, fileIndex)] = p
        let showingThis = (prep?.taskId == taskId && prep?.fileIndex == fileIndex)
        if !silent || showingThis {
            prep = p
        }
    }

    private func waitRange(taskId: String, fileIndex: Int, title: String, fileSize: Int64,
                           offset: Int64, length: Int64, phase: Phase,
                           base: Double, span: Double, timeout: TimeInterval,
                           silent: Bool) async -> Bool {
        let start = max(0, offset)
        let len = max(0, min(length, fileSize - start))
        if len == 0 { return true }
        let deadline = Date().addingTimeInterval(timeout)
        var lastFrac = -1.0
        while !Task.isCancelled {
            let ready = BtBridge.readyBytes(inRange: taskId, fileIndex: Int32(fileIndex),
                                            offset: start, length: len)
            let frac = min(1.0, max(0.0, Double(ready) / Double(len)))
            if frac >= 1.0 { return true }
            if frac - lastFrac >= 0.01 || lastFrac < 0 {
                lastFrac = frac
                update(taskId: taskId, fileIndex: fileIndex, title: title,
                       phase: phase,
                       progress: base + span * frac,
                       detail: "已缓冲 \(Self.mbText(ready)) / \(Self.mbText(len))",
                       silent: silent)
            }
            BtBridge.prioritizeRange(taskId, fileIndex: Int32(fileIndex),
                                     offset: start, length: len)
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return false
    }

    private func prepare(taskId: String, fileIndex: Int, title: String, silent: Bool) async {
        guard let file = BtLayoutStore.shared.file(taskId: taskId, fileIndex: fileIndex) else {
            update(taskId: taskId, fileIndex: fileIndex, title: title,
                   phase: .failed, progress: 0, detail: "缺少文件布局", silent: silent)
            return
        }
        let fileSize = file.size
        guard fileSize > 0 else {
            update(taskId: taskId, fileIndex: fileIndex, title: title,
                   phase: .failed, progress: 0, detail: "文件大小为 0", silent: silent)
            return
        }
        let key = Self.key(taskId, fileIndex)
        let prepareStart = Date()
        DiagnosticsLog.write("[BT流] 开始准备 文件=\(file.path) 大小=\(fileSize) 静默=\(silent)")
        var moovNote = ""

        // 1) 首段 2MB
        let headLen = min(fileSize, Int64(2 * 1024 * 1024))
        if !(await waitRange(taskId: taskId, fileIndex: fileIndex, title: title, fileSize: fileSize,
                             offset: 0, length: headLen, phase: .waitingHead,
                             base: 0, span: 0.45, timeout: 120, silent: silent)) {
            if Task.isCancelled { return }
            update(taskId: taskId, fileIndex: fileIndex, title: title,
                   phase: .failed, progress: 0, detail: "首段等待超时（源较慢或暂无源）", silent: silent)
            DiagnosticsLog.write("[BT流] 准备失败：首段等待超时 文件=\(file.path)")
            return
        }
        if Task.isCancelled { return }

        // 2) MP4 moov 探测与优先下载
        let lower = file.path.lowercased()
        if lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v") {
            if let head = readBytes(taskId: taskId, file: file, offset: 0, length: Int(headLen)),
               let box = Self.findMoovInHead(head, fileSize: fileSize) {
                DiagnosticsLog.write("[BT流] moov 位于头部 offset=\(box.0) size=\(box.1)")
                if box.0 + box.1 <= headLen {
                    // moov 已包含在首段里
                } else if !(await waitRange(taskId: taskId, fileIndex: fileIndex, title: title,
                                            fileSize: fileSize,
                                            offset: box.0, length: box.1, phase: .waitingMoov,
                                            base: 0.45, span: 0.55, timeout: 120, silent: silent)) {
                    if Task.isCancelled { return }
                    update(taskId: taskId, fileIndex: fileIndex, title: title,
                           phase: .failed, progress: 0.45, detail: "moov 等待超时", silent: silent)
                    return
                }
            } else {
                // 尾部 2MB 优先，再定位 moov
                let tailLen = min(fileSize, Int64(2 * 1024 * 1024))
                let tailStart = fileSize - tailLen
                if !(await waitRange(taskId: taskId, fileIndex: fileIndex, title: title,
                                     fileSize: fileSize,
                                     offset: tailStart, length: tailLen, phase: .locatingMoov,
                                     base: 0.45, span: 0.20, timeout: 120, silent: silent)) {
                    if Task.isCancelled { return }
                    update(taskId: taskId, fileIndex: fileIndex, title: title,
                           phase: .failed, progress: 0.45, detail: "尾部等待超时（源较慢）", silent: silent)
                    return
                }
                if Task.isCancelled { return }
                if let tail = readBytes(taskId: taskId, file: file, offset: tailStart, length: Int(tailLen)),
                   let box = Self.findMoovInTail(tail, tailStart: tailStart, fileSize: fileSize) {
                    DiagnosticsLog.write("[BT流] moov 位于尾部 offset=\(box.0) size=\(box.1) → 优先下载 moov")
                    if !(await waitRange(taskId: taskId, fileIndex: fileIndex, title: title,
                                         fileSize: fileSize,
                                         offset: box.0, length: box.1, phase: .waitingMoov,
                                         base: 0.65, span: 0.35, timeout: 120, silent: silent)) {
                        if Task.isCancelled { return }
                        update(taskId: taskId, fileIndex: fileIndex, title: title,
                               phase: .failed, progress: 0.65, detail: "moov 等待超时", silent: silent)
                        return
                    }
                } else {
                    moovNote = "（moov 未定位，按需加载）"
                    DiagnosticsLog.write("[BT流] 未探测到 moov（可能在中部，按需缓冲）")
                }
            }
        }
        if Task.isCancelled { return }

        update(taskId: taskId, fileIndex: fileIndex, title: title,
               phase: .ready, progress: 1.0, detail: "首段已就绪" + moovNote, silent: silent)
        let elapsed = Date().timeIntervalSince(prepareStart)
        DiagnosticsLog.write(String(format: "[BT流] 准备完成 文件=%@ 耗时=%.2fs 静默=%@",
                                    file.path, elapsed, silent ? "是" : "否"))
        jobs.removeValue(forKey: key)
    }

    private func readBytes(taskId: String, file: BtLayout.File, offset: Int64, length: Int) -> Data? {
        guard length > 0 else { return nil }
        let url = BtLayoutStore.fileURL(taskId: taskId, relativePath: file.path)
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: UInt64(offset))
            return try fh.read(upToCount: length)
        } catch {
            return nil
        }
    }

    static func mbText(_ bytes: Int64) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.1fMB", Double(bytes) / (1024.0 * 1024.0))
        }
        if bytes >= 1024 {
            return String(format: "%.0fKB", Double(bytes) / 1024.0)
        }
        return "\(bytes)B"
    }

    static func findMoovInHead(_ data: Data, fileSize: Int64) -> (Int64, Int64)? {
        var pos = 0
        let n = data.count
        while pos + 8 <= n {
            let bytes = [UInt8](data[pos..<min(pos + 16, n)])
            guard bytes.count >= 8 else { break }
            let size32 = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
            let type = String(bytes: bytes[4..<8], encoding: .ascii) ?? ""
            var boxSize = Int64(size32)
            var header = 8
            if size32 == 1, bytes.count >= 16 {
                var large: UInt64 = 0
                for i in 8..<16 { large = (large << 8) | UInt64(bytes[i]) }
                boxSize = Int64(large)
                header = 16
            } else if size32 == 0 {
                boxSize = fileSize - Int64(pos)
            }
            guard boxSize >= header else { break }
            if type == "moov" {
                return (Int64(pos), boxSize)
            }
            let next = Int64(pos) + boxSize
            if next >= fileSize { break }
            if next >= Int64(n) { break }
            pos = Int(next)
        }
        return nil
    }

    static func findMoovInTail(_ data: Data, tailStart: Int64, fileSize: Int64) -> (Int64, Int64)? {
        let bytes = [UInt8](data)
        guard bytes.count > 12 else { return nil }
        let m0: UInt8 = 0x6d, m1: UInt8 = 0x6f, m2: UInt8 = 0x6f, m3: UInt8 = 0x76
        var i = bytes.count - 8
        while i >= 4 {
            if bytes[i] == m0, bytes[i + 1] == m1, bytes[i + 2] == m2, bytes[i + 3] == m3 {
                let sizePos = i - 4
                if sizePos >= 0 {
                    let size32 = (UInt32(bytes[sizePos]) << 24) | (UInt32(bytes[sizePos + 1]) << 16)
                        | (UInt32(bytes[sizePos + 2]) << 8) | UInt32(bytes[sizePos + 3])
                    if size32 >= 8 {
                        let absStart = tailStart + Int64(sizePos)
                        if absStart + Int64(size32) <= fileSize {
                            return (absStart, Int64(size32))
                        }
                    }
                }
            }
            i -= 1
        }
        return nil
    }
}
