import Foundation

/// 断点（DISCONTINUITY）插入内容识别与剔除
/// S1（默认）：编码参数与主段不一致的区间判为插入内容
/// S2（可选开关）：断点处更换密钥的区间也判为插入内容
/// S3（可选，默认开）：重复片段判定（同一批分片内容重复出现 → 广告重复投放）
enum AdFilter {
    static let dropKeyChangedKey = "segments.dropKeyChanged"
    /// S1 判定模式：false=分辨率（默认），true=编码参数指纹
    static let fingerprintKey = "segments.adDetectFingerprint"
    /// S3 重复片段判定开关
    static let duplicateKey = "segments.adDetectDuplicate"

    static var duplicateEnabled: Bool {
        (UserDefaults.standard.object(forKey: duplicateKey) as? Bool) ?? true
    }

    struct Result {
        var excluded: [Int]
        var descriptions: [String]
    }

    private struct Block {
        let start: Int
        let end: Int
    }

    /// 分析并返回应剔除的分片索引（不修改 state）
    static func analyze(state: SegmentJobState, dir: URL, dropKeyChanged: Bool,
                        useFingerprint: Bool = false, detectDuplicate: Bool = false) -> Result {
        let total = state.segmentURLs.count
        guard total > 0 else { return Result(excluded: [], descriptions: []) }
        let rawDisc = (state.discontinuities ?? []).filter { $0 > 0 && $0 < total }.sorted()
        let keyChanges = Set(state.keyChanges ?? [])
        let modeText = useFingerprint ? "指纹" : "分辨率"

        // 分块：把 0 作为起点（片头块），断点 >0 作为新块起点
        var starts = [0] + rawDisc
        starts = Array(Set(starts)).sorted()
        var blocks: [Block] = []
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1] : total
            if start < end { blocks.append(Block(start: start, end: end)) }
        }
        func blockDuration(_ b: Block) -> Double {
            var sum = 0.0
            for i in b.start..<min(b.end, state.durations.count) {
                sum += state.durations[i]
            }
            return sum > 0 ? sum : Double(b.end - b.start)
        }
        let baseBlock = blocks.max { a, b in
            let da = blockDuration(a)
            let db = blockDuration(b)
            if da == db { return (a.end - a.start) < (b.end - b.start) }
            return da < db
        }
        let base: VideoParams? = rawDisc.isEmpty ? nil :
            (baseBlock.flatMap { probeParams(dir: dir, index: $0.start) }
             ?? probeParams(dir: dir, index: 0))

        var excludedSet = Set<Int>()
        var descriptions: [String] = []

        func addExclusion(_ range: Range<Int>, _ desc: String) {
            let fresh = range.filter { !excludedSet.contains($0) }
            guard !fresh.isEmpty else { return }
            excludedSet.formUnion(fresh)
            descriptions.append(desc)
        }

        // S1 / S2：断点分块参数 / 密钥判定
        if !rawDisc.isEmpty, let base = base {
            for b in blocks {
                if let baseBlock, b.start == baseBlock.start { continue }
                let start = b.start
                let end = b.end
                guard start < end else { continue }

                if dropKeyChanged, start > 0, keyChanges.contains(start) {
                    addExclusion(start..<end, "#\(start + 1)–#\(end)（断点处更换密钥）")
                    continue
                }

                var candidate: VideoParams?
                var sampleIndex = start
                while sampleIndex < end, candidate == nil {
                    candidate = probeParams(dir: dir, index: sampleIndex)
                    sampleIndex += 1
                }
                guard let cand = candidate else { continue }

                let candKey = useFingerprint ? (cand.fingerprint ?? "\(cand.width)x\(cand.height)")
                                             : "\(cand.width)x\(cand.height)"
                let baseKey = useFingerprint ? (base.fingerprint ?? "\(base.width)x\(base.height)")
                                             : "\(base.width)x\(base.height)"
                if candKey != baseKey {
                    addExclusion(start..<end, "#\(start + 1)–#\(end)（\(modeText) \(cand.summary) ≠ 主段 \(base.summary)）")
                }
            }
        }

        // S3：重复片段判定（同分辨率同编码参数广告也能识别）
        if detectDuplicate {
            var dup = detectDuplicateHashes(total: total, hashes: state.segmentHashes ?? [:])
            // 分片 URL 重复出现也是辅助信号
            var urlCounts: [String: Int] = [:]
            for u in state.segmentURLs { urlCounts[u, default: 0] += 1 }
            for (i, u) in state.segmentURLs.enumerated() where (urlCounts[u] ?? 0) >= 2 {
                dup.insert(i)
            }
            if !dup.isEmpty {
                if !rawDisc.isEmpty {
                    // 有断点：只在非主块内剔除含重复证据的整块
                    let mainStart = baseBlock?.start
                    for b in blocks {
                        if let mainStart, b.start == mainStart { continue }
                        let hits = (b.start..<b.end).filter { dup.contains($0) }
                        guard !hits.isEmpty else { continue }
                        let hitText = hits.map { String($0 + 1) }.joined(separator: ",")
                        addExclusion(b.start..<b.end,
                                     "#\(b.start + 1)–#\(b.end)（重复片段：命中 #\(hitText)）")
                    }
                } else {
                    // 无断点：只剔除重复分片，且要求重复分片总时长不超过全片 35%，降低误删风险
                    let totalDur = state.durations.reduce(0, +)
                    let dupDur = dup.reduce(0.0) { sum, idx in
                        sum + (idx < state.durations.count ? state.durations[idx] : 0)
                    }
                    let limit = max(0.0, totalDur) * 0.35
                    if totalDur <= 0 || dupDur <= limit {
                        let sortedDup = dup.sorted()
                        var groups: [[Int]] = []
                        var run: [Int] = []
                        for i in sortedDup {
                            if let last = run.last, i == last + 1 {
                                run.append(i)
                            } else {
                                if !run.isEmpty { groups.append(run) }
                                run = [i]
                            }
                        }
                        if !run.isEmpty { groups.append(run) }
                        for g in groups {
                            if let first = g.first, let last = g.last {
                                addExclusion(first..<(last + 1),
                                             "#\(first + 1)–#\(last + 1)（重复片段：与其它位置内容相同）")
                            }
                        }
                    }
                }
            }
        }

        return Result(excluded: excludedSet.sorted(), descriptions: descriptions)
    }

    /// 找出出现在 ≥2 处的分片索引（按完整文件 SHA-256）
    private static func detectDuplicateHashes(total: Int, hashes: [String: String]) -> Set<Int> {
        var groups: [String: [Int]] = [:]
        for i in 0..<total {
            guard let h = hashes[String(i)], !h.isEmpty else { continue }
            groups[h, default: []].append(i)
        }
        var out = Set<Int>()
        for (_, list) in groups where list.count >= 2 {
            out.formUnion(list)
        }
        return out
    }

    struct VideoParams {
        var width: Int
        var height: Int
        var fingerprint: String?
        var summary: String
    }

    /// 读取分片首部的视频参数（分辨率 + SPS/PPS 指纹）
    private static func probeParams(dir: URL, index: Int) -> VideoParams? {
        let url = dir.appendingPathComponent(LocalHLS.fileName(index: index))
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let demuxer = TSDemuxer()
        var consumed = 0
        while consumed < 3 << 20 {
            guard let chunk = try? handle.read(upToCount: 256 << 10), !chunk.isEmpty else { break }
            demuxer.consume(chunk)
            consumed += chunk.count
            if let info = demuxer.videoInfo() {
                let hash = MediaCrypto.sha256Hex(info.sps + info.pps).prefix(8)
                let summary = "\(info.width)x\(info.height) SPS=\(info.sps.count)B PPS=\(info.pps.count)B p\(info.profileLevel.0) fp=\(hash)"
                return VideoParams(width: info.width,
                                   height: info.height,
                                   fingerprint: "\(info.width)x\(info.height)-\(info.profileLevel.0)-\(hash)",
                                   summary: summary)
            }
        }
        return nil
    }
}
