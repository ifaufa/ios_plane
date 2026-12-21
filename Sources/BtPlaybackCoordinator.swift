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
            // 不再在起播瞬间清空整任务优先级：AVPlayer 会立即发 GET 注册 stream owner，
            // 起播时 clear 会把刚注册的优先级清掉并造成 owner 抖动；旧流/准备任务均由各自 defer 释放。
            PlaybackStore.shared.open(video: item, url: url)
            PlaybackStore.shared.enterFullscreen()
        } catch {
            DiagnosticsLog.write("[BT流] 流服务启动失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 准备流程

    private struct MoovLocation {
        let offset: Int64
        let size: Int64
        let source: String
    }

    private enum MoovSearchOutcome {
        case found(MoovLocation)
        case fallbackPrefetched
        case failed(String)
        case cancelled
    }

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
                           silent: Bool, owner: String) async -> Bool {
        let start = max(0, offset)
        let len = max(0, min(length, fileSize - start))
        if len == 0 { return true }
        let deadline = Date().addingTimeInterval(timeout)
        var lastFrac = -1.0
        var lastRegister = Date.distantPast
        var lastObservedReady: Int64 = -1
        var lastProgressAt = Date()
        var lastReassertAt = Date()
        var lastHardReassertAt = Date()
        let debugPriority = UserDefaults.standard.bool(forKey: "bt.debug.priorityLog")
        while !Task.isCancelled {
            let now = Date()
            let ready = BtBridge.readyBytes(inRange: taskId, fileIndex: Int32(fileIndex),
                                            offset: start, length: len)
            let frac = min(1.0, max(0.0, Double(ready) / Double(len)))
            if frac >= 1.0 { return true }
            if ready > lastObservedReady {
                lastObservedReady = ready
                lastProgressAt = now
            }
            // 注册/刷新该 owner 的优先级窗口（分层：首片 0ms，后续每缺失片 +800ms，封顶 5000ms）
            if now.timeIntervalSince(lastRegister) >= 1.0 {
                BtBridge.setPriorityRange(taskId, owner: owner, fileIndex: Int32(fileIndex),
                                          offset: start, length: len, deadlineMs: 0,
                                          deadlineStepMs: 800, maxDeadlineMs: 5000)
                lastRegister = now
            }
            // 长时间没有字节进展：2s 重申首片，5s 清空重建关键请求（触发重新向可用 peer 请求）
            if now.timeIntervalSince(lastProgressAt) >= 2.0,
               now.timeIntervalSince(lastReassertAt) >= 2.0 {
                let hard = now.timeIntervalSince(lastProgressAt) >= 5.0
                    && now.timeIntervalSince(lastHardReassertAt) >= 5.0
                BtBridge.reassertPriorityRange(taskId, owner: owner, hard: hard)
                lastReassertAt = now
                if hard {
                    lastHardReassertAt = now
                    DiagnosticsLog.write("[BT流] 关键片等待\(String(format: "%.0f", now.timeIntervalSince(lastProgressAt)))s，重建关键片请求 阶段=\(phase) 文件序号=\(fileIndex) 已缓冲=\(Self.mbText(ready))/\(Self.mbText(len))")
                } else if debugPriority {
                    DiagnosticsLog.write("[BT流] 关键片等待\(String(format: "%.0f", now.timeIntervalSince(lastProgressAt)))s，重申关键片 阶段=\(phase) 文件序号=\(fileIndex) 已缓冲=\(Self.mbText(ready))/\(Self.mbText(len))")
                }
            }
            if frac - lastFrac >= 0.01 || lastFrac < 0 {
                lastFrac = frac
                update(taskId: taskId, fileIndex: fileIndex, title: title,
                       phase: phase,
                       progress: base + span * frac,
                       detail: "已缓冲 \(Self.mbText(ready)) / \(Self.mbText(len))",
                       silent: silent)
            }
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return false
    }

    private func readHeaderAt(taskId: String, fileIndex: Int, title: String,
                              file: BtLayout.File, fileSize: Int64, offset: Int64,
                              prepOwner: String, silent: Bool) async -> Data? {
        let len = min(Int64(16), fileSize - offset)
        guard len > 0 else { return nil }
        let ok = await waitRange(taskId: taskId, fileIndex: fileIndex, title: title, fileSize: fileSize,
                                 offset: offset, length: len, phase: .locatingMoov,
                                 base: 0.20, span: 0.05, timeout: 120, silent: silent, owner: prepOwner)
        if !ok || Task.isCancelled { return nil }
        return readBytes(taskId: taskId, file: file, offset: offset, length: Int(len))
    }

    private func locateMoov(taskId: String, fileIndex: Int, title: String,
                            file: BtLayout.File, fileSize: Int64, headData: Data,
                            prepOwner: String, silent: Bool) async -> MoovSearchOutcome {
        var offset: Int64 = 0
        var boxes = 0
        let headLen = Int64(headData.count)
        // 1) 从文件头按顶层 box 链精确跳转，可定位头部/中部/尾部 moov，不再依赖最后 2MB 猜测
        while boxes < 32 && offset + 8 <= fileSize {
            if Task.isCancelled { return .cancelled }
            let headerData: Data?
            if offset + 16 <= headLen {
                let start = Int(offset)
                let end = min(headData.count, start + 16)
                headerData = headData.subdata(in: start..<end)
            } else {
                headerData = await readHeaderAt(taskId: taskId, fileIndex: fileIndex, title: title,
                                                file: file, fileSize: fileSize, offset: offset,
                                                prepOwner: prepOwner, silent: silent)
            }
            guard let headerData,
                  let box = Mp4Metadata.parseBoxHeader(headerData, absoluteOffset: offset, fileSize: fileSize) else {
                break
            }
            DiagnosticsLog.write("[BT流] 顶层 box offset=\(box.offset) type=\(box.type) size=\(box.size)")
            if box.type == "moov" {
                return .found(MoovLocation(offset: box.offset, size: box.size, source: "box链"))
            }
            let next = box.offset + box.size
            guard next > box.offset, next <= fileSize else { break }
            if next == fileSize { break }
            offset = next
            boxes += 1
        }

        // 2) 尾部 16MB 兜底（box 链失败时）
        let tailLen = min(fileSize, Int64(16 * 1024 * 1024))
        let tailStart = fileSize - tailLen
        DiagnosticsLog.write("[BT流] box链未定位 moov，回退尾部 \(Self.mbText(tailLen)) 探测")
        let tailOK = await waitRange(taskId: taskId, fileIndex: fileIndex, title: title, fileSize: fileSize,
                                     offset: tailStart, length: tailLen, phase: .locatingMoov,
                                     base: 0.40, span: 0.15, timeout: 120, silent: silent, owner: prepOwner)
        if Task.isCancelled { return .cancelled }
        if !tailOK { return .failed("尾部 16MB 兜底等待超时（源较慢）") }
        guard let tailData = readBytes(taskId: taskId, file: file, offset: tailStart, length: Int(tailLen)) else {
            return .failed("读取尾部数据失败")
        }
        if let found = Mp4Metadata.findMoovInTail(tailData, tailStart: tailStart, fileSize: fileSize) {
            DiagnosticsLog.write("[BT流] moov 定位 来源=尾部兜底 offset=\(found.0) size=\(found.1)")
            return .found(MoovLocation(offset: found.0, size: found.1, source: "尾部兜底"))
        }
        DiagnosticsLog.write("[BT流] 未探测到 moov（box链+尾部16MB兜底均未找到，按需尝试播放）")
        return .fallbackPrefetched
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
        let prepOwner = "prep:\(key):\(UUID().uuidString.prefix(8))"
        defer { BtBridge.removePriorityRange(taskId, owner: prepOwner) }
        DiagnosticsLog.write("[BT流] 开始准备 文件=\(file.path) 大小=\(fileSize) 静默=\(silent)")
        var moovNote = ""

        // 1) 首段 256KB（足够读取 ftyp/顶层 box 头；实际按 piece 完成，但目标范围更小）
        let headLen = min(fileSize, Int64(256 * 1024))
        if !(await waitRange(taskId: taskId, fileIndex: fileIndex, title: title, fileSize: fileSize,
                             offset: 0, length: headLen, phase: .waitingHead,
                             base: 0, span: 0.20, timeout: 120, silent: silent, owner: prepOwner)) {
            if Task.isCancelled { return }
            update(taskId: taskId, fileIndex: fileIndex, title: title,
                   phase: .failed, progress: 0, detail: "首段等待超时（源较慢或暂无源）", silent: silent)
            DiagnosticsLog.write("[BT流] 准备失败：首段等待超时 文件=\(file.path)")
            return
        }
        if Task.isCancelled { return }

        // 2) MP4 moov 精确定位与优先下载
        let lower = file.path.lowercased()
        if lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v") {
            DiagnosticsLog.write("[BT流] 开始定位 moov 文件=\(file.path)")
            let headData = readBytes(taskId: taskId, file: file, offset: 0, length: Int(headLen)) ?? Data()
            let outcome = await locateMoov(taskId: taskId, fileIndex: fileIndex, title: title,
                                           file: file, fileSize: fileSize, headData: headData,
                                           prepOwner: prepOwner, silent: silent)
            switch outcome {
            case .cancelled:
                return
            case .failed(let message):
                if Task.isCancelled { return }
                update(taskId: taskId, fileIndex: fileIndex, title: title,
                       phase: .failed, progress: 0.20, detail: message, silent: silent)
                DiagnosticsLog.write("[BT流] 准备失败：\(message) 文件=\(file.path)")
                return
            case .fallbackPrefetched:
                moovNote = "（moov 未定位，已预取尾部16MB按需加载）"
            case .found(let loc):
                DiagnosticsLog.write("[BT流] moov 定位 来源=\(loc.source) offset=\(loc.offset) size=\(loc.size)")
                let moovBase = loc.source == "box链" ? 0.40 : 0.55
                let moovSpan = max(0.05, 1.0 - moovBase)
                let moovOK = await waitRange(taskId: taskId, fileIndex: fileIndex, title: title,
                                             fileSize: fileSize, offset: loc.offset, length: loc.size,
                                             phase: .waitingMoov, base: moovBase, span: moovSpan,
                                             timeout: 180, silent: silent, owner: prepOwner)
                if Task.isCancelled { return }
                if !moovOK {
                    update(taskId: taskId, fileIndex: fileIndex, title: title,
                           phase: .failed, progress: moovBase, detail: "moov 等待超时（源较慢）", silent: silent)
                    DiagnosticsLog.write("[BT流] 准备失败：moov 等待超时 文件=\(file.path)")
                    return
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

}
