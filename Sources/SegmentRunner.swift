import Foundation
import Combine

/// 分片任务落盘状态（支持杀进程后续传）
struct SegmentJobState: Codable {
    var id: String
    var title: String
    var sourceURL: String
    var container: String        // ts | mp4
    var segmentURLs: [String]
    var durations: [Double]
    var completed: [Int]
    var mediaSequence: Int
    var totalDuration: Double
    var createdAt: Date
    var updatedAt: Date
    var initURL: String?
    var keyURI: String?
    var keyIV: String?
    var paused: Bool
    var failure: String?
    /// 断点起始分片索引（时间轴不连续处）
    var discontinuities: [Int]? = nil
    /// 断点处更换密钥的分片索引
    var keyChanges: [Int]? = nil
    /// 被判定为插入内容而剔除的分片索引
    var excluded: [Int]? = nil
    /// 占位状态：已创建目录但播放列表尚未解析完成（此时被杀，重启后应重新开始解析）
    var pendingParse: Bool? = nil
    /// 该产物由「不同编码参数」的片段合并而成（播放可尝试，但不能转 MP4）
    var mixedParams: Bool? = nil
    /// 每个分片内容的 SHA-256（key = 分片索引字符串），用于重复片段广告判定
    var segmentHashes: [String: String]? = nil
    /// 浏览器检测/下载共用的请求上下文（可选，旧状态缺失解码为 nil）
    var httpContext: BrowserHTTPContext? = nil
    /// 可刷新来源描述（用于签名过期后刷新链接）
    var sourceInfo: DownloadSourceInfo? = nil
}

/// 分片下载引擎：后台 URLSession + 全局 8 / 每任务 4 并发 + 断点续传
@MainActor
final class SegmentRunner: NSObject, ObservableObject {
    static let shared = SegmentRunner()

    /// 剔除插入内容后的用户提示（UI 监听）
    @Published var excludedNotice: String?

    static let perTaskKey = "segments.perTask"
    static let globalKey = "segments.global"
    /// 自适应并发（自动调节每任务/全局并发）
    static let adaptiveKey = "segments.adaptiveConcurrency"
    static let maxRetry = 5

    static var adaptiveEnabled: Bool {
        UserDefaults.standard.bool(forKey: adaptiveKey)
    }

    /// 解析 Retry-After（秒数或 HTTP-date）
    nonisolated static func parseRetryAfter(_ raw: String?) -> TimeInterval? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let seconds = Double(raw) {
            return max(0, seconds)
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        if let date = fmt.date(from: raw) {
            return max(0, date.timeIntervalSinceNow)
        }
        return nil
    }

    /// 每任务并发（可选 4/6/8/10，默认 8）
    static var perJobConcurrency: Int {
        let value = UserDefaults.standard.integer(forKey: perTaskKey)
        return value > 0 ? value : 8
    }

    /// 全局并发（可选 8/12/16/20/32，默认 20）
    static var globalConcurrency: Int {
        let value = UserDefaults.standard.integer(forKey: globalKey)
        return value > 0 ? value : 20
    }

    /// 写入节流：累计 5 个分片或超过 2 秒才落盘
    private var pendingWrites: [String: Int] = [:]
    private var lastPersist: [String: Date] = [:]
    private var speedSamples: [String: [(time: Date, bytes: Int64)]] = [:]
    private var jobBytes: [String: Int64] = [:]

    /// 进度回调（jobId, 0...1）
    var onProgress: ((String, Double) -> Void)?
    /// 全部分片下载完成的回调（jobId, 分片目录）
    var onAllSegmentsDownloaded: ((String, URL) -> Void)?
    /// 失败回调
    var onFailure: ((String, String) -> Void)?

    private var jobs: [String: SegmentJobState] = [:]
    private var dirs: [String: URL] = [:]
    /// 目录名（哈希）-> 任务 ID，用于任务回调反查
    private var hashToID: [String: String] = [:]
    private var activeTasks: [Int: (jobId: String, index: Int, host: String)] = [:]
    private var retries: [String: Int] = [:]          // "jobId#index" -> 次数
    private var keyCache: [String: Data] = [:]
    private var finishing: Set<String> = []

