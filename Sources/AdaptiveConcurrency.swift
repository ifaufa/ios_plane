import Foundation

// MARK: - 快照（供设置页实时状态显示）

struct AdaptiveLayerInfo: Identifiable, Equatable {
    enum Kind: String {
        case global
        case job
        case host
    }

    let id: String
    let kind: Kind
    let label: String
    let current: Int
    let safe: Int?
    let floor: Int
    let cap: Int
    let cooldownUntil: Date?
    let nextProbeAt: Date?
    let probeBackoff: TimeInterval
    let lastSpeed: Double
    let probeFailCount: Int
}

struct AdaptiveSnapshot: Equatable {
    var enabled: Bool = false
    var global: AdaptiveLayerInfo?
    var jobs: [AdaptiveLayerInfo] = []
    var hosts: [AdaptiveLayerInfo] = []
    var activeRequests: Int = 0
    var generatedAt: Date = .distantPast
}

// MARK: - 单层状态机

struct AdaptiveLimitState {
    let floor: Int
    let cap: Int
    var current: Int
    /// 已学习的安全上限（nil 表示尚未撞过限流，按 cap 探索）
    var safe: Int?
    var cooldownUntil: Date = .distantPast
    var nextProbeAt: Date = .distantPast
    var probeBackoff: TimeInterval
    var probeFailCount: Int = 0

    // 统计窗口
    var windowStart: Date
    var windowBytes: Int64 = 0
    var windowSuccess: Int = 0
    var windowPressure: Int = 0
    var windowFailures: Int = 0
    var lastWindowSpeed: Double = 0
    var bestSpeed: Double = 0
    var lowSpeedStreak: Int = 0

    // 冷却结束后的恢复探针闸门
    var recoveryGateEnd: Date = .distantPast
    var recoveryGateLimit: Int = 0
    var recoveryGateUsed: Int = 0

    init(floor: Int, cap: Int, initial: Int, now: Date) {
        self.floor = floor
        self.cap = cap
        self.probeBackoff = 60.0
        self.windowStart = now
        self.current = min(cap, max(floor, initial))
    }

    mutating func resetWindow(now: Date) {
        windowStart = now
        windowBytes = 0
        windowSuccess = 0
        windowPressure = 0
        windowFailures = 0
    }

    mutating func resetAfterPressure(now: Date) {
        resetWindow(now: now)
        lastWindowSpeed = 0
        bestSpeed = 0
        lowSpeedStreak = 0
    }
}

// MARK: - 自适应并发控制器（全局 / 每任务 / 按 host 三层独立）

@MainActor
final class AdaptiveConcurrencyController {
    // 独立数值体系：不读取、不继承手动设置的每任务/全局并发
    static let jobFloor = 1
    static let jobCap = 12
    static let jobInit = 4
    static let jobStep = 1

    static let hostFloor = 1
    static let hostCap = 32
    static let hostInit = 8
    static let hostStep = 2

    static let globalFloor = 2
    static let globalCap = 32
    static let globalInit = 8
    static let globalStep = 2

    static let windowDuration: TimeInterval = 8.0
    static let minWindowSuccess = 3
    static let probeBackoffInitial: TimeInterval = 60.0
    static let probeBackoffMax: TimeInterval = 600.0
    static let hardCooldownDefault: TimeInterval = 10.0
    static let softCooldown: TimeInterval = 5.0
    static let recoveryGateDuration: TimeInterval = 2.0

    private(set) var enabled = false
    private var globalState: AdaptiveLimitState
    private var jobStates: [String: AdaptiveLimitState] = [:]
    private var hostStates: [String: AdaptiveLimitState] = [:]
    private var globalPressureHosts: [String: Date] = [:]

    init() {
        globalState = AdaptiveLimitState(
            floor: Self.globalFloor,
            cap: Self.globalCap,
            initial: Self.globalInit,
            now: Date()
        )
    }

    static func normalizeHost(_ host: String) -> String {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return h.isEmpty ? "unknown" : h
    }

    // MARK: - 开关与生命周期

    func setEnabled(_ newValue: Bool, now: Date = Date()) {
        guard newValue != enabled else { return }
        enabled = newValue
        if newValue {
            globalState = AdaptiveLimitState(floor: Self.globalFloor, cap: Self.globalCap,
                                             initial: Self.globalInit, now: now)
            jobStates.removeAll()
            hostStates.removeAll()
            globalPressureHosts.removeAll()
            DiagnosticsLog.write("[5 并发] 自适应开启（独立数值体系）：每任务初始=\(Self.jobInit) 按host初始=\(Self.hostInit) 全局初始=\(Self.globalInit)")
        } else {
            DiagnosticsLog.write("[5 并发] 自适应关闭：恢复固定并发设置")
        }
    }

