import Foundation
import AVFoundation

/// 磁力任务的边下边播：等首段就绪 → MP4 moov 探测/优先下载 → 本地流服务 → AVPlayer
@MainActor
final class BtPlaybackCoordinator {
    static let shared = BtPlaybackCoordinator()

    private init() {}

    func play(taskId: String, fileIndex: Int, title: String) {
        Task { await run(taskId: taskId, fileIndex: fileIndex, title: title) }
    }

    private func run(taskId: String, fileIndex: Int, title: String) async {
        guard let layout = BtLayoutStore.shared.layout(taskId: taskId),
              let file = layout.file(index: fileIndex) else {
            DiagnosticsLog.write("[BT流] 播放失败：缺少文件布局 taskId=\(String(taskId.prefix(8)))")
            return
        }
        DiagnosticsLog.write("[BT流] 准备播放 文件=\(file.path) 大小=\(file.size)")
        let headLen = min(file.size, Int64(2 * 1024 * 1024))
        let headOK = await ensureReady(taskId: taskId, fileIndex: fileIndex,
                                       offset: 0, length: headLen, timeout: 90)
        let lower = file.path.lowercased()
        if lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v") {
            await prepareMoov(taskId: taskId, fileIndex: fileIndex, file: file)
        }
        guard headOK else {
            DiagnosticsLog.write("[BT流] 首段 2MB 超时未就绪，放弃播放")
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
            DiagnosticsLog.write("[BT流] 开始播放 URL=\(url.absoluteString) 端口=\(port)")
            PlaybackStore.shared.open(video: item, url: url)
            // 由根视图统一处理：先关弹层再进全屏（否则 sheet 会挡住 fullScreenCover）
            PlaybackStore.shared.isFullscreen = false
            PlaybackStore.shared.requestFullscreenFromRoot()
            DiagnosticsLog.write("[BT流] 请求根视图进入全屏")
        } catch {
            DiagnosticsLog.write("[BT流] 流服务启动失败: \(error.localizedDescription)")
        }
    }

    private func ensureReady(taskId: String, fileIndex: Int,
                             offset: Int64, length: Int64, timeout: TimeInterval) async -> Bool {
        guard length > 0 else { return true }
        guard let file = BtLayoutStore.shared.file(taskId: taskId, fileIndex: fileIndex) else { return false }
        let start = max(0, min(offset, file.size - 1))
        let len = min(length, file.size - start)
        if len <= 0 { return true }
        BtScheduler.shared.note(taskId: taskId, fileIndex: fileIndex, offset: start, force: true)
        let deadline = Date().addingTimeInterval(timeout)
        var logged = false
        while Date() < deadline {
            if BtBridge.rangeReady(taskId, fileIndex: Int32(fileIndex), offset: start, length: len) {
                return true
            }
            if !logged {
                logged = true
                DiagnosticsLog.write("[BT流] 等待分片 offset=\(start) len=\(len)")
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        DiagnosticsLog.write("[BT流] 等待分片超时 offset=\(start) len=\(len)")
        return false
    }

    private func prepareMoov(taskId: String, fileIndex: Int, file: BtLayout.File) async {
        let fileSize = file.size
        guard fileSize > 16 else { return }
        let headLen = min(fileSize, Int64(2 * 1024 * 1024))
        if let head = readBytes(taskId: taskId, file: file, offset: 0, length: Int(headLen)),
           let box = Self.findMoovInHead(head, fileSize: fileSize) {
            DiagnosticsLog.write("[BT流] moov 位于头部 offset=\(box.0) size=\(box.1)")
            _ = await ensureReady(taskId: taskId, fileIndex: fileIndex,
                                  offset: box.0, length: box.1, timeout: 60)
            return
        }
        // 尾部 2MB 优先后扫描 moov
        let tailLen = min(fileSize, Int64(2 * 1024 * 1024))
        let tailStart = fileSize - tailLen
        let ok = await ensureReady(taskId: taskId, fileIndex: fileIndex,
                                   offset: tailStart, length: tailLen, timeout: 90)
        guard ok, let tail = readBytes(taskId: taskId, file: file, offset: tailStart, length: Int(tailLen)) else {
            DiagnosticsLog.write("[BT流] moov 探测：尾部读取失败")
            return
        }
        if let box = Self.findMoovInTail(tail, tailStart: tailStart, fileSize: fileSize) {
            DiagnosticsLog.write("[BT流] moov 位于尾部 offset=\(box.0) size=\(box.1) → 优先下载 moov")
            let ready = await ensureReady(taskId: taskId, fileIndex: fileIndex,
                                          offset: box.0, length: box.1, timeout: 90)
            DiagnosticsLog.write("[BT流] moov 就绪=\(ready)")
        } else {
            DiagnosticsLog.write("[BT流] 未探测到 moov（可能在中部，交给流服务按需等待）")
        }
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
        let m0: UInt8 = 0x6d, m1: UInt8 = 0x6f, m2: UInt8 = 0x6f, m3: UInt8 = 0x76 // "moov"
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
