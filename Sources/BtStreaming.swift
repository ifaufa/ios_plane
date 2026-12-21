import Foundation
import Network

// MARK: - 布局缓存（线程安全，供后台流服务/播放准备读取）

struct BtLayout {
    struct File {
        let index: Int
        let path: String
        let size: Int64
        let offset: Int64
    }
    let pieceLength: Int64
    let files: [File]

    func file(index: Int) -> File? {
        files.first { $0.index == index }
    }
}

final class BtLayoutStore {
    static let shared = BtLayoutStore()
    private let lock = NSLock()
    private var layouts: [String: BtLayout] = [:]

    private init() {}

    func set(taskId: String, layout: BtLayout) {
        lock.lock(); layouts[taskId] = layout; lock.unlock()
    }

    func remove(taskId: String) {
        lock.lock(); layouts.removeValue(forKey: taskId); lock.unlock()
    }

    func layout(taskId: String) -> BtLayout? {
        lock.lock(); defer { lock.unlock() }
        return layouts[taskId]
    }

    func file(taskId: String, fileIndex: Int) -> BtLayout.File? {
        layout(taskId: taskId)?.file(index: fileIndex)
    }

    static func cacheRoot() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("BtCache", isDirectory: true)
    }

    static func fileURL(taskId: String, relativePath: String) -> URL {
        cacheRoot()
            .appendingPathComponent(taskId, isDirectory: true)
            .appendingPathComponent(relativePath)
    }
}

// MARK: - 播放感知调度器（多 owner 合并）

/// 每条播放流/准备任务各自持有 owner 窗口；BtBridge 合并所有 owner 的 piece deadline，
/// 1 字节探测、全文件 GET、并发 Range 不再互相覆盖/清空优先级。
final class BtScheduler {
    static let shared = BtScheduler()
    private let lock = NSLock()
    private var lastWindow: [String: (fileIndex: Int, center: Int64)] = [:]
    // 流 owner：当前位置起 ahead 范围；当前片 0ms，后续缺失片按 800ms 递增封顶 5000ms
    private let ahead: Int64 = 16 * 1024 * 1024
    private let deadlineStepMs: Int32 = 800
    private let maxDeadlineMs: Int32 = 5000
    private let seekJump: Int64 = 4 * 1024 * 1024

    private var debugEnabled: Bool {
        UserDefaults.standard.bool(forKey: "bt.debug.priorityLog")
    }

    private init() {}

    /// 更新某条流连接的播放窗口（当前位置起 16MB ahead，按缺失片分层 deadline）
    func updateStream(taskId: String, owner: String, fileIndex: Int, center: Int64) {
        let c = max(0, center)
        BtBridge.setPriorityRange(taskId, owner: owner, fileIndex: Int32(fileIndex),
                                  offset: c, length: ahead, deadlineMs: 0,
                                  deadlineStepMs: deadlineStepMs, maxDeadlineMs: maxDeadlineMs)
        lock.lock()
        let prev = lastWindow[owner]
        lastWindow[owner] = (fileIndex, c)
        lock.unlock()
        let taskShort = String(taskId.prefix(8))
        let ownerShort = Self.shortOwner(owner)
        if let prev {
            if prev.fileIndex != fileIndex {
                DiagnosticsLog.write("[BT流] 调度窗口切换文件 owner=\(ownerShort) 文件=\(prev.fileIndex)→\(fileIndex) 位置=\(c) 窗口=\(c)~\(c + ahead) task=\(taskShort)")
            } else if abs(prev.center - c) >= seekJump || debugEnabled {
                DiagnosticsLog.write("[BT流] 调度窗口更新 owner=\(ownerShort) 位置=\(prev.center)→\(c) 窗口=\(c)~\(c + ahead) task=\(taskShort)")
            }
        } else {
            DiagnosticsLog.write("[BT流] 调度窗口初始化 owner=\(ownerShort) 文件=\(fileIndex) 位置=\(c) 窗口=\(c)~\(c + ahead) task=\(taskShort)")
        }
    }

    /// 等待中的当前首片卡住时重申（hard=true 时清空并按分层重建）
    func reassert(taskId: String, owner: String, hard: Bool) {
        BtBridge.reassertPriorityRange(taskId, owner: owner, hard: hard)
    }