    func ensureJob(_ jobId: String, now: Date = Date()) {
        guard enabled else { return }
        if jobStates[jobId] == nil {
            jobStates[jobId] = AdaptiveLimitState(floor: Self.jobFloor, cap: Self.jobCap,
                                                 initial: Self.jobInit, now: now)
        }
    }

    func ensureHost(_ host: String, now: Date = Date()) {
        guard enabled else { return }
        let h = Self.normalizeHost(host)
        if hostStates[h] == nil {
            hostStates[h] = AdaptiveLimitState(floor: Self.hostFloor, cap: Self.hostCap,
                                               initial: Self.hostInit, now: now)
        }
    }

    func removeJob(_ jobId: String) {
        jobStates.removeValue(forKey: jobId)
    }

    // MARK: - 查询（给调度器用）

    private func gateBlockedUntil(_ state: AdaptiveLimitState, now: Date) -> Date? {
        if now < state.recoveryGateEnd && state.recoveryGateUsed >= state.recoveryGateLimit {
            return state.recoveryGateEnd
        }
        return nil
    }

    /// 下一次允许发请求的时间（冷却或恢复闸门阻挡时返回未来时间）
    func nextWakeDate(jobId: String, host: String, now: Date = Date()) -> Date? {
        guard enabled else { return nil }
        let h = Self.normalizeHost(host)
        ensureJob(jobId, now: now)
        ensureHost(h, now: now)
        guard let js = jobStates[jobId], let hs = hostStates[h] else { return nil }
        var dates: [Date] = []
        for st in [globalState, js, hs] {
            if st.cooldownUntil > now { dates.append(st.cooldownUntil) }
            if let gate = gateBlockedUntil(st, now: now) { dates.append(gate) }
        }
        return dates.min()
    }

    /// 三层当前并发上限（job, host, global）
    func limits(jobId: String, host: String, now: Date = Date()) -> (job: Int, host: Int, global: Int) {
        let h = Self.normalizeHost(host)
        ensureJob(jobId, now: now)
        ensureHost(h, now: now)
        return (jobStates[jobId]?.current ?? Self.jobInit,
                hostStates[h]?.current ?? Self.hostInit,
                globalState.current)
    }

    /// 尝试为一次新请求占用恢复闸门名额（冷却/闸门未放行时返回 false）
    func tryConsumeStart(jobId: String, host: String, now: Date = Date()) -> Bool {
        guard enabled else { return true }
        let h = Self.normalizeHost(host)
        ensureJob(jobId, now: now)
        ensureHost(h, now: now)
        if nextWakeDate(jobId: jobId, host: h, now: now) != nil { return false }
        if now < globalState.recoveryGateEnd { globalState.recoveryGateUsed += 1 }
        if var js = jobStates[jobId], now < js.recoveryGateEnd {
            js.recoveryGateUsed += 1
            jobStates[jobId] = js
        }
        if var hs = hostStates[h], now < hs.recoveryGateEnd {
            hs.recoveryGateUsed += 1
            hostStates[h] = hs
        }
        return true
    }

    /// 冷却剩余时间（用于重试延迟）
    func cooldownRemaining(jobId: String, host: String, now: Date = Date()) -> TimeInterval {
        guard enabled else { return 0 }
        let h = Self.normalizeHost(host)
        ensureJob(jobId, now: now)
        ensureHost(h, now: now)
        let g = globalState.cooldownUntil.timeIntervalSince(now)
        let j = (jobStates[jobId]?.cooldownUntil ?? .distantPast).timeIntervalSince(now)
        let hs = (hostStates[h]?.cooldownUntil ?? .distantPast).timeIntervalSince(now)
        return max(0, max(g, max(j, hs)))
    }

    func globalCooldownRemaining(now: Date = Date()) -> TimeInterval {
        guard enabled else { return 0 }
        return max(0, globalState.cooldownUntil.timeIntervalSince(now))
    }

    func jobCooldownRemaining(jobId: String, now: Date = Date()) -> TimeInterval {
        guard enabled else { return 0 }
        ensureJob(jobId, now: now)
        return max(0, (jobStates[jobId]?.cooldownUntil ?? .distantPast).timeIntervalSince(now))
    }

