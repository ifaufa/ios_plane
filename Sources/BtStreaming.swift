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

// MARK: - 播放感知调度器

/// 把播放窗口（当前位置前 2MB ~ 后 16MB）的分片设为最高优先级（set_piece_deadline）
final class BtScheduler {
    static let shared = BtScheduler()
    private let lock = NSLock()
    private var last: [String: (fileIndex: Int, center: Int64)] = [:]
    private let ahead: Int64 = 16 * 1024 * 1024
    private let behind: Int64 = 2 * 1024 * 1024
    private let minShift: Int64 = 2 * 1024 * 1024
    private let seekJump: Int64 = 4 * 1024 * 1024

    private init() {}

    func note(taskId: String, fileIndex: Int, offset: Int64, force: Bool = false) {
        let center = max(0, offset)
        lock.lock()
        let prev = last[taskId]
        if !force, let prev, prev.fileIndex == fileIndex,
           abs(prev.center - center) < minShift {
            lock.unlock()
            return
        }
        last[taskId] = (fileIndex, center)
        lock.unlock()
        let start = max(0, center - behind)
        let length = (center - start) + ahead
        BtBridge.prioritizeRange(taskId, fileIndex: Int32(fileIndex), offset: start, length: length)
        let taskShort = String(taskId.prefix(8))
        if let prev {
            if prev.fileIndex != fileIndex {
                DiagnosticsLog.write("[BT流] 调度窗口切换文件 文件=\(prev.fileIndex)→\(fileIndex) 位置=\(center) 窗口=\(start)~\(start + length) task=\(taskShort)")
            } else if abs(prev.center - center) >= seekJump {
                DiagnosticsLog.write("[BT流] 调度窗口跳转（seek） 位置=\(prev.center)→\(center) 窗口=\(start)~\(start + length) task=\(taskShort)")
            }
        } else if force {
            DiagnosticsLog.write("[BT流] 调度窗口初始化 文件=\(fileIndex) 位置=\(center) 窗口=\(start)~\(start + length) task=\(taskShort)")
        }
    }

    func clear(taskId: String) {
        lock.lock(); last.removeValue(forKey: taskId); lock.unlock()
        BtBridge.resetPriorities(taskId)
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
        BtScheduler.shared.note(taskId: taskId, fileIndex: fileIndex, offset: rangeStart, force: true)
        streamLoop(connection: connection, taskId: taskId, fileIndex: fileIndex, file: file,
                   start: rangeStart, end: rangeEnd)
    }

    private final class Flag {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func streamLoop(connection: NWConnection, taskId: String, fileIndex: Int,
                            file: BtLayout.File, start: Int64, end: Int64) {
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
        defer { try? fh.close() }
        let taskShort = String(taskId.prefix(8))
        var cursor = start
        let chunk: Int64 = 256 * 1024
        var totalWait: TimeInterval = 0
        var notifiedStall = false
        while cursor <= end && !cancelled.get() {
            let want = min(chunk, end - cursor + 1)
            let waitStart = Date()
            let deadline = waitStart.addingTimeInterval(120)
            var ready = false
            var lastLogAt: Date?
            while !cancelled.get() {
                if BtBridge.rangeReady(taskId, fileIndex: Int32(fileIndex), offset: cursor, length: want) {
                    ready = true
                    break
                }
                let waited = Date().timeIntervalSince(waitStart)
                if waited > 1.0, lastLogAt == nil {
                    lastLogAt = Date()
                    DiagnosticsLog.write("[BT流] 等待数据 文件=\(fileIndex) off=\(cursor) 已等 \(String(format: "%.1f", waited))s task=\(taskShort)")
                } else if let lastAt = lastLogAt, Date().timeIntervalSince(lastAt) >= 5.0 {
                    lastLogAt = Date()
                    DiagnosticsLog.write("[BT流] 仍在等待数据 文件=\(fileIndex) off=\(cursor) 已等 \(String(format: "%.0f", waited))s task=\(taskShort)")
                }
                if waited > 4.0, !notifiedStall {
                    notifiedStall = true
                    Task { @MainActor in
                        PlaybackStore.shared.notifyTransient("源较慢，正在等待数据…")
                    }
                }
                if Date() > deadline { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
            guard ready else {
                if !cancelled.get() {
                    DiagnosticsLog.write("[BT流] 等待分片超时，断开连接 file=\(fileIndex) off=\(cursor)")
                } else {
                    DiagnosticsLog.write("[BT流] 客户端断开（seek/关闭），停止旧连接 file=\(fileIndex) off=\(cursor)")
                }
                connection.cancel()
                return
            }
            let waited = Date().timeIntervalSince(waitStart)
            if waited > 0.3 { totalWait += waited }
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
            BtScheduler.shared.note(taskId: taskId, fileIndex: fileIndex, offset: cursor)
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