    /// 释放单条流 owner（客户端断开/seek 取消/完成）
    func remove(taskId: String, owner: String) {
        lock.lock()
        lastWindow.removeValue(forKey: owner)
        lock.unlock()
        BtBridge.removePriorityRange(taskId, owner: owner)
    }

    /// 清理某任务的全部调度窗口
    func clear(taskId: String) {
        lock.lock()
        lastWindow.removeAll()
        lock.unlock()
        BtBridge.clearPriorityRanges(taskId)
    }

    private static func shortOwner(_ owner: String) -> String {
        if let range = owner.range(of: ":", options: .backwards) {
            return String(owner[range.upperBound...])
        }
        return owner
    }
}

// MARK: - 本地 HTTP 流服务（支持 Range + 阻塞等待分片）

final class BtStreamServer {
    static let shared = BtStreamServer()
    private var listener: NWListener?
    private(set) var port: UInt16?
    private let queue = DispatchQueue(label: "bt.stream.server")
    private let ioQueue = DispatchQueue(label: "bt.stream.io", attributes: .concurrent)

    private init() {}

    func ensureStarted() throws -> UInt16 {
        if let port, listener != nil { return port }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        let sem = DispatchSemaphore(value: 0)
        var assigned: UInt16?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                assigned = listener.port?.rawValue
                sem.signal()
            case .failed, .cancelled:
                sem.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + 3)
        guard let assigned else {
            listener.cancel()
            throw NSError(domain: "BtStreamServer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "本地流服务启动失败"])
        }
        self.listener = listener
        self.port = assigned
        DiagnosticsLog.write("[BT流] 本地流服务启动 端口=\(assigned)")
        return assigned
    }