    // MARK: - 成功记录与窗口调整

    func recordSuccess(jobId: String, host: String, bytes: Int64, now: Date = Date()) {
        guard enabled else { return }
        let h = Self.normalizeHost(host)
        ensureJob(jobId, now: now)
        ensureHost(h, now: now)

        var g = globalState
        accumulateSuccess(&g, bytes: bytes, now: now)
        adjustLayer(&g, layer: "global", step: Self.globalStep, now: now)
        globalState = g

        if var js = jobStates[jobId] {
            accumulateSuccess(&js, bytes: bytes, now: now)
            adjustLayer(&js, layer: "job=\(String(jobId.prefix(8)))", step: Self.jobStep, now: now)
            jobStates[jobId] = js
        }
        if var hs = hostStates[h] {
            accumulateSuccess(&hs, bytes: bytes, now: now)
            adjustLayer(&hs, layer: "host=\(h)", step: Self.hostStep, now: now)
            hostStates[h] = hs
        }
    }

    private func accumulateSuccess(_ state: inout AdaptiveLimitState, bytes: Int64, now: Date) {
        // 冷却期间/冷却窗口未结束时不计入（修复此前把冷却期算入吞吐的问题）
        guard now >= state.cooldownUntil else { return }
        state.windowBytes += max(0, bytes)
        state.windowSuccess += 1
    }

    private func adjustLayer(_ state: inout AdaptiveLimitState, layer: String, step: Int, now: Date) {
        let elapsed = now.timeIntervalSince(state.windowStart)
        guard elapsed >= Self.windowDuration else { return }
        guard now >= state.cooldownUntil else { return }

        let total = state.windowSuccess + state.windowFailures
        let failureRate = total > 0 ? Double(state.windowFailures) / Double(total) : 0
        guard state.windowSuccess >= Self.minWindowSuccess,
              state.windowPressure == 0,
              failureRate <= 0.10 else {
            state.resetWindow(now: now)
            return
        }

        let speed = Double(state.windowBytes) / max(0.2, elapsed)

        // 吞吐连续两窗口明显下降 → 轻度回退 1（不改 safe）
        if state.bestSpeed > 0 && speed < state.bestSpeed * 0.75 {
            state.lowSpeedStreak += 1
        } else {
            state.lowSpeedStreak = 0
            state.bestSpeed = max(state.bestSpeed, speed)
        }
        if state.lowSpeedStreak >= 2 && state.current > state.floor {
            let before = state.current
            state.current = max(state.floor, state.current - 1)
            DiagnosticsLog.write("[5 并发][\(layer)] 吞吐连续下降 \(before)→\(state.current)（floor=\(state.floor) cap=\(state.cap)）")
            state.lastWindowSpeed = speed
            state.resetWindow(now: now)
            return
        }

        let speedOK = state.lastWindowSpeed <= 0 || speed >= state.lastWindowSpeed * 0.95
        guard speedOK else {
            // 吞吐未提升：保持当前并发，不继续盲目增加
            state.lastWindowSpeed = speed
            state.resetWindow(now: now)
            return
        }

        let ceiling = state.safe ?? state.cap

        if state.current < ceiling {
            // 低于安全上限：加性恢复（限制不超过安全值）
            let before = state.current
            state.current = min(state.cap, ceiling, state.current + step)
            if state.current != before {
                DiagnosticsLog.write("[5 并发][\(layer)] 稳定恢复 \(before)→\(state.current) 安全上限=\(state.safe.map { String($0) } ?? "未学") 窗口=\(Self.speedText(speed))")
            }
        } else if let safe = state.safe, state.current > safe {
            // 探测成功：提升安全上限
            state.safe = state.current
            state.probeFailCount = 0
            state.probeBackoff = Self.probeBackoffInitial
            state.nextProbeAt = now.addingTimeInterval(Self.probeBackoffInitial)
            DiagnosticsLog.write("[5 并发][\(layer)] 探测成功 安全上限提升至 \(state.current)")
        } else if state.current < state.cap && now >= state.nextProbeAt {
            // 已到安全上限/未学上限已到顶前：低频试探 +1
            let before = state.current
            state.current = min(state.cap, state.current + 1)
            state.nextProbeAt = now.addingTimeInterval(max(5, state.probeBackoff))
            DiagnosticsLog.write("[5 并发][\(layer)] 试探 \(before)→\(state.current)（下一试探 +\(Int(state.probeBackoff))s）")
        }

        state.lastWindowSpeed = speed
        state.resetWindow(now: now)
    }

