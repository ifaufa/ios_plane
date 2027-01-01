import Foundation
import AVFoundation
import QuartzCore

struct DownloadTaskInfo: Identifiable, Equatable {
    let id: String            // 以源 URL 字符串作为标识
    let url: URL
    var title: String
    var progress: Double      // 0...1
    var status: Status
    /// 进度长时间无变化
    var stalled: Bool = false
    /// 继续后进度回退，说明该源不支持断点续传
    var restartedFromZero: Bool = false
    /// 实时下载速度（字节/秒）
    var speed: Double = 0
    /// 编码预检结果（支持 / 不支持 / 未知）
    var codecStatus: String? = nil

    enum Status: Equatable {
        case queued
        case downloading
        case paused
        case failed(String)
        /// 失败后等待自动重试（次数 1...3，附带最后一次失败原因）
        case retrying(Int, String)

        var isActive: Bool { self == .downloading }
    }
}

/// 追更自动下载来源（随任务持久化，下载成功入库时写回视频条目）
struct DownloadOrigin: Codable, Equatable {
    var followItemID: UUID
    var episode: Int
}

@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()
    static var backgroundCompletionHandler: (() -> Void)?

    /// 同时下载上限，超出后排队
    static let maxConcurrentKey = "downloads.maxConcurrent"

    /// 同时下载的任务数（1–5，默认 5）
    var maxConcurrent: Int {
        let value = UserDefaults.standard.integer(forKey: Self.maxConcurrentKey)
        return value <= 0 ? 5 : min(5, max(1, value))
    }
    /// 进度停滞多少秒判定为卡住
    /// 卡住判定：基础 45 秒，按最近分片耗时自适应放大
    let stallBaseTimeout: CFTimeInterval = 45

    weak var library: VideoLibrary?
    @Published private(set) var tasks: [DownloadTaskInfo] = []

    /// 下载引擎：默认分片（可断点续传），可在设置里切回系统引擎
    static let engineKey = "download.engine"
    var useSegmentEngine: Bool {
        (UserDefaults.standard.string(forKey: Self.engineKey) ?? "segment") == "segment"
    }

    private var pending: [(url: URL, title: String)] = []
    /// 因并发上限被挂起的"已有分片任务"（恢复而非重建，避免丢进度）
    private var pendingSegmentResume: [String] = []
    /// 批量停止中：暂停单个任务时禁止自动推进队列，避免 stopAll 期间启动新任务造成孤儿下载
    private var isBatchStopping = false
    private var pendingTitles: [String: String] = [:]
    private var durations: [String: Double] = [:]
    private var progressMarks: [String: CFTimeInterval] = [:]
    private var progressHistory: [String: [CFTimeInterval]] = [:]
    /// 继续下载时记录的基线进度，用于判断是否从头开始
    private var resumeBaseline: [String: Double] = [:]
    private var stallTimer: Timer?
    private var speedTimer: Timer?

    private lazy var session: AVAssetDownloadURLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "com.local.planem3u8.downloads")
        return AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: self, delegateQueue: .main)
    }()

    // MARK: - 任务清单持久化（防止重启后任务丢失）

    /// 重启后是否自动继续未完成的下载
    static let autoResumeKey = "downloads.autoResume"

    /// 任务清单落地文件（与视频库台账同级，便于备份）
    private static var downloadsStoreURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("downloads.json")
    }

    private struct PersistedTask: Codable {
        var id: String
        var url: String
        var title: String
        var status: String          // queued / downloading / paused / failed
        var codecStatus: String?
        var failure: String?
        var addedAt: Date
        /// 是否由用户主动暂停（只有 true 才在重启后保持暂停）
        var pausedByUser: Bool? = nil
        /// 追更自动下载来源
        var origin: DownloadOrigin? = nil
        /// 浏览器检测/下载共用的请求上下文（可选，旧数据缺失解码为 nil）
        var httpContext: BrowserHTTPContext? = nil
        /// 可刷新来源描述（可选，旧数据缺失解码为 nil）
        var sourceInfo: DownloadSourceInfo? = nil
    }

    /// 追更自动下载来源（按任务 id 记录，完成/移出时清理）
    private var origins: [String: DownloadOrigin] = [:]
    /// 浏览器请求上下文（按任务 id 记录，完成/移出时清理）
    private var httpContexts: [String: BrowserHTTPContext] = [:]
    /// 来源描述（按任务 id 记录，用于签名过期刷新）
    private var sourceInfos: [String: DownloadSourceInfo] = [:]
    /// 自动刷新链接中的任务
    private var autoRefreshInFlight: Set<String> = []
    /// 上次自动刷新时间（避免短时间循环刷新）
    private var autoRefreshLastAttempt: [String: Date] = [:]

    /// 指定追更集是否已有对应下载任务（排队/下载/暂停/失败均算）
    func hasTask(followItemID: UUID, episode: Int) -> Bool {
        tasks.contains { task in
            guard let origin = origins[task.id] else { return false }
            return origin.followItemID == followItemID && origin.episode == episode
        }
    }

    /// 用户主动暂停的任务 id（重启后保持暂停，不被自动续传覆盖）
    private var pausedByUserIDs: Set<String> = []

    private static func statusText(_ status: DownloadTaskInfo.Status) -> String {
        switch status {
        case .queued: return "排队"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .failed: return "失败"
        case .retrying(let attempt, _): return "等待重试(\(attempt)/3)"
        }
    }

    private func statusLabel(_ status: DownloadTaskInfo.Status) -> String {
        switch status {
        case .queued: return "queued"
        case .downloading: return "downloading"
        case .paused: return "paused"
        case .failed(let message): return "failed(\(message))"
        case .retrying(let attempt, let message): return "retrying(\(attempt)/3:\(message))"
        }
    }

    /// 任务添加时间（用于恢复后排序）
    private var addedAt: [String: Date] = [:]
    private var persistWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        wireSegmentEngine()
        Task { @MainActor in
            self.restoreTaskList()
        }
    }

    /// 恢复：清单 → 分片引擎进度 → 系统引擎后台任务 → 自动续传
    private func restoreTaskList() {
        let persisted = Self.loadPersisted()
        let autoResume = (UserDefaults.standard.object(forKey: Self.autoResumeKey) as? Bool) ?? true

        // ① 先按清单恢复全部任务（保证数量不丢）
        //    关键：只有「用户主动暂停」才保持暂停，其余一律按待下载处理（由 autoResume 决定是否继续）
        for p in persisted {
            guard let url = URL(string: p.url) else { continue }
            if let origin = p.origin { origins[p.id] = origin }
            if let context = p.httpContext { httpContexts[p.id] = context }
            if let info = p.sourceInfo { sourceInfos[p.id] = info }
            if sourceInfos[p.id] == nil, let context = p.httpContext {
                let derived = DownloadSourceInfo.make(url: url, context: context)
                if derived.pageKey != nil || derived.mediaKey != nil {
                    sourceInfos[p.id] = derived
                    DiagnosticsLog.write("[匹配] 恢复任务来源信息 title=\(p.title) pageAliases=\(derived.pageAliases.sorted()) mediaKey=\(derived.mediaKey ?? "-")")
                }
            }
            guard !tasks.contains(where: { $0.id == p.id }) else { continue }
            addedAt[p.id] = p.addedAt
            let userPaused = p.pausedByUser ?? (p.status == "paused")
            var status: DownloadTaskInfo.Status = .queued
            if userPaused {
                status = .paused
                pausedByUserIDs.insert(p.id)
            } else if p.status == "failed" {
                status = .failed(p.failure ?? "下载失败")
            } else {
                status = .queued
            }
            tasks.append(DownloadTaskInfo(id: p.id, url: url, title: p.title, progress: 0,
                                          status: status, codecStatus: p.codecStatus))
            DiagnosticsLog.write("[下载] 恢复 任务=" + p.title
                                 + " 清单状态=" + p.status
                                 + " 用户暂停=" + String(userPaused)
                                 + " → 采用=" + Self.statusText(status))
        }

        // ② 分片引擎的真实进度
        let jobs = SegmentRunner.shared.restore()
        for job in jobs {
            if let context = job.httpContext, httpContexts[job.id] == nil {
                httpContexts[job.id] = context
            }
            if let info = job.sourceInfo, sourceInfos[job.id] == nil {
                sourceInfos[job.id] = info
            }
            if sourceInfos[job.id] == nil, let context = job.httpContext, let url = URL(string: job.sourceURL) {
                let derived = DownloadSourceInfo.make(url: url, context: context)
                if derived.pageKey != nil || derived.mediaKey != nil {
                    sourceInfos[job.id] = derived
                    DiagnosticsLog.write("[匹配] 从分片状态恢复来源信息 title=\(job.title) pageAliases=\(derived.pageAliases.sorted()) mediaKey=\(derived.mediaKey ?? "-")")
                }
            }
            let progress = Double(job.completed.count) / Double(max(1, job.segmentURLs.count))
            if let index = tasks.firstIndex(where: { $0.id == job.id }) {
                noteProgress(id: tasks[index].id, progress: progress)
                if tasks[index].status != .paused, !isFailed(tasks[index].status) {
                    tasks[index].status = .queued
                }
                if tasks[index].title.isEmpty { tasks[index].title = job.title }
            } else if let url = URL(string: job.sourceURL) {
                tasks.append(DownloadTaskInfo(id: job.id, url: url, title: job.title,
                                              progress: progress, status: .queued))
            }
        }

        // ③ 系统引擎仍在后台跑的任务
        Task { @MainActor in
            let all = (try? await self.session.allTasks) ?? []
            for case let task as AVAssetDownloadTask in all {
                guard let desc = task.taskDescription, let url = URL(string: desc) else { continue }
                if !self.tasks.contains(where: { $0.id == desc }) {
                    self.tasks.append(DownloadTaskInfo(id: desc, url: url, title: url.lastPathComponent,
                                                       progress: 0, status: .downloading))
                }
            }

            // ④ 自动续传：只续「原本在下载 / 排队中」的；用户主动暂停或失败的保持不变
            if autoResume {
                for task in self.tasks where task.status == .queued {
                    if SegmentRunner.shared.state(of: task.id) != nil {
                        if !self.pendingSegmentResume.contains(task.id) {
                            self.pendingSegmentResume.append(task.id)
                        }
                    } else if !self.pending.contains(where: { $0.url.absoluteString == task.id }) {
                        self.pending.append((task.url, task.title))
                    }
                }
            } else {
                // 关闭自动续传：把"待开始"还原成"已暂停"，让用户手动点继续
                for index in self.tasks.indices where self.tasks[index].status == .queued {
                    self.tasks[index].status = .paused
                }
            }

            self.startNextIfNeeded()
            self.startStallMonitor()
            self.startSpeedMonitor()
            self.persistNow()
            DiagnosticsLog.write("[下载] 恢复任务 清单=\(persisted.count) 分片=\(jobs.count) 系统=\(all.count) 当前=\(self.tasks.count) 自动续传=\(autoResume)")
        }
    }

    // MARK: - 清单读写

    private static func loadPersisted() -> [PersistedTask] {
        guard let data = try? Data(contentsOf: downloadsStoreURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([PersistedTask].self, from: data)) ?? []
    }

    /// 立即落盘（添加/删除等关键操作后调用）
    private func persistNow() {
        persistWorkItem?.cancel()
        persistWorkItem = nil
        var list: [PersistedTask] = []
        list.reserveCapacity(tasks.count)
        for task in tasks {
            var statusText = "queued"
            var failure: String?
            switch task.status {
            case .queued: statusText = "queued"
            case .downloading: statusText = "downloading"
            case .paused: statusText = "paused"
            case .failed(let message): statusText = "failed"; failure = message
            case .retrying(_, let message): statusText = "failed"; failure = message
            }
            let at = addedAt[task.id] ?? Date()
            list.append(PersistedTask(id: task.id, url: task.url.absoluteString, title: task.title,
                                      status: statusText, codecStatus: task.codecStatus,
                                      failure: failure, addedAt: at,
                                      pausedByUser: pausedByUserIDs.contains(task.id),
                                      origin: origins[task.id],
                                      httpContext: httpContexts[task.id],
                                      sourceInfo: sourceInfos[task.id]))
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(list) else { return }
        try? data.write(to: Self.downloadsStoreURL, options: [.atomic])
    }

    /// 延迟落盘（状态/进度频繁变化时用，避免频繁写盘）
    /// 已排队的写入不会被反复取消，保证"高频更新"下也能真正落盘一次
    private func persistSoon() {
        guard persistWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.persistWorkItem = nil
                self?.persistNow()
            }
        }
        persistWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func startSpeedMonitor() {
        speedTimer?.invalidate()
        speedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshSpeeds() }
        }
    }

    private func refreshSpeeds() {
        for task in tasks where task.status.isActive {
            let speed = SegmentRunner.shared.speed(of: task.id)
            update(task.id) { $0.speed = speed }
        }
    }

    var activeCount: Int {
        tasks.filter { $0.status.isActive }.count
    }

    // MARK: - 用户操作

    func start(url: URL, title: String, codecStatus: String? = nil,
               origin: DownloadOrigin? = nil,
               httpContext: BrowserHTTPContext? = nil,
               sourceInfo: DownloadSourceInfo? = nil) {
        let id = url.absoluteString
        let newInfo = sourceInfo ?? DownloadSourceInfo.make(url: url, context: httpContext)
        if httpContext != nil || !newInfo.pageAliases.isEmpty {
            DiagnosticsLog.write("[匹配] 新候选 url=\(url.absoluteString.prefix(160)) pageAliases=\(newInfo.pageAliases.sorted()) mediaKey=\(newInfo.mediaKey ?? "-")")
        }
        if tasks.contains(where: { $0.id == id }) {
            // 同 URL 任务已存在（例如手动补下中）：若窗口需要归属，补上来源
            var changed = false
            if let origin, origins[id] == nil {
                origins[id] = origin
                changed = true
            }
            if let httpContext, httpContexts[id] == nil {
                httpContexts[id] = httpContext
                changed = true
            }
            if sourceInfos[id] == nil, newInfo.pageKey != nil || newInfo.mediaKey != nil {
                sourceInfos[id] = newInfo
                changed = true
            }
            if changed { persistNow() }
            return
        }

        // 同页面/同媒体路径的新签名链接：若旧任务处于失败/暂停，刷新旧任务续传而非新建
        if let matched = matchingRefreshTarget(excluding: id, info: newInfo) {
            let oldInfo = sourceInfos[matched.id]
            if let httpContext { httpContexts[matched.id] = httpContext }
            sourceInfos[matched.id] = mergedSourceInfo(old: oldInfo, new: newInfo)
            DiagnosticsLog.write("[匹配] 命中旧任务，刷新续传 title=\(matched.title) oldMedia=\(oldInfo?.mediaKey ?? "-") newMedia=\(newInfo.mediaKey ?? "-") oldAliases=\(oldInfo?.pageAliases.sorted() ?? []) newAliases=\(newInfo.pageAliases.sorted())")
            update(matched.id) { $0.status = .failed("链接已更新，正在刷新续传…"); $0.stalled = false }
            cancelScheduledRetry(id: matched.id)
            retryAttempts.removeValue(forKey: matched.id)
            Task { @MainActor in
                _ = await self.refreshTaskSource(id: matched.id, newURL: url, newContext: httpContext)
            }
            return
        }

        if let origin {
            origins[id] = origin
        } else {
            origins.removeValue(forKey: id)
        }
        if let httpContext {
            httpContexts[id] = httpContext
        } else {
            httpContexts.removeValue(forKey: id)
        }
        sourceInfos[id] = newInfo
        addedAt[id] = Date()
        pausedByUserIDs.remove(id)
        if activeCount < maxConcurrent {
            begin(url: url, title: title)
            update(id) { $0.codecStatus = codecStatus }
        } else {
            pending.append((url, title))
            tasks.append(DownloadTaskInfo(id: id, url: url, title: title, progress: 0,
                                          status: .queued, codecStatus: codecStatus))
        }
        // 关键：添加即落盘，避免"加了任务还没开始就重启"导致任务消失
        persistNow()
    }

    // MARK: - 来源刷新（签名过期）

    private func mergedSourceInfo(old: DownloadSourceInfo?, new: DownloadSourceInfo) -> DownloadSourceInfo {
        var result = new
        if result.pageKey == nil { result.pageKey = old?.pageKey }
        if result.pageURL == nil { result.pageURL = old?.pageURL }
        if result.topPageURL == nil { result.topPageURL = old?.topPageURL }
        if result.mediaKey == nil { result.mediaKey = old?.mediaKey }
        var aliases = Set<String>()
        if let old { aliases.formUnion(old.pageAliases) }
        aliases.formUnion(result.pageAliases)
        let covered = Set([
            DownloadSourceInfo.normalizedKey(result.pageKey),
            DownloadSourceInfo.normalizedKey(result.pageURL),
            DownloadSourceInfo.normalizedKey(result.topPageURL)
        ].compactMap { $0 })
        let extras = aliases.subtracting(covered).sorted()
        result.extraPageAliases = extras.isEmpty ? nil : extras
        return result
    }

    private func matchingRefreshTarget(excluding id: String, info: DownloadSourceInfo) -> DownloadTaskInfo? {
        let newAliases = info.pageAliases
        let newMedia = info.mediaKey
        guard !newAliases.isEmpty else {
            DiagnosticsLog.write("[匹配] 新候选缺少页面身份，无法匹配旧任务 mediaKey=\(newMedia ?? "-")")
            return nil
        }
        var best: (task: DownloadTaskInfo, score: Int, reason: String)?
        var evaluated = 0
        for task in tasks where task.id != id {
            evaluated += 1
            let statusOK: Bool
            let statusReason: String
            switch task.status {
            case .failed:
                statusOK = true
                statusReason = "状态=failed"
            case .paused:
                statusOK = true
                statusReason = "状态=paused"
            case .retrying(let attempt, _):
                statusOK = true
                statusReason = "状态=retrying(\(attempt)/3)"
            case .queued:
                let inPending = pending.contains(where: { $0.url.absoluteString == task.id })
                    || pendingSegmentResume.contains(task.id)
                statusOK = !inPending
                statusReason = inPending ? "状态=queued(正常排队中)" : "状态=queued(孤立排队，疑似旧版重试bug)"
            case .downloading:
                statusOK = false
                statusReason = "状态=downloading(下载中)"
            }
            guard statusOK else {
                DiagnosticsLog.write("[匹配] 跳过 title=\(task.title) 原因=\(statusReason)")
                continue
            }
            guard let old = sourceInfos[task.id] else {
                DiagnosticsLog.write("[匹配] 跳过 title=\(task.title) 原因=旧任务无来源信息(sourceInfo)")
                continue
            }
            let oldAliases = old.pageAliases
            let overlap = oldAliases.intersection(newAliases)
            guard !overlap.isEmpty else {
                DiagnosticsLog.write("[匹配] 跳过 title=\(task.title) 原因=页面别名无交集 old=\(oldAliases.sorted()) new=\(newAliases.sorted())")
                continue
            }
            var score = 10 + overlap.count * 5
            var reasons: [String] = ["页面别名交集=\(overlap.sorted())"]
            if let oldMedia = old.mediaKey, let newMedia, oldMedia == newMedia {
                score += 100
                reasons.append("mediaKey相同")
            } else if let oldMedia = old.mediaKey, let newMedia, oldMedia != newMedia {
                reasons.append("mediaKey不同(old=\(oldMedia) new=\(newMedia))，按页面匹配并交由内容校验")
            } else {
                reasons.append("mediaKey缺失")
            }
            if case .failed = task.status {
                score += 3
            } else if case .retrying = task.status {
                score += 2
            }
            reasons.append(statusReason)
            let reason = reasons.joined(separator: " ")
            DiagnosticsLog.write("[匹配] 候选 title=\(task.title) score=\(score) \(reason)")
            if best == nil || score > best!.score {
                best = (task, score, reason)
            } else if score == best!.score {
                DiagnosticsLog.write("[匹配] 同分候选：当前保留先匹配到的 title=\(best!.task.title) score=\(score)")
            }
        }
        if evaluated == 0 {
            DiagnosticsLog.write("[匹配] 没有其他旧任务可匹配")
        }
        if let best {
            DiagnosticsLog.write("[匹配] 命中 title=\(best.task.title) score=\(best.score) 依据=\(best.reason)")
            return best.task
        }
        DiagnosticsLog.write("[匹配] 未命中任何旧任务 newAliases=\(newAliases.sorted()) newMedia=\(newMedia ?? "-")")
        return nil
    }

    private static func isExpiryMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("http 401") || lower.contains("http 403")
            || lower.contains("http 404") || lower.contains("http 410")
            || lower.contains("过期") || lower.contains("expired")
            || lower.contains("forbidden") || lower.contains("签名")
    }

    private func shouldAttemptAutoRefresh(id: String, message: String) -> Bool {
        guard useSegmentEngine else { return false }
        guard !autoRefreshInFlight.contains(id) else { return false }
        guard Self.isExpiryMessage(message) else { return false }
        guard let info = sourceInfos[id],
              let page = info.topPageURL ?? info.pageURL, !page.isEmpty,
              URL(string: page) != nil else { return false }
        if let last = autoRefreshLastAttempt[id], Date().timeIntervalSince(last) < 30 { return false }
        return true
    }

    private func attemptAutoRefresh(id: String) {
        guard let task = tasks.first(where: { $0.id == id }),
              let info = sourceInfos[id],
              let pageString = info.topPageURL ?? info.pageURL,
              let pageURL = URL(string: pageString) else { return }
        autoRefreshInFlight.insert(id)
        autoRefreshLastAttempt[id] = Date()
        update(id) {
            if case .failed = $0.status {
                $0.status = .failed("链接可能已过期，正在刷新链接…")
            }
        }
        DiagnosticsLog.write("[续传刷新] 检测到链接可能过期，尝试自动刷新源：" + task.title)
        let context = httpContexts[id]
        Task { @MainActor in
            let result = await MediaSourceRefresher.refresh(pageURL: pageURL, context: context)
            self.autoRefreshInFlight.remove(id)
            guard self.tasks.contains(where: { $0.id == id }) else { return }
            if let result {
                DiagnosticsLog.write("[续传刷新] 自动获取到新链接，开始刷新续传")
                let ok = await self.refreshTaskSource(id: id, newURL: result.0, newContext: result.1)
                if !ok { self.startNextIfNeeded() }
            } else {
                self.update(id) {
                    $0.status = .failed("链接已过期，自动刷新链接失败；请在浏览器重新打开原页面提取新链接")
                }
                self.persistNow()
                self.startNextIfNeeded()
                DiagnosticsLog.write("[续传刷新] 自动刷新失败：" + task.title)
            }
        }
    }

    /// 刷新已有任务链接：有分片状态时保留已完成分片；无状态时用新链接重新开始
    @discardableResult
    private func refreshTaskSource(id: String, newURL: URL, newContext: BrowserHTTPContext?) async -> Bool {
        guard let task = tasks.first(where: { $0.id == id }) else { return false }
        let oldInfo = sourceInfos[id]
        let newInfo = DownloadSourceInfo.make(url: newURL, context: newContext)
        DiagnosticsLog.write("[续传刷新] 开始刷新 title=\(task.title) oldMedia=\(oldInfo?.mediaKey ?? "-") newMedia=\(newInfo.mediaKey ?? "-") oldAliases=\(oldInfo?.pageAliases.sorted() ?? []) newAliases=\(newInfo.pageAliases.sorted()) hasContext=\(newContext != nil)")
        if let newContext { httpContexts[id] = newContext }
        sourceInfos[id] = mergedSourceInfo(old: oldInfo, new: newInfo)
        autoRefreshLastAttempt[id] = Date()
        let hasState = SegmentRunner.shared.state(of: id) != nil
        do {
            if hasState {
                try await SegmentRunner.shared.refreshSource(id: id, playlistURL: newURL,
                                                              httpContext: newContext,
                                                              sourceInfo: sourceInfos[id])
                if let state = SegmentRunner.shared.state(of: id), !state.segmentURLs.isEmpty {
                    noteProgress(id: id, progress: Double(state.completed.count) / Double(state.segmentURLs.count))
                }
            } else {
                if !useSegmentEngine {
                    throw PlaylistError.network("系统引擎任务不支持刷新链接，请切换为分片引擎")
                }
                SegmentRunner.shared.start(id: id, title: task.title, url: newURL,
                                           httpContext: newContext,
                                           sourceInfo: sourceInfos[id])
            }
            update(id) { $0.status = .downloading; $0.stalled = false }
            pausedByUserIDs.remove(id)
            cancelScheduledRetry(id: id)
            retryAttempts.removeValue(forKey: id)
            persistNow()
            DiagnosticsLog.write("[续传刷新] 任务已恢复下载：" + task.title)
            return true
        } catch {
            update(id) { $0.status = .failed("刷新链接失败：\(error.localizedDescription)") }
            persistNow()
            DiagnosticsLog.write("[续传刷新] 刷新失败：\(error.localizedDescription)")
            return false
        }
    }

    // MARK: - 全部开始 / 全部停止

    /// 是否存在可恢复（暂停/失败/等待重试）的任务
    var hasResumableTasks: Bool {
        tasks.contains { $0.status == .paused || isFailed($0.status) || isRetrying($0.status) }
    }

    /// 是否存在正在下载、排队或等待重试的任务
    var hasRunningTasks: Bool {
        tasks.contains {
            switch $0.status {
            case .downloading, .queued, .retrying: return true
            default: return false
            }
        }
    }

    /// 全部开始：恢复所有暂停/失败/等待重试任务，其余保持排队
    func startAll() {
        let snapshot = tasks
        var resumed = 0
        for task in snapshot where task.status == .paused || isFailed(task.status) || isRetrying(task.status) {
            resume(task)
            resumed += 1
        }
        SegmentRunner.shared.resetAdaptiveSpeedTracking()
        DiagnosticsLog.write("[下载] 全部开始 恢复=" + String(resumed) + " 条 活跃=" + String(activeCount))
    }

    /// 全部停止：暂停所有正在下载、排队与等待重试的任务（批量期间不推进队列，避免启动孤儿任务）
    func stopAll() {
        let snapshot = tasks
        var paused = 0
        isBatchStopping = true
        for task in snapshot where task.status == .downloading || task.status == .queued || isRetrying(task.status) {
            pause(task, scheduleNext: false)
            paused += 1
        }
        // 清空待启动队列的残留（队列中任务已在上面暂停并从队列移除）
        pending.removeAll()
        pendingSegmentResume.removeAll()
        isBatchStopping = false
        persistNow()
        SegmentRunner.shared.resetAdaptiveSpeedTracking()
        DiagnosticsLog.write("[下载] 全部停止 暂停=" + String(paused) + " 条 活跃=" + String(activeCount))
    }
    /// 统一进度更新入口：任何进度前进都应清除"卡住"标记
    func noteProgress(id: String, progress: Double) {
        let now = CACurrentMediaTime()
        let oldProgress = tasks.first(where: { $0.id == id })?.progress ?? 0
        if progress > oldProgress + 0.0001 {
            retryAttempts.removeValue(forKey: id)
        }
        progressMarks[id] = now
        var history = progressHistory[id] ?? []
        history.append(now)
        if history.count > 6 { history.removeFirst(history.count - 6) }
        progressHistory[id] = history
        if tasks.first(where: { $0.id == id })?.stalled == true {
            DiagnosticsLog.write("[下载] 恢复进度 → 清除卡住标记")
        }
        update(id) { $0.progress = progress; $0.stalled = false }
    }

    func pause(_ info: DownloadTaskInfo) {
        pause(info, scheduleNext: true)
    }

    private func pause(_ info: DownloadTaskInfo, scheduleNext: Bool) {
        pausedByUserIDs.insert(info.id)
        cancelScheduledRetry(id: info.id)
        retryAttempts.removeValue(forKey: info.id)
        // 无论当前状态，先从两个待启动队列移除
        pending.removeAll { $0.url.absoluteString == info.id }
        pendingSegmentResume.removeAll { $0 == info.id }

        if SegmentRunner.shared.state(of: info.id) != nil {
            SegmentRunner.shared.pause(info.id)
            update(info.id) { $0.status = .paused; $0.stalled = false }
            DiagnosticsLog.write("[下载] 暂停任务 \(info.title) 活跃=\(activeCount)/\(maxConcurrent) 批量=\(isBatchStopping)")
            if scheduleNext && !isBatchStopping {
                persistNow()
                startNextIfNeeded()
            }
            return
        }
        switch info.status {
        case .queued, .retrying:
            update(info.id) { $0.status = .paused }
        case .downloading:
            update(info.id) { $0.status = .paused; $0.stalled = false }
            progressMarks.removeValue(forKey: info.id)
            cancelSessionTask(id: info.id)
        case .paused, .failed:
            break
        }
        DiagnosticsLog.write("[下载] 暂停任务 \(info.title) 活跃=\(activeCount)/\(maxConcurrent) 批量=\(isBatchStopping)")
        if scheduleNext && !isBatchStopping {
            persistNow()
            startNextIfNeeded()
        }
    }

    func resume(_ info: DownloadTaskInfo) {
        guard info.status == .paused || isFailed(info.status) || isRetrying(info.status) else { return }
        cancelScheduledRetry(id: info.id)
        retryAttempts.removeValue(forKey: info.id)
        pausedByUserIDs.remove(info.id)
        resumeBaseline[info.id] = info.progress
        update(info.id) { $0.status = .queued; $0.stalled = false }
        startResume(id: info.id, url: info.url, title: info.title)
    }

    /// 真正把任务送入分片恢复或待启动队列（供手动恢复与自动重试共用）
    private func startResume(id: String, url: URL, title: String) {
        if SegmentRunner.shared.state(of: id) != nil {
            if activeCount < maxConcurrent {
                SegmentRunner.shared.resume(id)
                update(id) { $0.status = .downloading; $0.stalled = false }
                DiagnosticsLog.write("[下载] 恢复任务 \(title) 活跃=\(activeCount)/\(maxConcurrent)")
            } else {
                if !pendingSegmentResume.contains(id) { pendingSegmentResume.append(id) }
                update(id) { $0.status = .queued; $0.stalled = false }
                DiagnosticsLog.write("[下载] 排队等待 \(title) 活跃=\(activeCount)/\(maxConcurrent)")
            }
            persistNow()
            return
        }
        if activeCount < maxConcurrent {
            begin(url: url, title: title)
        } else {
            if !pending.contains(where: { $0.url.absoluteString == id }) {
                pending.append((url, title))
            }
            update(id) { $0.status = .queued; $0.stalled = false }
            DiagnosticsLog.write("[下载] 排队等待 \(title) 活跃=\(activeCount)/\(maxConcurrent)")
        }
        persistNow()
    }

    // MARK: - 顺序调整

    /// 拖动排序（List 的 onMove）
    func moveTasks(from source: IndexSet, to destination: Int) {
        tasks.move(fromOffsets: source, toOffset: destination)
        reorderPendingQueues()
        persistNow()
    }

    /// 置顶
    func moveTaskToTop(_ id: String) {
        guard let index = tasks.firstIndex(where: { $0.id == id }), index > 0 else { return }
        let task = tasks.remove(at: index)
        tasks.insert(task, at: 0)
        reorderPendingQueues()
        persistNow()
    }

    /// 上移一位
    func moveTaskUp(_ id: String) {
        guard let index = tasks.firstIndex(where: { $0.id == id }), index > 0 else { return }
        tasks.swapAt(index, index - 1)
        reorderPendingQueues()
        persistNow()
    }

    /// 下移一位
    func moveTaskDown(_ id: String) {
        guard let index = tasks.firstIndex(where: { $0.id == id }), index + 1 < tasks.count else { return }
        tasks.swapAt(index, index + 1)
        reorderPendingQueues()
        persistNow()
    }

    func canMoveUp(_ id: String) -> Bool {
        (tasks.firstIndex { $0.id == id } ?? 0) > 0
    }

    func canMoveDown(_ id: String) -> Bool {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return false }
        return index + 1 < tasks.count
    }

    /// 展示顺序变了以后，必须把两个「待启动队列」按同样顺序重排，
    /// 否则界面顺序与实际启动顺序不一致
    private func reorderPendingQueues() {
        let order = Dictionary(uniqueKeysWithValues: tasks.enumerated().map { ($1.id, $0) })
        pending.sort { (order[$0.url.absoluteString] ?? Int.max) < (order[$1.url.absoluteString] ?? Int.max) }
        pendingSegmentResume.sort { (order[$0] ?? Int.max) < (order[$1] ?? Int.max) }
    }

    /// 彻底移除任务（不写入视频库）
    func remove(_ info: DownloadTaskInfo) {
        SegmentRunner.shared.remove(info.id)
        pending.removeAll { $0.url.absoluteString == info.id }
        pendingSegmentResume.removeAll { $0 == info.id }
        tasks.removeAll { $0.id == info.id }
        pendingTitles.removeValue(forKey: info.id)
        durations.removeValue(forKey: info.id)
        progressMarks.removeValue(forKey: info.id)
        addedAt.removeValue(forKey: info.id)
        pausedByUserIDs.remove(info.id)
        origins.removeValue(forKey: info.id)
        httpContexts.removeValue(forKey: info.id)
        sourceInfos.removeValue(forKey: info.id)
        autoRefreshInFlight.remove(info.id)
        autoRefreshLastAttempt.removeValue(forKey: info.id)
        cancelScheduledRetry(id: info.id)
        retryAttempts.removeValue(forKey: info.id)
        retryGeneration.removeValue(forKey: info.id)
        cancelSessionTask(id: info.id)
        persistNow()
        startNextIfNeeded()
    }

    // MARK: - 分片引擎回调

    private func wireSegmentEngine() {
        SegmentRunner.shared.onProgress = { [weak self] id, progress in
            self?.noteProgress(id: id, progress: progress)
        }
        SegmentRunner.shared.onFailure = { [weak self] id, message in
            guard let self else { return }
            self.failTask(id: id, message: message, allowAutoRefresh: true)
        }
        SegmentRunner.shared.onAllSegmentsDownloaded = { [weak self] id, playlistURL in
            guard let self else { return }
            Task { await self.finalizeSegmentJob(id: id, playlistURL: playlistURL) }
        }
    }

    /// 全部分片下载完成后：优先保留分片态（可播），失败则合并成单文件兜底
    private func finalizeSegmentJob(id: String, playlistURL: URL) async {
        guard let state = SegmentRunner.shared.state(of: id) else { return }
        let workDir = playlistURL.deletingLastPathComponent()
        let title = pendingTitles[id] ?? state.title

        if let issue = Self.validateSegments(state: state, dir: workDir) {
            DiagnosticsLog.write("[6 分片态校验] 分片自检异常：\(issue)")
        }
        if state.container == "ts" {
            let first = workDir.appendingPathComponent(LocalHLS.fileName(index: 0))
            DiagnosticsLog.write("[6 分片态校验] TS结构 \(TSProbe.describe(fileURL: first))")
        }

        var verify = LocalHLS.VerifyResult(playable: false, duration: 0, detail: "本地服务启动失败")
        do {
            // 使用独立会话，避免打断正在播放的视频
            let session = try LocalHLS.open(playlistURL: playlistURL)
            defer { session.stop() }
            // 校验使用与实际播放相同的地址（含局域网/令牌路径），避免"校验通过但实际播不了"
            let verifyURL = session.lanURL ?? session.url
            let check = await LocalHLS.selfCheck(verifyURL)
            DiagnosticsLog.write("[本地服务自检] \(check)")
            verify = await LocalHLS.verifyByPlayer(verifyURL)
        } catch {
            verify = LocalHLS.VerifyResult(playable: false, duration: 0, detail: error.localizedDescription)
        }
        DiagnosticsLog.write("[6 分片态校验] playable=\(verify.playable) \(verify.detail) 容器=\(state.container) 段数=\(state.durations.count)")

        if verify.playable {
            let folder = UUID().uuidString
            let destination = VideoLibrary.assetsDir.appendingPathComponent(folder, isDirectory: true)
            do {
                try FileManager.default.moveItem(at: workDir, to: destination)
                let origin = origins[id]
                let item = VideoItem(
                    id: UUID(),
                    title: title,
                    sourceURL: id,
                    fileName: "\(folder)/index.m3u8",
                    duration: verify.duration,
                    fileSize: Self.directorySize(destination),
                    createdAt: Date(),
                    lastPosition: nil,
                    followItemID: origin?.followItemID,
                    followEpisode: origin?.episode
                )
                library?.add(item)
                if let origin {
                    FollowWindowManager.shared.handleDownloadCompleted(item: item, origin: origin)
                }
                SegmentRunner.shared.release(id)
                reportSuccess(title: title, size: item.fileSize)
                finishTask(id: id)
                return
            } catch {
                DiagnosticsLog.write("[6 分片态校验] 入库失败：\(error.localizedDescription)")
            }
        }

        // 分片态无法被系统解析：仅 fMP4（init+fragments）有合并兜底价值，TS 合并产物 iOS 也解不了
        guard state.container == "mp4" else {
            DiagnosticsLog.write("[7 放弃] TS 分片无法解析，提示改用系统引擎")
            failTask(id: id, message: "分片无法被系统解析（\(verify.detail)）。可在设置中切换到系统引擎重新下载该视频。")
            return
        }

        do {
            let report = try LocalHLS.merge(state: state, dir: workDir, container: "mp4")
            let sum = report.segmentSizes.reduce(0, +)
            DiagnosticsLog.write("[7 合并] 文件=\(report.url.lastPathComponent) 大小=\(report.bytes)B 分片和=\(sum)B")
            guard report.bytes == sum else {
                throw PlaylistError.network("合并大小与分片总和不一致")
            }
            let mergedVerify = await LocalHLS.verify(report.url)
            DiagnosticsLog.write("[7 合并] 校验 playable=\(mergedVerify.playable) \(mergedVerify.detail)")
            guard mergedVerify.playable else {
                throw PlaylistError.network("合并后仍无法解析出音视频轨道")
            }

            let fileName = UUID().uuidString + ".mp4"
            let destination = VideoLibrary.assetsDir.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: report.url, to: destination)
            let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? report.bytes
            let origin = origins[id]
            let item = VideoItem(
                id: UUID(),
                title: title,
                sourceURL: id,
                fileName: fileName,
                duration: mergedVerify.duration,
                fileSize: size,
                createdAt: Date(),
                lastPosition: nil,
                followItemID: origin?.followItemID,
                followEpisode: origin?.episode
            )
            library?.add(item)
            if let origin {
                FollowWindowManager.shared.handleDownloadCompleted(item: item, origin: origin)
            }
            SegmentRunner.shared.release(id)
            finishTask(id: id)
        } catch {
            failTask(id: id, message: error.localizedDescription)
        }
    }

    /// 逐片检查头部字节，防止把密文/坏片拼进成品
    private static func validateSegments(state: SegmentJobState, dir: URL) -> String? {
        for index in state.durations.indices {
            let fileURL = dir.appendingPathComponent(LocalHLS.fileName(index: index))
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
                return "分片 \(index + 1) 无法读取"
            }
            let head = (try? handle.read(upToCount: 64)) ?? Data()
            try? handle.close()
            guard let first = head.first else { return "分片 \(index + 1) 为空" }

            if state.container == "mp4" {
                let signature = String(data: head.prefix(4), encoding: .ascii) ?? ""
                let valid = ["ftyp", "moof", "styp", "sidx", "mdat", "free"].contains(signature)
                if !valid { return "分片 \(index + 1) 头部异常（\(signature)）" }
            } else if first != 0x47 {
                return "分片 \(index + 1) 不是有效的 TS 数据（首字节 \(String(format: "%02x", first))）"
            }
        }
        return nil
    }

    private static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(atPath: url.path) else { return 0 }
        var total: Int64 = 0
        for case let sub as String in enumerator {
            let fileURL = url.appendingPathComponent(sub)
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    // MARK: - 队列调度

    private func begin(url: URL, title: String) {
        let id = url.absoluteString
        // 防御：被用户暂停/处于暂停状态的任务绝不能被队列重新启动
        if pausedByUserIDs.contains(id) { return }
        if let current = tasks.first(where: { $0.id == id }), current.status == .paused { return }
        pausedByUserIDs.remove(id)
        pendingTitles[id] = title
        progressMarks[id] = CACurrentMediaTime()
        if addedAt[id] == nil { addedAt[id] = Date() }

        if let index = tasks.firstIndex(where: { $0.id == id }) {
            tasks[index].status = .downloading
            tasks[index].stalled = false
        } else {
            tasks.append(DownloadTaskInfo(id: id, url: url, title: title, progress: 0, status: .downloading))
        }
        DiagnosticsLog.write("[下载] 开始任务 \(title) 活跃=\(activeCount)/\(maxConcurrent)")

        if useSegmentEngine {
            SegmentRunner.shared.start(id: id, title: title, url: url,
                                       httpContext: httpContexts[id],
                                       sourceInfo: sourceInfos[id])
            persistNow()   // 开始下载属于关键状态，立即落盘
            return
        }

        let asset = Self.makeAsset(url: url, httpContext: httpContexts[id])
        guard let task = session.makeAssetDownloadTask(asset: asset,
                                                       assetTitle: title,
                                                       assetArtworkData: nil,
                                                       options: nil) else { return }
        task.taskDescription = id
        task.resume()
    }

    /// 支持 Referer/UA 等防盗链请求头（AVAssetDownloadURLSession 需要以此方式注入）
    private static func makeAsset(url: URL, httpContext: BrowserHTTPContext? = nil) -> AVURLAsset {
        let headers = HTTPRequestHeaderBuilder.headers(for: url, context: httpContext)
        guard !headers.isEmpty else { return AVURLAsset(url: url) }
        return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
    }

    private func startNextIfNeeded() {
        guard !isBatchStopping else { return }
        // 先恢复被并发上限挂起的分片任务（保留已有进度）
        while activeCount < maxConcurrent, !pendingSegmentResume.isEmpty {
            let id = pendingSegmentResume.removeFirst()
            guard let task = tasks.first(where: { $0.id == id }),
                  task.status != .paused,
                  !pausedByUserIDs.contains(id) else { continue }
            SegmentRunner.shared.resume(id)
            update(id) { $0.status = .downloading; $0.stalled = false }
            DiagnosticsLog.write("[下载] 恢复队列任务 \(task.title) 活跃=\(activeCount)/\(maxConcurrent)")
        }
        while activeCount < maxConcurrent, !pending.isEmpty {
            let next = pending.removeFirst()
            let nextID = next.url.absoluteString
            if pausedByUserIDs.contains(nextID) { continue }
            if let current = tasks.first(where: { $0.id == nextID }), current.status == .paused { continue }
            begin(url: next.url, title: next.title)
        }
    }

    private func cancelSessionTask(id: String) {
        Task { @MainActor in
            let all = (try? await self.session.allTasks) ?? []
            for case let task as AVAssetDownloadTask in all where task.taskDescription == id {
                task.cancel()
            }
        }
    }

    private func isFailed(_ status: DownloadTaskInfo.Status) -> Bool {
        if case .failed = status { return true }
        return false
    }

    private func isRetrying(_ status: DownloadTaskInfo.Status) -> Bool {
        if case .retrying = status { return true }
        return false
    }

    // MARK: - 卡滞检测

    private func startStallMonitor() {
        stallTimer?.invalidate()
        stallTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkStalls() }
        }
    }

    /// 自适应阈值：基础 45 秒；若最近分片耗时较长，放大为 2×中位间隔
    private func stallThreshold(for id: String) -> CFTimeInterval {
        let marks = progressHistory[id] ?? []
        var gaps: [CFTimeInterval] = []
        if marks.count >= 3 {
            for index in 1..<marks.count {
                let gap = marks[index] - marks[index - 1]
                if gap > 0.2 { gaps.append(gap) }
            }
        }
        guard !gaps.isEmpty else { return stallBaseTimeout }
        let median = gaps.sorted()[gaps.count / 2]
        return max(stallBaseTimeout, median * 2)
    }

    private func checkStalls() {
        let now = CACurrentMediaTime()
        for task in tasks where task.status == .downloading {
            guard let mark = progressMarks[task.id] else { continue }
            let threshold = stallThreshold(for: task.id)
            if now - mark > threshold, !task.stalled {
                update(task.id) { $0.stalled = true }
                DiagnosticsLog.write("[下载] 疑似卡住 " + task.title
                                     + "（停滞 " + String(Int(now - mark))
                                     + "s 阈值 " + String(Int(threshold)) + "s）")
            }
        }
    }

    // MARK: - 内部

    private func update(_ id: String, _ mutate: (inout DownloadTaskInfo) -> Void) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        let oldStatus = tasks[idx].status
        mutate(&tasks[idx])
        let newStatus = tasks[idx].status
        if oldStatus != newStatus {
            DiagnosticsLog.write("[状态] title=\(tasks[idx].title) \(statusLabel(oldStatus)) -> \(statusLabel(newStatus))")
        }
        if case .downloading = newStatus {
            // 重试次数不在进入下载时清零，只有进度推进、手动重试或任务结束才清零，避免无限重试
            retryPending.remove(id)
        }
    }

    // MARK: - 失败自动重试（1s / 3s / 9s，最多 3 次）

    static let autoRetryKey = "download.autoRetry"
    private var retryAttempts: [String: Int] = [:]
    private var retryPending: Set<String> = []
    private var retryWorkItems: [String: DispatchWorkItem] = [:]
    private var retryGeneration: [String: Int] = [:]

    private func cancelScheduledRetry(id: String) {
        retryGeneration[id, default: 0] += 1
        retryPending.remove(id)
        retryWorkItems[id]?.cancel()
        retryWorkItems.removeValue(forKey: id)
    }

    private func scheduleRetry(id: String, message: String) {
        let enabled = (UserDefaults.standard.object(forKey: Self.autoRetryKey) as? Bool) ?? true
        guard enabled, !retryPending.contains(id) else { return }
        let attempt = (retryAttempts[id] ?? 0) + 1
        guard attempt <= 3 else {
            retryAttempts[id] = 0
            DiagnosticsLog.write("[下载] 已重试 3 次仍失败：" + message)
            return
        }
        retryAttempts[id] = attempt
        retryPending.insert(id)
        retryGeneration[id, default: 0] += 1
        let generation = retryGeneration[id] ?? 0
        let delay = pow(3.0, Double(attempt - 1))
        DiagnosticsLog.write("[下载] 失败将重试(" + String(attempt) + "/3) "
                             + String(format: "%.0f", delay) + "s 后：" + message)
        // 关键：等待重试使用独立 retrying 状态，不再伪装成普通 queued
        update(id) { $0.status = .retrying(attempt, message); $0.stalled = false }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.fireScheduledRetry(id: id, attempt: attempt, generation: generation)
            }
        }
        retryWorkItems[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func fireScheduledRetry(id: String, attempt: Int, generation: Int) {
        guard retryPending.contains(id),
              retryGeneration[id] == generation,
              let task = tasks.first(where: { $0.id == id }),
              case .retrying(let currentAttempt, _) = task.status,
              currentAttempt == attempt else { return }
        retryWorkItems.removeValue(forKey: id)
        retryPending.remove(id)
        guard !pausedByUserIDs.contains(id) else { return }
        DiagnosticsLog.write("[下载] 自动重试第\(attempt)/3次 开始：\(task.title)")
        startResume(id: id, url: task.url, title: task.title)
    }

    /// 统一失败入口：设置 failed，按需自动刷新或进入 1s/3s/9s 重试（等待期显示 retrying）
    private func failTask(id: String, message: String, allowAutoRefresh: Bool = false) {
        guard tasks.contains(where: { $0.id == id }) else { return }
        cancelScheduledRetry(id: id)
        retryPending.remove(id)
        update(id) { $0.status = .failed(message); $0.stalled = false }
        if allowAutoRefresh, shouldAttemptAutoRefresh(id: id, message: message) {
            attemptAutoRefresh(id: id)
        } else {
            scheduleRetry(id: id, message: message)
            startNextIfNeeded()
        }
    }

    private func duration(of task: URLSessionTask, id: String) async -> Double {
        if let d = durations[id] { return d }
        guard let assetTask = task as? AVAssetDownloadTask,
              let d = try? await assetTask.urlAsset.load(.duration),
              d.isNumeric, d.seconds > 0 else { return 0 }
        durations[id] = d.seconds
        return d.seconds
    }

    private func reportSuccess(title: String, size: Int64) {
        CompletionFeedback.playCompletionSound()
        let sizeText = size > 0 ? Self.sizeText(size) : nil
        CompletionFeedback.notifyCompleted(title: title, sizeText: sizeText)
    }

    private func reportFailure(title: String, reason: String) {
        CompletionFeedback.notifyFailed(title: title, reason: reason)
    }

    static func sizeText(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func finishTask(id: String) {
        tasks.removeAll { $0.id == id }
        pendingTitles.removeValue(forKey: id)
        durations.removeValue(forKey: id)
        progressMarks.removeValue(forKey: id)
        addedAt.removeValue(forKey: id)
        pausedByUserIDs.remove(id)
        origins.removeValue(forKey: id)
        httpContexts.removeValue(forKey: id)
        sourceInfos.removeValue(forKey: id)
        autoRefreshInFlight.remove(id)
        autoRefreshLastAttempt.removeValue(forKey: id)
        cancelScheduledRetry(id: id)
        retryAttempts.removeValue(forKey: id)
        retryGeneration.removeValue(forKey: id)
        persistNow()
        startNextIfNeeded()
    }
}

// MARK: - AVAssetDownloadDelegate

extension DownloadManager: AVAssetDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                                didFinishDownloadingTo location: URL) {
        Task { @MainActor in
            let id = assetDownloadTask.taskDescription ?? assetDownloadTask.urlAsset.url.absoluteString

            // 关键：暂停/删除时 AVFoundation 也会回调"下载完成"并给出残缺资产，
            // 只有任务仍处于下载中才算真正完成，否则清理残片、不写入视频库。
            let known = self.tasks.first(where: { $0.id == id })
            guard let known, known.status.isActive else {
                try? FileManager.default.removeItem(at: location)
                self.progressMarks.removeValue(forKey: id)
                self.resumeBaseline.removeValue(forKey: id)
                return
            }

            let fileName = UUID().uuidString + ".movpkg"
            let dest = VideoLibrary.assetsDir.appendingPathComponent(fileName)
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: location, to: dest)
                let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let durationSeconds = await self.duration(of: assetDownloadTask, id: id)
                let title = self.pendingTitles[id] ?? assetDownloadTask.urlAsset.url.deletingPathExtension().lastPathComponent
                let origin = self.origins[id]
                let item = VideoItem(
                    id: UUID(),
                    title: title,
                    sourceURL: id,
                    fileName: fileName,
                    duration: durationSeconds,
                    fileSize: size,
                    createdAt: Date(),
                    lastPosition: nil,
                    followItemID: origin?.followItemID,
                    followEpisode: origin?.episode
                )
                self.library?.add(item)
                if let origin {
                    FollowWindowManager.shared.handleDownloadCompleted(item: item, origin: origin)
                }
                self.reportSuccess(title: title, size: size)
                self.finishTask(id: id)
            } catch {
                self.failTask(id: id, message: error.localizedDescription)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in
            let id = task.taskDescription ?? ""
            // 用户主动取消（暂停/删除）已由对应方法处理状态，这里不再覆盖
            if (error as NSError).code == NSURLErrorCancelled {
                self.progressMarks.removeValue(forKey: id)
                self.startNextIfNeeded()
            } else {
                self.progressMarks.removeValue(forKey: id)
                self.reportFailure(title: self.pendingTitles[id] ?? id, reason: error.localizedDescription)
                self.failTask(id: id, message: error.localizedDescription)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                                didLoad timeRange: CMTimeRange,
                                totalTimeRangesLoaded loadedRanges: [NSValue],
                                timeRangeExpectedToLoad expectedRange: CMTimeRange) {
        Task { @MainActor in
            let id = assetDownloadTask.taskDescription ?? assetDownloadTask.urlAsset.url.absoluteString
            let loaded = loadedRanges.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
            let total = await self.duration(of: assetDownloadTask, id: id)
            let expected = expectedRange.duration.seconds
            let denominator = total > 0 ? total : (expected > 0 ? expected : 0)
            guard denominator > 0 else { return }
            let progress = min(1.0, loaded / denominator)
            self.progressMarks[id] = CACurrentMediaTime()

            if let baseline = self.resumeBaseline[id], baseline > 0.02 {
                if progress + 0.05 < baseline {
                    self.resumeBaseline.removeValue(forKey: id)
                    self.update(id) { $0.restartedFromZero = true }
                } else if progress >= baseline {
                    self.resumeBaseline.removeValue(forKey: id)
                    self.update(id) { $0.restartedFromZero = false }
                }
            }

            self.noteProgress(id: id, progress: progress)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            Self.backgroundCompletionHandler?()
            Self.backgroundCompletionHandler = nil
        }
    }
}