    // 自适应并发：全局 / 每任务 / 按 host 三层状态机（独立数值体系）
    private let adaptiveController = AdaptiveConcurrencyController()
    @Published private(set) var adaptiveSnapshot = AdaptiveSnapshot()
    private var lastSnapshotPublishAt = Date.distantPast
    private var adaptiveWakeAt: Date?
    private var lastNoActiveLogAt = Date.distantPast

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "com.local.planem3u8.segments")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    static var workRoot: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("DownloadWork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    override init() {
        super.init()
        _ = session
        adaptiveController.setEnabled(Self.adaptiveEnabled)
        refreshAdaptiveSnapshot(force: true)
    }

    /// 设置页状态视图出现时调用：同步开关并刷新快照
    func refreshAdaptiveStatus() {
        adaptiveController.setEnabled(Self.adaptiveEnabled)
        refreshAdaptiveSnapshot(force: true)
    }

    var activeSegmentCount: Int { activeTasks.count }

    /// 当前下载速度（字节/秒）
    func speed(of id: String) -> Double {
        guard let samples = speedSamples[id], let first = samples.first, let last = samples.last, samples.count > 1 else {
            return 0
        }
        let elapsed = last.time.timeIntervalSince(first.time)
        guard elapsed > 0.2 else { return 0 }
        return Double(last.bytes - first.bytes) / elapsed
    }

    func totalBytes(of id: String) -> Int64 { jobBytes[id] ?? 0 }

    /// 任务 ID（完整 URL，含 : 和 /）不能直接当目录名，用哈希
    static func directoryName(for id: String) -> String {
        String(MediaCrypto.sha256Hex(Data(id.utf8)).prefix(24))
    }

    static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.string(from: Date())
    }

    /// 清理同一任务的旧工作目录（历史残留可能污染合并结果）
    static func cleanupOldDirectories(for id: String) {
        let fm = FileManager.default
        let root = workRoot
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let stateURL = entry.appendingPathComponent("state.json")
            guard let data = try? Data(contentsOf: stateURL),
                  let state = try? decoder().decode(SegmentJobState.self, from: data) else { continue }
            if state.id == id { try? fm.removeItem(at: entry) }
        }
    }

    // MARK: - 对外接口

    /// 启动分片下载（第一次调用会拉取并解析播放列表）
    func start(id: String, title: String, url: URL, httpContext: BrowserHTTPContext? = nil,
               sourceInfo: DownloadSourceInfo? = nil) {
        guard jobs[id] == nil else { return }
        // 关键：同步创建目录 + 占位 job（pendingParse），再异步解析播放列表。
        // 这样 DownloadManager 立刻 pause/stopAll 时一定能找到并 pause 该任务，
        // 不会出现“UI 已暂停，但 SegmentRunner 的 job 稍后才创建并继续下载”的孤儿任务。
        let dirName = Self.directoryName(for: id) + "-" + Self.stamp()
        Self.cleanupOldDirectories(for: id)
        let dir = Self.workRoot.appendingPathComponent(dirName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            DiagnosticsLog.write("[1 播放列表] 创建目录失败：\(error.localizedDescription)")
            onFailure?(id, error.localizedDescription)
            return
        }
        var placeholder = SegmentJobState(
            id: id,
            title: title,
            sourceURL: url.absoluteString,
            container: "ts",
            segmentURLs: [],
            durations: [],
            completed: [],
            mediaSequence: 0,
            totalDuration: 0,
            createdAt: Date(),
            updatedAt: Date(),
            initURL: nil,
            keyURI: nil,
            keyIV: nil,
            paused: false,
            failure: nil,
            discontinuities: nil,
            keyChanges: nil,
            excluded: nil,
            pendingParse: true
        )
        placeholder.httpContext = httpContext
        placeholder.sourceInfo = sourceInfo
        jobs[id] = placeholder
        dirs[id] = dir
        hashToID[Self.directoryName(for: id)] = id
        persist(id)
        DiagnosticsLog.write("[1 播放列表] 开始解析 \(url.absoluteString)")

        Task { @MainActor in
            do {
                let playlist = try await PlaylistParser.load(url, context: httpContext)
                DiagnosticsLog.write("[2 结构] 段数=\(playlist.segments.count) 时长=\(String(format: "%.1f", playlist.totalDuration))s 容器=\(playlist.initSegment != nil ? "mp4" : "ts") 有MAP=\(playlist.initSegment != nil) 加密=\(playlist.key != nil) keyURI=\(playlist.key?.uri.absoluteString ?? "-") IV=\(playlist.key?.iv.map { DiagnosticsLog.hexPrefix($0, count: 16) } ?? "-")")
                guard !playlist.isDRM else { throw PlaylistError.drmProtected }
                // 解析期间任务可能已被移除，或已用新任务覆盖；只处理自己的占位
                guard let current = self.jobs[id], current.pendingParse == true else {
                    DiagnosticsLog.write("[1 播放列表] 占位已失效，丢弃解析结果")
                    return
                }
                let wasPaused = current.paused
                var state = SegmentJobState(
                    id: id,
                    title: title,
                    sourceURL: url.absoluteString,
                    container: playlist.initSegment != nil ? "mp4" : "ts",
                    segmentURLs: playlist.segments.map { $0.url.absoluteString },
                    durations: playlist.segments.map { $0.duration },
                    completed: [],
                    mediaSequence: playlist.mediaSequence,
                    totalDuration: playlist.totalDuration,
                    createdAt: current.createdAt,
                    updatedAt: Date(),
                    initURL: playlist.initSegment?.absoluteString,
                    keyURI: playlist.key?.uri.absoluteString,
                    keyIV: playlist.key?.iv?.base64EncodedString(),
                    paused: wasPaused,
                    failure: nil,
                    discontinuities: playlist.discontinuities,
                    keyChanges: playlist.keyChanges,
                    excluded: nil,
                    pendingParse: false
                )
                if let httpContext {
                    state.httpContext = httpContext
                } else {
                    state.httpContext = current.httpContext
                }
                state.sourceInfo = sourceInfo ?? current.sourceInfo
                state.updatedAt = Date()
                self.jobs[id] = state
                self.dirs[id] = dir
                hashToID[Self.directoryName(for: id)] = id
                self.persist(id)
                if wasPaused {
                    DiagnosticsLog.write("[1 播放列表] 解析完成但任务处于暂停，保持暂停 \(title)")
                    return
                }

                // 有 init 段（fMP4）时先下它
                if let initURL = playlist.initSegment {
                    try await downloadInitSegment(url: initURL, dir: dir, context: state.httpContext)
                    guard let latest = self.jobs[id], !latest.paused else { return }
                }
                guard let latest = self.jobs[id], !latest.paused else { return }
                _ = latest
                pump()
            } catch {
                // 占位已失效（被移除/替换）时不清理别人的任务
                guard let cur = self.jobs[id], cur.pendingParse == true else { return }
                DiagnosticsLog.write("[1 播放列表] 失败：\(error.localizedDescription)")
                // 清掉本次占位，允许用户重试（否则 jobs[id] 非空会直接 return）
                self.jobs.removeValue(forKey: id)
                if let dir = self.dirs.removeValue(forKey: id) {
                    try? FileManager.default.removeItem(at: dir)
                }
                hashToID.removeValue(forKey: Self.directoryName(for: id))
                adaptiveController.removeJob(id)
                refreshAdaptiveSnapshot(force: true)
                self.onFailure?(id, error.localizedDescription)
            }
        }
    }

    /// 签名/Token 过期后原地刷新源地址：校验同一内容后替换分片 URL，保留已完成分片继续下载
    func refreshSource(id: String, playlistURL: URL, httpContext: BrowserHTTPContext?,
                       sourceInfo: DownloadSourceInfo? = nil) async throws {
        guard let existing = jobs[id] else {
            throw PlaylistError.network("任务状态不存在，无法刷新链接")
        }
        let playlist = try await PlaylistParser.load(playlistURL, context: httpContext)
        guard !playlist.isDRM else { throw PlaylistError.drmProtected }
        guard var job = jobs[id] else {
            throw PlaylistError.network("任务已被移除，无法刷新链接")
        }
        let oldCount = existing.segmentURLs.count
        let newSegments = playlist.segments
        guard oldCount > 0, oldCount == newSegments.count else {
            DiagnosticsLog.write("[续传刷新] 校验失败：分片数量不一致 old=\(oldCount) new=\(newSegments.count)")
            throw PlaylistError.network("新链接分片数量不一致（新=\(newSegments.count)，旧=\(oldCount)），已取消刷新")
        }
        guard abs(existing.totalDuration - playlist.totalDuration) <= max(1.0, existing.totalDuration * 0.01) else {
            DiagnosticsLog.write("[续传刷新] 校验失败：总时长不一致 old=\(String(format: "%.2f", existing.totalDuration))s new=\(String(format: "%.2f", playlist.totalDuration))s")
            throw PlaylistError.network("新链接时长与当前任务不一致（新=\(String(format: "%.1f", playlist.totalDuration))s，旧=\(String(format: "%.1f", existing.totalDuration))s），已取消刷新")
        }
        if existing.durations.count == oldCount {
            for index in 0..<oldCount {
                let oldDuration = existing.durations[index]
                let newDuration = newSegments[index].duration
                if abs(oldDuration - newDuration) > max(1.0, oldDuration * 0.05) {
                    DiagnosticsLog.write("[续传刷新] 校验失败：第\(index + 1)段时长不一致 old=\(String(format: "%.2f", oldDuration))s new=\(String(format: "%.2f", newDuration))s")
                    throw PlaylistError.network("新链接第 \(index + 1) 段时长不一致，已取消刷新")
                }
            }
        }
        guard (playlist.initSegment != nil) == (existing.initURL != nil) else {
            DiagnosticsLog.write("[续传刷新] 校验失败：容器结构不一致 oldInit=\(existing.initURL != nil) newInit=\(playlist.initSegment != nil)")
            throw PlaylistError.network("新链接容器结构与当前任务不一致，已取消刷新")
        }
        guard (playlist.key != nil) == (existing.keyURI != nil) else {
            DiagnosticsLog.write("[续传刷新] 校验失败：加密结构不一致 oldKey=\(existing.keyURI != nil) newKey=\(playlist.key != nil)")
            throw PlaylistError.network("新链接加密结构与当前任务不一致，已取消刷新")
        }
        cancelActive(for: id)
        job.segmentURLs = newSegments.map { $0.url.absoluteString }
        job.durations = newSegments.map { $0.duration }
        job.mediaSequence = playlist.mediaSequence
        job.totalDuration = playlist.totalDuration
        job.initURL = playlist.initSegment?.absoluteString
        job.keyURI = playlist.key?.uri.absoluteString
        job.keyIV = playlist.key?.iv?.base64EncodedString()
        job.container = playlist.initSegment != nil ? "mp4" : "ts"
        job.discontinuities = playlist.discontinuities
        job.keyChanges = playlist.keyChanges
        job.failure = nil
        job.paused = false
        if let httpContext { job.httpContext = httpContext }
        if let sourceInfo { job.sourceInfo = sourceInfo }
        job.updatedAt = Date()
        jobs[id] = job
        keyCache.removeValue(forKey: id)
        retries = retries.filter { !$0.key.hasPrefix("\(id)#") }
        persist(id)
        DiagnosticsLog.write("[续传刷新] 校验通过，已更新链接 共\(oldCount)段 已完成\(job.completed.count)段 总时长=\(String(format: "%.1f", playlist.totalDuration))s")
        if job.completed.count >= job.segmentURLs.count, !finishing.contains(id) {
            finishing.insert(id)
            finish(id)
        } else {
            pump()
        }
    }

    func pause(_ id: String) {
        guard var job = jobs[id] else { return }
        job.paused = true
        jobs[id] = job
        persist(id)
        cancelActive(for: id)
        adaptiveController.resetJobSpeedTracking(id)
        refreshAdaptiveSnapshot(force: true)
    }

    /// 全部停止/全部开始时清理自适应速度窗口（DownloadManager 调用）
    func resetAdaptiveSpeedTracking() {
        adaptiveController.resetAllSpeedTracking()
        refreshAdaptiveSnapshot(force: true)
    }

    func resume(_ id: String) {
        guard var job = jobs[id] else { return }
        job.paused = false
        job.failure = nil
        jobs[id] = job
        persist(id)
        adaptiveController.resetJobSpeedTracking(id)
        refreshAdaptiveSnapshot(force: true)

        if job.pendingParse == true || job.segmentURLs.isEmpty {
            // 占位解析仍在进行：只清除暂停意图，等解析完成后再由解析任务调用 pump()
            return
        }
        if job.completed.count >= job.segmentURLs.count, !finishing.contains(id) {
            // 分片已下满但收尾失败过：直接重跑收尾，而不是傻等新分片
            finishing.insert(id)
            finish(id)
        } else {
            pump()
        }
    }

    func remove(_ id: String) {
        cancelActive(for: id)
        jobs.removeValue(forKey: id)
        if let dir = dirs.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: dir)
        }
        keyCache.removeValue(forKey: id)
        hashToID.removeValue(forKey: Self.directoryName(for: id))
        adaptiveController.removeJob(id)
        refreshAdaptiveSnapshot(force: true)
    }

    /// 重启后恢复未完成任务（递归扫描，兼容旧版本把 URL 当目录名产生的嵌套结构）
    func restore() -> [SegmentJobState] {
        let fm = FileManager.default
        let root = Self.workRoot
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }

        var stateFiles: [URL] = []
        for case let url as URL in enumerator where url.lastPathComponent == "state.json" {
            stateFiles.append(url)
        }

        var result: [SegmentJobState] = []
        for stateURL in stateFiles {
            guard let data = try? Data(contentsOf: stateURL),
                  let state = try? Self.decoder().decode(SegmentJobState.self, from: data) else { continue }
            // 注意：不能因为"分片已下满"就跳过——那通常意味着收尾失败，仍需恢复出来重新收尾

            let sourceDir = stateURL.deletingLastPathComponent()

            // 占位状态（播放列表还没解析完就被杀）：清掉占位目录，
            // 由上层按"待下载"重新开始解析，避免出现 0/0 的空任务
            if state.pendingParse == true {
                jobs.removeValue(forKey: state.id)
                dirs.removeValue(forKey: state.id)
                try? FileManager.default.removeItem(at: sourceDir)
                DiagnosticsLog.write("[下载] 清理未完成解析的占位任务 \(state.title)")
                continue
            }

            var resumed = state
            resumed.paused = true
            resumed.failure = nil
            jobs[state.id] = resumed
            dirs[state.id] = sourceDir
            hashToID[Self.directoryName(for: state.id)] = state.id
            persist(state.id)
            result.append(resumed)
        }
        return result
    }

    func state(of id: String) -> SegmentJobState? { jobs[id] }

    /// 后台唤醒时先恢复任务映射，否则回调找不到对应任务会把分片丢掉
    func prepareForBackgroundEvents() {
        guard jobs.isEmpty else { return }
        _ = restore()
    }

    /// 成功后释放内存状态（不删除磁盘目录，目录已由调用方移走）
    func release(_ id: String) {
        jobs.removeValue(forKey: id)
        dirs.removeValue(forKey: id)
        keyCache.removeValue(forKey: id)
        hashToID.removeValue(forKey: Self.directoryName(for: id))
        retries = retries.filter { !$0.key.hasPrefix("\(id)#") }
        adaptiveController.removeJob(id)
        refreshAdaptiveSnapshot(force: true)
    }

    // MARK: - 调度

    private static func host(of urlString: String) -> String {
        AdaptiveConcurrencyController.normalizeHost(URL(string: urlString)?.host ?? "")
    }

    private func pump() {
        adaptiveController.setEnabled(Self.adaptiveEnabled)
        refreshAdaptiveSnapshot()
        let adaptive = Self.adaptiveEnabled
        let now = Date()

        if adaptive {
            let globalCool = adaptiveController.globalCooldownRemaining(now: now)
            if globalCool > 0 {
                if activeTasks.isEmpty { logNoActiveIfNeeded(now: now) }
                scheduleAdaptiveWake(until: now.addingTimeInterval(globalCool))
                return
            }
        }

        if !adaptive {
            let globalLimit = Self.globalConcurrency
            let perTaskLimit = Self.perJobConcurrency
            guard activeTasks.count < globalLimit else { return }
            for (id, job) in jobs where !job.paused && job.failure == nil {
                guard !finishing.contains(id) else { continue }
                let jobActive = activeTasks.values.filter { $0.jobId == id }.count
                guard jobActive < perTaskLimit else { continue }
                let done = Set(job.completed)
                let pending = job.segmentURLs.indices.filter { !done.contains($0) && !isActive(id: id, index: $0) }
                for index in pending {
                    guard activeTasks.count < globalLimit else { return }
                    guard activeTasks.values.filter({ $0.jobId == id }).count < perTaskLimit else { break }
                    startSegment(jobId: id, index: index, urlString: job.segmentURLs[index])
                }
            }
            return
        }

        // 自适应模式：全局 / 每任务 / 按 host 三层限制
        for (id, job) in jobs where !job.paused && job.failure == nil {
            guard !finishing.contains(id) else { continue }
            adaptiveController.ensureJob(id, now: now)
            adaptiveController.setJobTitle(id, job.title)
            let jobCool = adaptiveController.jobCooldownRemaining(jobId: id, now: now)
            if jobCool > 0 {
                scheduleAdaptiveWake(until: now.addingTimeInterval(jobCool))
                continue
            }
            let done = Set(job.completed)
            let pending = job.segmentURLs.indices.filter { !done.contains($0) && !isActive(id: id, index: $0) }
            for index in pending {
                let host = Self.host(of: job.segmentURLs[index])
                adaptiveController.ensureHost(host, now: now)
                let limits = adaptiveController.limits(jobId: id, host: host, now: now)
                guard activeTasks.count < limits.global else {
                    refreshAdaptiveSnapshot(force: true)
                    return
                }
                let jobActive = activeTasks.values.filter { $0.jobId == id }.count
                if jobActive >= limits.job { break }
                let hostActive = activeTasks.values.filter { $0.host == host }.count
                if hostActive >= limits.host { continue }
                if let wake = adaptiveController.nextWakeDate(jobId: id, host: host, now: now) {
                    scheduleAdaptiveWake(until: wake)
                    continue
                }
                guard adaptiveController.tryConsumeStart(jobId: id, host: host, now: now) else {
                    if let wake = adaptiveController.nextWakeDate(jobId: id, host: host, now: now) {
                        scheduleAdaptiveWake(until: wake)
                    }
                    continue
                }
                startSegment(jobId: id, index: index, urlString: job.segmentURLs[index], host: host)
            }
        }
        logNoActiveIfNeeded(now: now)
        refreshAdaptiveSnapshot(force: false)
    }

    private func logNoActiveIfNeeded(now: Date) {
        guard Self.adaptiveEnabled, activeTasks.isEmpty else { return }
        guard now.timeIntervalSince(lastNoActiveLogAt) >= 15 else { return }
        let eligible = jobs.filter { !$0.value.paused && $0.value.failure == nil && $0.value.pendingParse != true && !finishing.contains($0.key) }
            .filter { $0.value.completed.count < $0.value.segmentURLs.count }
        guard !eligible.isEmpty else { return }
        lastNoActiveLogAt = now
        let snap = adaptiveController.snapshot(activeRequests: 0, jobTitles: jobs.mapValues { $0.title }, now: now)
        let jobText = snap.jobs.map { "\($0.label):\($0.current)/\($0.safe.map { String($0) } ?? "-")" }.joined(separator: ",")
        let hostText = snap.hosts.map { "\($0.label):\($0.current)/\($0.safe.map { String($0) } ?? "-")" }.joined(separator: ",")
        DiagnosticsLog.write("[5 并发] 无活跃请求：global=\(snap.global?.current ?? 0) 任务=\(jobText) 站点=\(hostText) 待处理任务=\(eligible.count)（检查冷却/上限/恢复闸门）")
    }

    private func scheduleAdaptiveWake(until date: Date) {
        let now = Date()
        let wait = max(0.05, date.timeIntervalSince(now) + 0.05)
        if let existing = adaptiveWakeAt, existing <= date { return }
        adaptiveWakeAt = date
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            if let cur = self.adaptiveWakeAt, abs(cur.timeIntervalSince(date)) < 0.2 {
                self.adaptiveWakeAt = nil
            }
            self.pump()
        }
    }

    private func refreshAdaptiveSnapshot(force: Bool = false) {
        let now = Date()
        if !force, now.timeIntervalSince(lastSnapshotPublishAt) < 0.2 { return }
        lastSnapshotPublishAt = now
        let titles = jobs.mapValues { $0.title }
        let snap = adaptiveController.snapshot(activeRequests: activeTasks.count,
                                               jobTitles: titles, now: now)
        if snap != adaptiveSnapshot { adaptiveSnapshot = snap }
    }

    private func isActive(id: String, index: Int) -> Bool {
        activeTasks.values.contains { $0.jobId == id && $0.index == index }
    }

    private func startSegment(jobId: String, index: Int, urlString: String, host: String? = nil) {
        guard let url = URL(string: urlString) else { return }
        let taskHost = host ?? Self.host(of: urlString)
        var request = URLRequest(url: url)
        let context = jobs[jobId]?.httpContext
        for (key, value) in HTTPRequestHeaderBuilder.headers(for: url, context: context) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let task = session.downloadTask(with: request)
        task.taskDescription = "\(Self.directoryName(for: jobId))#\(index)"
        activeTasks[task.taskIdentifier] = (jobId, index, taskHost)
        task.resume()
    }

    private func cancelActive(for id: String) {
        let prefix = "\(Self.directoryName(for: id))#"
        session.getAllTasks { tasks in
            for task in tasks where (task.taskDescription ?? "").hasPrefix(prefix) {
                task.cancel()
            }
        }
    }

    // MARK: - 落盘

    private func persist(_ id: String) {
        guard var job = jobs[id], let dir = dirs[id] else { return }
        job.updatedAt = Date()
        jobs[id] = job
        guard let data = try? Self.encoder().encode(job) else { return }
        try? data.write(to: dir.appendingPathComponent("state.json"), options: .atomic)
    }

    private func recordSegmentHash(jobId: String, index: Int, hash: String) {
        guard var job = jobs[jobId], !hash.isEmpty else { return }
        var map = job.segmentHashes ?? [:]
        map[String(index)] = hash
        job.segmentHashes = map
        jobs[jobId] = job
    }

    private func markCompleted(jobId: String, index: Int, bytes: Int64) {
        guard var job = jobs[jobId] else { return }
        if !job.completed.contains(index) {
            job.completed.append(index)
            job.completed.sort()
        }
        jobs[jobId] = job

        jobBytes[jobId, default: 0] += bytes
        var samples = speedSamples[jobId] ?? []
        samples.append((Date(), jobBytes[jobId] ?? 0))
        if samples.count > 12 { samples.removeFirst(samples.count - 12) }
        speedSamples[jobId] = samples

        // 写入节流：每 5 个分片或超过 2 秒落盘一次
        pendingWrites[jobId, default: 0] += 1
        let lastWrite = lastPersist[jobId] ?? .distantPast
        if pendingWrites[jobId, default: 0] >= 5 || Date().timeIntervalSince(lastWrite) > 2 {
            pendingWrites[jobId] = 0
            lastPersist[jobId] = Date()
            persist(jobId)
        }

        let total = job.segmentURLs.count
        let progress = total > 0 ? Double(job.completed.count) / Double(total) : 0
        onProgress?(jobId, progress)

        if job.completed.count == total, !finishing.contains(jobId) {
            finishing.insert(jobId)
            persist(jobId)
            finish(jobId)
        }
    }

    private func finish(_ jobId: String) {
        guard let dir = dirs[jobId], var job = jobs[jobId] else { return }
        DiagnosticsLog.write("[5 分片完成] \(job.completed.count)/\(job.segmentURLs.count) 累计=\(jobBytes[jobId] ?? 0)B 目录=\(dir.lastPathComponent)")

        // 插入内容识别：S1/S2 断点参数；S3 重复片段（重复投放的同参数广告）
        let dropKeyChanged = UserDefaults.standard.bool(forKey: AdFilter.dropKeyChangedKey)
        let useFingerprint = UserDefaults.standard.bool(forKey: AdFilter.fingerprintKey)
        let detectDuplicate = AdFilter.duplicateEnabled
        let discCount = job.discontinuities?.count ?? 0
        let result = AdFilter.analyze(state: job, dir: dir, dropKeyChanged: dropKeyChanged,
                                      useFingerprint: useFingerprint, detectDuplicate: detectDuplicate)
        job.excluded = result.excluded.isEmpty ? nil : result.excluded
        jobs[jobId] = job
        persist(jobId)
        if result.excluded.isEmpty {
            if discCount > 0 || detectDuplicate {
                DiagnosticsLog.write("[5 断点] 断点=\(discCount) S3重复判定=\(detectDuplicate ? "开" : "关") 未发现插入内容")
            }
        } else {
            DiagnosticsLog.write("[5 断点] 剔除 \(result.excluded.count) 个分片：\(result.descriptions.joined(separator: "，"))")
            excludedNotice = "已剔除 \(result.excluded.count) 个分片（广告段）"
        }

        do {
            let playlistURL = try LocalHLS.writePlaylist(state: job, dir: dir)
            onAllSegmentsDownloaded?(jobId, playlistURL)
        } catch {
            jobs[jobId]?.failure = error.localizedDescription
            persist(jobId)
            onFailure?(jobId, error.localizedDescription)
        }
        finishing.remove(jobId)
    }

    // MARK: - 工具

    private func downloadInitSegment(url: URL, dir: URL, context: BrowserHTTPContext?) async throws {
        var request = URLRequest(url: url)
        for (key, value) in HTTPRequestHeaderBuilder.headers(for: url, context: context) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                LocalNetworkDiagnostics.logFailure(url: url, statusCode: code, context: "init")
                throw PlaylistError.network("init 片段下载失败（\(LocalNetworkDiagnostics.httpStatusMessage(code))）")
            }
            try data.write(to: dir.appendingPathComponent("init.mp4"), options: .atomic)
        } catch let error as PlaylistError {
            throw error
        } catch {
            LocalNetworkDiagnostics.logFailure(url: url, error: error, context: "init")
            throw PlaylistError.network(LocalNetworkDiagnostics.userMessage(for: error, url: url))
        }
    }

    fileprivate func keyData(jobId: String) async throws -> Data? {
        guard let job = jobs[jobId], let keyURI = job.keyURI, let url = URL(string: keyURI) else { return nil }
        if let cached = keyCache[jobId] { return cached }
        var request = URLRequest(url: url)
        for (key, value) in HTTPRequestHeaderBuilder.headers(for: url, context: job.httpContext) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        DiagnosticsLog.write("[3 密钥] 请求 \(keyURI) 状态=\(status) 字节数=\(data.count) 头=\(DiagnosticsLog.hexPrefix(data))")
        guard (200..<300).contains(status), data.count == 16 else {
            throw PlaylistError.network("获取解密密钥失败（HTTP \(status)，返回 \(data.count) 字节）")
        }
        keyCache[jobId] = data
        return data
    }

    fileprivate func iv(for jobId: String, index: Int) -> Data {
        if let encoded = jobs[jobId]?.keyIV, let data = Data(base64Encoded: encoded), data.count == 16 {
            return data
        }
        let sequence = (jobs[jobId]?.mediaSequence ?? 0) + index
        return PlaylistParser.defaultIV(sequence: sequence)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - URLSession 回调

extension SegmentRunner: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let description = downloadTask.taskDescription ?? ""
        let parts = description.split(separator: "#")
        guard parts.count == 2,
              let index = Int(parts[1]) else { return }
        let hash = String(parts[0])

        // 先检查 HTTP 状态：429/503/403/5xx 等返回的错误页不能当分片写盘
        let httpStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        if httpStatus != 0, !(200...299).contains(httpStatus) {
            let retryAfterText = (downloadTask.response as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "Retry-After")
            let retryAfter = Self.parseRetryAfter(retryAfterText)
            Task { @MainActor in
                guard let jobId = self.hashToID[hash] else { return }
                self.handleFailure(jobId: jobId,
                                   index: index,
                                   message: "HTTP \(httpStatus)（分片下载被拒绝）",
                                   taskId: downloadTask.taskIdentifier,
                                   status: httpStatus,
                                   retryAfter: retryAfter)
            }
            return
        }

        // 系统给的临时文件只在本次回调内有效，必须先同步搬走，之后才能异步处理
        let staging: URL
        do {
            let fm = FileManager.default
            let target = fm.temporaryDirectory.appendingPathComponent("plane-seg-\(UUID().uuidString).bin")
            try fm.moveItem(at: location, to: target)
            staging = target
        } catch {
            Task { @MainActor in
                guard let jobId = self.hashToID[hash] else { return }
                self.handleFailure(jobId: jobId,
                                   index: index,
                                   message: "临时文件已失效：\(error.localizedDescription)",
                                   taskId: downloadTask.taskIdentifier)
            }
            return
        }

        Task {
            guard let jobId = await MainActor.run(body: { self.hashToID[hash] }) else {
                DiagnosticsLog.write("[4 分片] 未找到任务映射 hash=\(hash) 已丢弃该分片")
                try? FileManager.default.removeItem(at: staging)
                return
            }
            let dir = await MainActor.run { self.dirs[jobId] }
            guard let dir else {
                try? FileManager.default.removeItem(at: staging)
                return
            }
            let key = try? await self.keyData(jobId: jobId)
            let iv = await MainActor.run { self.iv(for: jobId, index: index) }

            do {
                // 解密与写盘放在后台执行，避免阻塞主线程（并发高时这是主要瓶颈）
                var data = try Data(contentsOf: staging, options: .mappedIfSafe)
                try? FileManager.default.removeItem(at: staging)
                let rawPrefix = DiagnosticsLog.hexPrefix(data)
                let rawCount = data.count

                if let key {
                    guard let plain = MediaCrypto.decrypt(data: data, key: key, iv: iv) else {
                        DiagnosticsLog.write("[4 分片] #\(index) 解密失败 原始=\(rawCount)B 头=\(rawPrefix)")
                        throw PlaylistError.network("分片解密失败")
                    }
                    data = plain
                }
                if index < 3 {
                    DiagnosticsLog.write("[4 分片] #\(index) 原始=\(rawCount)B 解前头=\(rawPrefix) 解后=\(data.count)B 头=\(DiagnosticsLog.hexPrefix(data)) key=\(key == nil ? "无" : "有")")
                }
                let fileURL = dir.appendingPathComponent(String(format: "seg-%06d.ts", index))
                try data.write(to: fileURL, options: .atomic)
                let bytes = Int64(data.count)
                // 记录分片内容哈希（用于重复片段广告判定）
                let digest = MediaCrypto.sha256Hex(data)

                await MainActor.run {
                    let segURL: String
                    if let urls = self.jobs[jobId]?.segmentURLs, index >= 0, index < urls.count {
                        segURL = urls[index]
                    } else {
                        segURL = ""
                    }
                    let host = self.activeTasks[downloadTask.taskIdentifier]?.host ?? Self.host(of: segURL)
                    self.activeTasks.removeValue(forKey: downloadTask.taskIdentifier)
                    self.retries.removeValue(forKey: "\(jobId)#\(index)")
                    self.recordSegmentHash(jobId: jobId, index: index, hash: digest)
                    self.markCompleted(jobId: jobId, index: index, bytes: bytes)
                    self.adaptiveController.setEnabled(Self.adaptiveEnabled)
                    self.adaptiveController.setJobTitle(jobId, self.jobs[jobId]?.title)
                    self.adaptiveController.recordSuccess(jobId: jobId, host: host, bytes: bytes)
                    self.refreshAdaptiveSnapshot(force: true)
                    self.pump()
                }
            } catch {
                await MainActor.run {
                    self.handleFailure(jobId: jobId,
                                       index: index,
                                       message: error.localizedDescription,
                                       taskId: downloadTask.taskIdentifier)
                }
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let description = task.taskDescription ?? ""
        let parts = description.split(separator: "#")
        guard parts.count == 2, let index = Int(parts[1]) else { return }
        let hash = String(parts[0])
        let requestURL = task.currentRequest?.url ?? task.originalRequest?.url
        let mappedMessage: String
        if let requestURL {
            LocalNetworkDiagnostics.logFailure(url: requestURL, error: error, context: "segment")
            mappedMessage = LocalNetworkDiagnostics.userMessage(for: error, url: requestURL)
        } else {
            mappedMessage = error.localizedDescription
        }

        Task { @MainActor in
            if (error as NSError).code == NSURLErrorCancelled {
                self.activeTasks.removeValue(forKey: task.taskIdentifier)
                return
            }
            guard let jobId = self.hashToID[hash] else { return }
            self.handleFailure(jobId: jobId, index: index, message: mappedMessage, taskId: task.taskIdentifier)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            Self.backgroundCompletion?()
            Self.backgroundCompletion = nil
        }
    }

    static var backgroundCompletion: (() -> Void)?
}

private extension SegmentRunner {
    func handleFailure(jobId: String, index: Int, message: String, taskId: Int,
                       status: Int = 0, retryAfter: TimeInterval? = nil) {
        let segURL: String
        if let urls = jobs[jobId]?.segmentURLs, index >= 0, index < urls.count {
            segURL = urls[index]
        } else {
            segURL = ""
        }
        let host = activeTasks[taskId]?.host ?? Self.host(of: segURL)
        activeTasks.removeValue(forKey: taskId)
        let key = "\(jobId)#\(index)"
        let attempt = (retries[key] ?? 0) + 1
        retries[key] = attempt

        DiagnosticsLog.write("[! 分片失败] #\(index) 第\(attempt)次 \(message)")
        adaptiveController.setEnabled(Self.adaptiveEnabled)
        adaptiveController.setJobTitle(jobId, jobs[jobId]?.title)
        adaptiveController.recordFailure(jobId: jobId, host: host, status: status,
                                         retryAfter: retryAfter, now: Date())
        refreshAdaptiveSnapshot(force: true)

        if attempt > Self.maxRetry {
            jobs[jobId]?.failure = "分片 \(index + 1) 下载失败：\(message)"
            if let id = jobs[jobId]?.id { persist(id) }
            onFailure?(jobId, jobs[jobId]?.failure ?? message)
            return
        }

        let base = min(8.0, pow(2.0, Double(attempt - 1)))
        let retryWait = min(60.0, max(0, retryAfter ?? 0))
        let jitter = Double.random(in: 0.85...1.15)
        let stagger = Double.random(in: 0...2.0)
        var delay = max(base, retryWait) * jitter + stagger
        if Self.adaptiveEnabled {
            let cool = adaptiveController.cooldownRemaining(jobId: jobId, host: host, now: Date())
            delay = max(delay, min(60.0, max(0, cool)))
        }
        delay = min(60.0, max(0.5, delay))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let job = self.jobs[jobId], !job.paused, job.failure == nil else { return }
            self.pump()
        }
    }
}