    // MARK: - 失败/限流处理

    /// 返回本次失败后需要的额外等待（秒）；无冷却返回 0
    @discardableResult
    func recordFailure(jobId: String, host: String, status: Int, retryAfter: TimeInterval?,
                       now: Date = Date()) -> TimeInterval {
        guard enabled else { return 0 }
        let h = Self.normalizeHost(host)
        ensureJob(jobId, now: now)
        ensureHost(h, now: now)

        if status == 429 || status == 503 {
            let wait = min(60.0, max(5.0, retryAfter ?? Self.hardCooldownDefault))

            if var hs = hostStates[h] {
                applyHardLimit(&hs, layer: "host=\(h)", status: status, wait: wait, now: now)
                hostStates[h] = hs
            }
            if var js = jobStates[jobId] {
                applyHardLimit(&js, layer: "job=\(String(jobId.prefix(8)))", status: status, wait: wait, now: now)
                jobStates[jobId] = js
            }

            // 全局：仅当 15 秒内 ≥2 个不同 host 触发限流时软降一档，避免单个 host 拖累全局
            globalPressureHosts[h] = now
            globalPressureHosts = globalPressureHosts.filter { now.timeIntervalSince($0.value) <= 15 }
            var waitOut = wait
            if globalPressureHosts.count >= 2 {
                var g = globalState
                if applySoftDrop(&g, layer: "global", status: status, amount: 1,
                                 wait: Self.softCooldown, reason: "跨站点限流(\(globalPressureHosts.count)个host)", now: now) {
                    waitOut = max(waitOut, Self.softCooldown)
                }
                globalState = g
            }
            return waitOut
        }

        if (500...599).contains(status) {
            var js = jobStates[jobId]!
            let jobDropped = processSoftFailure(&js, layer: "job=\(String(jobId.prefix(8)))",
                                                status: status, now: now)
            jobStates[jobId] = js
            var hs = hostStates[h]!
            let hostDropped = processSoftFailure(&hs, layer: "host=\(h)",
                                                 status: status, now: now)
            hostStates[h] = hs
            return (jobDropped || hostDropped) ? Self.softCooldown : 0
        }

        if status == 0 {
            // 网络错误/其它：按窗口失败率处理（不按单次直接降）
            var js = jobStates[jobId]!
            let jobDropped = processFailureRateDrop(&js, layer: "job=\(String(jobId.prefix(8)))",
                                                    status: status, now: now)
            jobStates[jobId] = js
            var hs = hostStates[h]!
            let hostDropped = processFailureRateDrop(&hs, layer: "host=\(h)",
                                                     status: status, now: now)
            hostStates[h] = hs
            return (jobDropped || hostDropped) ? Self.softCooldown : 0
        }

        // 403/404/410 等：不参与并发降级
        return 0
    }

    private func applyHardLimit(_ state: inout AdaptiveLimitState, layer: String,
                                status: Int, wait: TimeInterval, now: Date) {
        // 同一冷却波内的重复 429/503 只累加计数，不再重复降级
        if now < state.cooldownUntil {
            state.windowPressure += 1
            return
        }
        let before = state.current
        let hadSafe = state.safe
        let wasProbe = hadSafe.map { before > $0 } ?? false

        if wasProbe {
            state.probeFailCount += 1
            state.probeBackoff = min(Self.probeBackoffMax,
                                     max(Self.probeBackoffInitial, state.probeBackoff * 2))
            state.nextProbeAt = now.addingTimeInterval(state.probeBackoff)
            if state.probeFailCount >= 2, let safe = hadSafe {
                state.safe = max(state.floor, safe - max(1, safe / 4))
                state.probeFailCount = 0
            }
        } else {
            let learned = max(state.floor, before - 1)
            if let safe = hadSafe {
                state.safe = max(state.floor, min(safe, learned))
            } else {
                state.safe = learned
            }
            state.probeFailCount = 0
            state.probeBackoff = Self.probeBackoffInitial
        }

        let halved = max(state.floor, before - max(1, before / 2))
        if let safe = state.safe {
            state.current = min(halved, max(state.floor, safe))
        } else {
            state.current = halved
        }

        state.cooldownUntil = max(state.cooldownUntil, now.addingTimeInterval(wait))
        state.recoveryGateEnd = state.cooldownUntil.addingTimeInterval(Self.recoveryGateDuration)
        state.recoveryGateLimit = min(2, state.current)
        state.recoveryGateUsed = 0
        state.resetAfterPressure(now: now)

        let tag = wasProbe ? "探测失败 " : ""
        DiagnosticsLog.write("[5 并发][\(layer)] \(tag)限流 HTTP \(status) \(before)→\(state.current) 安全上限=\(state.safe.map(String.init) ?? "-") 冷却=\(Int(wait))s")
    }