    func streamURL(taskId: String, fileIndex: Int) -> URL? {
        guard let p = try? ensureStarted() else { return nil }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(p)
        comps.path = "/bt/\(taskId)/\(fileIndex)"
        return comps.url
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var acc = buffer
            if let data { acc.append(data) }
            if let range = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = acc.subdata(in: acc.startIndex..<range.lowerBound)
                let header = String(decoding: headerData, as: UTF8.self)
                self.ioQueue.async { self.respond(connection: connection, header: header) }
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receive(connection, buffer: acc)
        }
    }

    private func sendSimple(_ connection: NWConnection, _ code: Int, _ reason: String) {
        let body = reason
        let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func respond(connection: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        guard let first = lines.first else { connection.cancel(); return }
        let parts = first.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { connection.cancel(); return }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        guard method == "GET" || method == "HEAD" else {
            sendSimple(connection, 405, "Method Not Allowed")
            return
        }
        let comps = path.split(separator: "/").map(String.init)
        guard comps.count >= 3, comps[0] == "bt", let fileIndex = Int(comps[2]) else {
            sendSimple(connection, 404, "Not Found")
            return
        }
        let taskId = comps[1].removingPercentEncoding ?? comps[1]
        guard let file = BtLayoutStore.shared.file(taskId: taskId, fileIndex: fileIndex), file.size > 0 else {
            sendSimple(connection, 404, "File Not Found")
            return
        }
        let fileSize = file.size
        var rangeStart: Int64 = 0
        var rangeEnd: Int64 = fileSize - 1
        var hasRange = false
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("range:") {
                let value = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                if let r = Self.parseRange(value, total: fileSize) {
                    rangeStart = r.0
                    rangeEnd = r.1
                    hasRange = true
                }
            }
        }
        if rangeStart > rangeEnd {
            sendSimple(connection, 416, "Range Not Satisfiable")
            return
        }
        let length = rangeEnd - rangeStart + 1
        let status = hasRange ? "206 Partial Content" : "200 OK"
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: video/mp4\r\n"
        head += "Accept-Ranges: bytes\r\n"
        if hasRange {
            head += "Content-Range: bytes \(rangeStart)-\(rangeEnd)/\(fileSize)\r\n"
        }
        head += "Content-Length: \(length)\r\n"
        head += "Connection: close\r\n\r\n"
        DiagnosticsLog.write("[BT流] \(method) 文件=\(fileIndex) range=\(rangeStart)-\(rangeEnd)/\(fileSize) task=\(String(taskId.prefix(8)))")

        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        if method == "HEAD" {
            connection.send(content: nil, contentContext: .defaultMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        // 1 字节/极小范围探测（如 AVPlayer 的 range=0-1）不注册调度 owner，避免把尾部/播放窗口优先级冲掉
        let isTinyProbe = length <= 16 * 1024
        let priorityOwner: String? = isTinyProbe
            ? nil
            : "stream:\(fileIndex):\(UUID().uuidString.prefix(8))"
        if isTinyProbe && UserDefaults.standard.bool(forKey: "bt.debug.priorityLog") {
            DiagnosticsLog.write("[BT流] 忽略探测调度 文件=\(fileIndex) range=\(rangeStart)-\(rangeEnd) len=\(length)")
        }
        let pieceLength = BtLayoutStore.shared.layout(taskId: taskId)?.pieceLength ?? 0
        streamLoop(connection: connection, taskId: taskId, fileIndex: fileIndex, file: file,
                   start: rangeStart, end: rangeEnd, pieceLength: pieceLength, owner: priorityOwner)
    }

    private final class Flag {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func streamLoop(connection: NWConnection, taskId: String, fileIndex: Int,
                            file: BtLayout.File, start: Int64, end: Int64,
                            pieceLength: Int64, owner: String?) {
        let cancelled = Flag()
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: cancelled.set()
            default: break
            }
        }
        // 监听客户端关闭（AVPlayer seek 会断开旧连接）→ 及时停止等待
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, isComplete, error in
            if isComplete || error != nil { cancelled.set() }
        }
        let url = BtLayoutStore.fileURL(taskId: taskId, relativePath: file.path)
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            connection.cancel()
            return
        }
        defer {
            if let owner { BtScheduler.shared.remove(taskId: taskId, owner: owner) }
            try? fh.close()
        }
        let taskShort = String(taskId.prefix(8))
        var cursor = start
        let chunk: Int64 = 256 * 1024
        var totalWait: TimeInterval = 0
        var notifiedStall = false
        while cursor <= end && !cancelled.get() {
            var want = min(chunk, end - cursor + 1)
            // 按当前 piece 边界切块：避免 256KB 跨入未完成的下一片导致整块阻塞（128.log 80F46 off≈10MB 卡住）
            if pieceLength > 0 {
                let absPos = file.offset + cursor
                let pieceIndex = absPos / pieceLength
                let pieceEndAbs = (pieceIndex + 1) * pieceLength - 1
                let bytesToPieceEnd = pieceEndAbs - absPos + 1
                if bytesToPieceEnd > 0 {
                    want = min(want, bytesToPieceEnd)
                }
            }
            guard want > 0 else { break }

            let pieceNo = pieceLength > 0 ? (file.offset + cursor) / pieceLength : -1
            var ready = BtBridge.rangeReady(taskId, fileIndex: Int32(fileIndex), offset: cursor, length: want)
            if !ready {
                // 仅真正阻塞的流才注册/更新调度 owner；已就绪的预读连接不占优先级
                if let owner {
                    BtScheduler.shared.updateStream(taskId: taskId, owner: owner,
                                                    fileIndex: fileIndex, center: cursor)
                }
                let waitStart = Date()
                let deadline = waitStart.addingTimeInterval(120)
                var lastPriorityAt = waitStart
                var lastReassertAt = waitStart
                var lastHardReassertAt = waitStart
                var lastLogAt: Date?
                let debugPriority = UserDefaults.standard.bool(forKey: "bt.debug.priorityLog")
                while !cancelled.get() {
                    if BtBridge.rangeReady(taskId, fileIndex: Int32(fileIndex), offset: cursor, length: want) {
                        ready = true
                        break
                    }
                    let now = Date()
                    let waited = now.timeIntervalSince(waitStart)
                    if let owner {
                        // 等待期间保持本连接 owner 有效（防止被其它 owner 淘汰/清理后无人补回）
                        if now.timeIntervalSince(lastPriorityAt) >= 2.0 {
                            BtScheduler.shared.updateStream(taskId: taskId, owner: owner,
                                                            fileIndex: fileIndex, center: cursor)
                            lastPriorityAt = now
                        }
                        // 当前阻塞片长时间不完成：2s 重申首片；5s 清空该任务 deadline 并按分层重建（触发 cancel_non_critical 重新请求）
                        if waited >= 2.0, now.timeIntervalSince(lastReassertAt) >= 2.0 {
                            let hard = waited >= 5.0 && now.timeIntervalSince(lastHardReassertAt) >= 5.0
                            BtScheduler.shared.reassert(taskId: taskId, owner: owner, hard: hard)
                            lastReassertAt = now
                            if hard {
                                lastHardReassertAt = now
                                DiagnosticsLog.write("[BT流] 关键片等待\(String(format: "%.0f", waited))s，重建关键片请求 文件=\(fileIndex) off=\(cursor) piece=\(pieceNo) task=\(taskShort)")
                            } else if debugPriority {
                                DiagnosticsLog.write("[BT流] 关键片等待\(String(format: "%.0f", waited))s，重申关键片 文件=\(fileIndex) off=\(cursor) piece=\(pieceNo) task=\(taskShort)")
                            }
                        }
                    }
                    if waited > 1.0, lastLogAt == nil {
                        lastLogAt = now
                        DiagnosticsLog.write("[BT流] 等待数据 文件=\(fileIndex) off=\(cursor) piece=\(pieceNo) 已等 \(String(format: "%.1f", waited))s task=\(taskShort)")
                    } else if let lastAt = lastLogAt, now.timeIntervalSince(lastAt) >= 5.0 {
                        lastLogAt = now
                        DiagnosticsLog.write("[BT流] 仍在等待数据 文件=\(fileIndex) off=\(cursor) piece=\(pieceNo) 已等 \(String(format: "%.0f", waited))s task=\(taskShort)")
                    }
                    if waited > 4.0, !notifiedStall {
                        notifiedStall = true
                        Task { @MainActor in
                            PlaybackStore.shared.notifyTransient("源较慢，正在等待数据…")
                        }
                    }
                    if now > deadline { break }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                guard ready else {
                    if !cancelled.get() {
                        DiagnosticsLog.write("[BT流] 等待分片超时，断开连接 file=\(fileIndex) off=\(cursor) piece=\(pieceNo)")
                    } else {
                        DiagnosticsLog.write("[BT流] 客户端断开（seek/关闭），停止旧连接 file=\(fileIndex) off=\(cursor)")
                    }
                    connection.cancel()
                    return
                }
                let waited = Date().timeIntervalSince(waitStart)
                if waited > 0.3 { totalWait += waited }
            }
            var data = Data()
            do {
                try fh.seek(toOffset: UInt64(cursor))
                data = try fh.read(upToCount: Int(want)) ?? Data()
            } catch {
                connection.cancel()
                return
            }
            if data.isEmpty {
                connection.cancel()
                return
            }
            let sem = DispatchSemaphore(value: 0)
            connection.send(content: data, completion: .contentProcessed { err in
                if err != nil { cancelled.set() }
                sem.signal()
            })
            sem.wait()
            cursor += Int64(data.count)
        }
        if totalWait > 1.0 {
            DiagnosticsLog.write("[BT流] 连接结束 文件=\(fileIndex) 位置=\(cursor)/\(end) 累计等待=\(String(format: "%.1f", totalWait))s task=\(taskShort)")
        }
        connection.send(content: nil, contentContext: .defaultMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    static func parseRange(_ value: String, total: Int64) -> (Int64, Int64)? {
        var text = value.lowercased().trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("bytes=") { text.removeFirst(6) }
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, total > 0 else { return nil }
        let startText = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endText = String(parts[1]).trimmingCharacters(in: .whitespaces)
        var start: Int64 = 0
        var end: Int64 = total - 1
        if startText.isEmpty {
            guard let n = Int64(endText), n > 0 else { return nil }
            start = max(0, total - n)
        } else {
            guard let s = Int64(startText) else { return nil }
            start = max(0, min(s, total - 1))
            if !endText.isEmpty, let e = Int64(endText) {
                end = min(e, total - 1)
            }
        }
        guard start <= end else { return nil }
        return (start, end)
    }
}