    private func processSoftFailure(_ state: inout AdaptiveLimitState, layer: String,
                                    status: Int, now: Date) -> Bool {
        if now < state.cooldownUntil { return false }
        state.windowFailures += 1
        guard state.windowFailures >= 2 else { return false }
        return applySoftDrop(&state, layer: layer, status: status, amount: 1,
                             wait: Self.softCooldown, reason: "HTTP \(status) 连续失败", now: now)
    }

    private func processFailureRateDrop(_ state: inout AdaptiveLimitState, layer: String,
                                        status: Int, now: Date) -> Bool {
        if now < state.cooldownUntil { return false }
        state.windowFailures += 1
        let total = state.windowSuccess + state.windowFailures
        guard state.windowSuccess >= 3, total >= 5 else { return false }
        let rate = Double(state.windowFailures) / Double(total)
        guard rate > 0.30 else { return false }
        return applySoftDrop(&state, layer: layer, status: status, amount: 1,
                             wait: Self.softCooldown, reason: "失败率 \(Int(rate * 100))%", now: now)
    }

    private func applySoftDrop(_ state: inout AdaptiveLimitState, layer: String,
                               status: Int, amount: Int, wait: TimeInterval,
                               reason: String, now: Date) -> Bool {
        if now < state.cooldownUntil { return false }
        let before = state.current
        state.current = max(state.floor, state.current - amount)
        state.cooldownUntil = max(state.cooldownUntil, now.addingTimeInterval(wait))
        state.recoveryGateEnd = state.cooldownUntil.addingTimeInterval(Self.recoveryGateDuration)
        state.recoveryGateLimit = min(2, state.current)
        state.recoveryGateUsed = 0
        state.resetAfterPressure(now: now)
        DiagnosticsLog.write("[5 并发][\(layer)] 软降级 \(before)→\(state.current)（\(reason)，冷却=\(Int(wait))s）")
        return true
    }

    // MARK: - 快照

    func snapshot(activeRequests: Int, jobTitles: [String: String], now: Date = Date()) -> AdaptiveSnapshot {
        guard enabled else {
            return AdaptiveSnapshot(enabled: false, global: nil, jobs: [], hosts: [],
                                    activeRequests: activeRequests, generatedAt: now)
        }
        let g = layerInfo(id: "global", kind: .global, label: "全局",
                          state: globalState, now: now)
        let jobs = jobStates.map { (jobId, st) -> AdaptiveLayerInfo in
            layerInfo(id: "job:\(jobId)", kind: .job,
                      label: jobTitles[jobId] ?? String(jobId.prefix(8)),
                      state: st, now: now)
        }.sorted { $0.label < $1.label }
        let hosts = hostStates.map { (host, st) -> AdaptiveLayerInfo in
            layerInfo(id: "host:\(host)", kind: .host, label: host, state: st, now: now)
        }.sorted { $0.label < $1.label }
        return AdaptiveSnapshot(enabled: true, global: g, jobs: jobs, hosts: hosts,
                                activeRequests: activeRequests, generatedAt: now)
    }

    private func layerInfo(id: String, kind: AdaptiveLayerInfo.Kind, label: String,
                           state: AdaptiveLimitState, now: Date) -> AdaptiveLayerInfo {
        let cool = state.cooldownUntil > now ? state.cooldownUntil : nil
        let probe = state.nextProbeAt > now ? state.nextProbeAt : nil
        return AdaptiveLayerInfo(id: id, kind: kind, label: label,
                                 current: state.current, safe: state.safe,
                                 floor: state.floor, cap: state.cap,
                                 cooldownUntil: cool, nextProbeAt: probe,
                                 probeBackoff: state.probeBackoff,
                                 lastSpeed: state.lastWindowSpeed,
                                 probeFailCount: state.probeFailCount)
    }

    private static func speedText(_ speed: Double) -> String {
        if speed >= 1024 * 1024 {
            return String(format: "%.1f MB/s", speed / (1024 * 1024))
        }
        if speed >= 1024 {
            return String(format: "%.0f KB/s", speed / 1024)
        }
        return String(format: "%.0f B/s", speed)
    }
}
