import Foundation
import AVFoundation

/// 分片态视频转 MP4：TS 走自研无损转封装；失败再降级系统导出
enum MediaConverter {
    struct ConversionError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func convertToMP4(item: VideoItem,
                             onProgress: ((Double) -> Void)? = nil) async throws -> (fileName: String, duration: Double, fileSize: Int64, segmentDirName: String?) {
        guard (UserDefaults.standard.object(forKey: FeatureFlags.convertKey) as? Bool) ?? true else {
            throw ConversionError(message: "已在设置中关闭「允许分片转 MP4」，如需转换请先在 设置 → 下载引擎 中打开")
        }
        guard item.fileName.lowercased().hasSuffix(".m3u8") else {
            throw ConversionError(message: "该视频已经是单体文件，无需转换")
        }
        let fm = FileManager.default
        let dir = VideoLibrary.assetsDir.appendingPathComponent((item.fileName as NSString).deletingLastPathComponent)
        guard let state = loadState(dir: dir) else {
            throw ConversionError(message: "缺少分片状态文件，无法转换")
        }
        if state.mixedParams == true {
            throw ConversionError(message: "该条目由「不同编码参数」的片段合并而成，无法转 MP4（播放可以，但转封装会产出坏文件）")
        }

        cleanStaleTemps(in: dir)

        // 编码预检：10-bit H.264 无法在 App 内解码/封装，提前明确失败
        let verdict = CodecProbe.probeLocal(dir: dir)
        DiagnosticsLog.write("[转MP4] 编码预检 \(verdict.detail)")
        if !verdict.supported {
            throw ConversionError(message: "该视频为 \(verdict.detail)，iOS 不支持解码，无法在 App 内转为 MP4。建议用外部播放器或电脑处理。")
        }

        let dirSize = directorySize(dir)
        let estimatedFinal = Int64(Double(dirSize) * 0.75)
        let audioSpool = Int64(Double(dirSize) * 0.12)
        // 分段转换会在磁盘上同时存在「各段 part 文件」与「合并后的成品」，仅非直写模式才需要计入
        let directEnabledEarly = (UserDefaults.standard.object(forKey: "mp4UseDirectMuxer") as? Bool) ?? true
        let segmentedParts = (!directEnabledEarly && dirSize > 1_200_000_000) ? Int64(Double(dirSize) * 0.85) : 0
        let safetyMargin: Int64 = 1024 * 1024 * 1024
        let required = dirSize + estimatedFinal + audioSpool + segmentedParts + safetyMargin
        if let available = availableCapacity() {
            DiagnosticsLog.write(String(format: "[转MP4] 空间预检 分片=%.2fGB 库内记录=%.2fGB 预估成品=%.2fGB 音频临时=%.2fGB 分段中间=%.2fGB 余量=1.00GB 可用=%.2fGB 需求=%.2fGB",
                                        Double(dirSize) / 1_073_741_824,
                                        Double(item.fileSize) / 1_073_741_824,
                                        Double(estimatedFinal) / 1_073_741_824,
                                        Double(audioSpool) / 1_073_741_824,
                                        Double(segmentedParts) / 1_073_741_824,
                                        Double(available) / 1_073_741_824,
                                        Double(required) / 1_073_741_824))
            if available < required {
                throw ConversionError(message: String(format: "空间不足：分片 %.1f GB + 预估成品 %.1f GB + 临时文件 %.1f GB + 安全余量 1.0 GB，共需约 %.1f GB，当前仅剩 %.1f GB。原分片已保留。",
                                                     Double(dirSize) / 1_073_741_824,
                                                     Double(estimatedFinal) / 1_073_741_824,
                                                     Double(audioSpool) / 1_073_741_824,
                                                     Double(required) / 1_073_741_824,
                                                     Double(available) / 1_073_741_824))
            }
        }

        let outputName = UUID().uuidString + ".mp4"
        let outputURL = VideoLibrary.assetsDir.appendingPathComponent(outputName)
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        // 只有真正交付成功（返回给调用方并写入台账）才保留产物；
        // 任何中途抛错都自动清理，避免 Assets 里堆积"无列表的 mp4"
        var delivered = false
        defer {
            if !delivered {
                try? fm.removeItem(at: outputURL)
                DiagnosticsLog.write("[转MP4] 转换未完成，已清理临时产物 \(outputName)")
            }
        }

        var produced = false
        ThumbnailService.isPaused = true
        defer { ThumbnailService.isPaused = false }

        // 0) 自研封装直写（默认）：一次产出最终 MP4，绕开 AVAssetWriter 的样本校验
        let useDirectMuxer = (UserDefaults.standard.object(forKey: "mp4UseDirectMuxer") as? Bool) ?? true
        if useDirectMuxer {
            do {
                let start = Date()
                try await AVRemuxPipeline.remuxDirect(state: state, dir: dir, destination: outputURL, upperBound: dirSize, onProgress: onProgress)
                let asset = AVURLAsset(url: outputURL)
                let videoCount = ((try? await asset.loadTracks(withMediaType: .video)) ?? []).count
                let audioCount = ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).count
                let duration = ((try? await asset.load(.duration))?.seconds) ?? 0
                let hasStss = MP4Inspector.describe(outputURL).contains("stss(")
                let audioPlayable = await Self.hasDecodableAudio(outputURL)
                let verifyText = String(format: "[转MP4] 自研封装校验 耗时 %.1fs 视频轨=%d 音频轨=%d stss=%@ 时长=%.1fs",
                                        Date().timeIntervalSince(start), videoCount, audioCount,
                                        hasStss ? "已写入" : "未写入", duration)
                DiagnosticsLog.write(verifyText + (audioPlayable ? " 音频可解" : " 音频不可解"))
                MP4StrictValidator.dumpCodecInfo(outputURL)
                // D1：严格结构校验（模拟外部解析器）
                let strict = MP4StrictValidator.validate(outputURL)
                if strict.hasFatal {
                    try? fm.removeItem(at: outputURL)
                    throw PlaylistError.network("转换失败：结构校验未通过（\(strict.summary)）")
                }
                guard videoCount == 1, audioCount >= 1, hasStss, audioPlayable, duration > 1 else {
                    try? fm.removeItem(at: outputURL)
                    throw PlaylistError.network("转换失败：自研封装产物校验未通过（视频轨=\(videoCount) 音频轨=\(audioCount) stss=\(hasStss ? "有" : "无") 时长=\(String(format: "%.1f", duration))s）")
                }
                produced = true
            } catch {
                // 产物可能已完整写入（例如仅收尾判定抛错）：先校验，能用就按成功处理
                let rescuedAsset = AVURLAsset(url: outputURL)
                let rescuedVideo = ((try? await rescuedAsset.loadTracks(withMediaType: .video)) ?? []).count
                let rescuedAudio = ((try? await rescuedAsset.loadTracks(withMediaType: .audio)) ?? []).count
                let rescuedStss = MP4Inspector.describe(outputURL).contains("stss(")
                let rescuedSize = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                DiagnosticsLog.write("[转MP4] 自研封装抛错：\(error.localizedDescription)｜产物 大小=\(rescuedSize)B 视频轨=\(rescuedVideo) 音频轨=\(rescuedAudio) stss=\(rescuedStss ? "有" : "无")")
                if rescuedVideo == 1, rescuedAudio >= 1, rescuedStss, rescuedSize > 1_000_000 {
                    DiagnosticsLog.write("[转MP4] 产物结构完整，按成功处理")
                    produced = true
                } else {
                    try? fm.removeItem(at: outputURL)
                    throw error
                }
            }
        }

        // 1) 自研解复用 + AVAssetWriter（视频轨已验证正确）
        //    S1：通过格式描述扩展提供完整 esds；S2：视频-only + 自建音频轨合并；S3：保留画面版本
        let fm2 = FileManager.default
        let tryS1 = UserDefaults.standard.bool(forKey: "mp4TryS1")
        if tryS1 {
        do {
            let start = Date()
            try await AVRemuxPipeline.remux(state: state, dir: dir, destination: outputURL,
                                            onProgress: onProgress, videoOnly: false, audioFormatFlags: 2)
            let sizeAfter = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if let asc = AVRemuxPipeline.lastAudioASC, !asc.isEmpty {
                let fixLog = MP4AudioFixer.fix(url: outputURL, asc: asc,
                                               sampleRate: AVRemuxPipeline.lastAudioSampleRate,
                                               audioChannels: AVRemuxPipeline.lastAudioChannels)
                let sizePatched = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                DiagnosticsLog.write("[转MP4] esds 修补：\(fixLog)（文件 \(sizeAfter)B → \(sizePatched)B）")
            }
            DiagnosticsLog.write("[转MP4] 音频轨诊断 \(MP4AudioFixer.inspectAudioTrack(url: outputURL))")
            let audioCount = ((try? await AVURLAsset(url: outputURL).loadTracks(withMediaType: .audio)) ?? []).count
            DiagnosticsLog.write(String(format: "[转MP4] S1 完成 耗时 %.1fs 产物轨道 音频=%d", Date().timeIntervalSince(start), audioCount))
            if audioCount > 0 {
                produced = true
            } else {
                DiagnosticsLog.write("[转MP4] S1 无音轨，改用 S2（自建音频轨）")
            }
        } catch {
            DiagnosticsLog.write("[转MP4] S1 失败：\(error.localizedDescription)")
        }
        }

        // S2-分段：大文件先分段转，避免单个 writer 处理 2GB+ 产物导致内存积压
        if !produced, dirSize > 1_200_000_000 {
            do {
                try await convertSegmented(state: state, dir: dir, outputURL: outputURL, dirSize: dirSize, onProgress: onProgress)
                produced = true
            } catch {
                DiagnosticsLog.write("[转MP4] 分段转换失败：\(error.localizedDescription)")
            }
        }

        // S2：视频-only 转换 + 收集音频帧 + 自建音频轨合并
        if !produced {
            do {
                let start = Date()
                AVRemuxPipeline.collectedAudioFrames = []
                try await AVRemuxPipeline.remux(state: state, dir: dir, destination: outputURL,
                                                onProgress: onProgress, videoOnly: true, collectAudio: true)
                let asc = AVRemuxPipeline.lastAudioASC ?? Data()
                let rate = max(8000, AVRemuxPipeline.lastAudioSampleRate)
                let channels = max(1, AVRemuxPipeline.lastAudioChannels)
                guard let spoolURL = AVRemuxPipeline.lastAudioSpoolURL else {
                    throw PlaylistError.network("转换失败：音频临时文件缺失")
                }
                defer { try? FileManager.default.removeItem(at: spoolURL) }
                // 原地合并：直接在 AVAssetWriter 产出的文件上追加音频 + 重写 moov，
                // 音频帧流式从临时文件读取，不产生第三份副本、内存零驻留
                let buildLog = try AudioTrackBuilder.mergeInPlace(videoURL: outputURL,
                                                                  audioSpoolURL: spoolURL,
                                                                  audioFrameSizes: AVRemuxPipeline.lastAudioFrameSizes,
                                                                  sampleRate: rate,
                                                                  channels: channels,
                                                                  asc: asc,
                                                                  keyframeIndices: AVRemuxPipeline.lastKeyframeIndices)
                DiagnosticsLog.write("[转MP4] \(buildLog)")

                // 产物级校验：视频 1 条 + 音频 1 条 + stss 已写入，任一不满足即明确失败（不静默降级）
                let builtAsset = AVURLAsset(url: outputURL)
                let audioCount = ((try? await builtAsset.loadTracks(withMediaType: .audio)) ?? []).count
                let videoCount = ((try? await builtAsset.loadTracks(withMediaType: .video)) ?? []).count
                let wroteStss = MP4Inspector.describe(outputURL).contains("stss(")
                DiagnosticsLog.write(String(format: "[转MP4] S2 完成 耗时 %.1fs 产物轨道 视频=%d 音频=%d stss=%@",
                                            Date().timeIntervalSince(start), videoCount, audioCount,
                                            wroteStss ? "已写入" : "未写入"))

                MP4StrictValidator.dumpCodecInfo(outputURL)
                if videoCount != 1 || audioCount < 1 || !wroteStss {
                    var reasons: [String] = []
                    if videoCount != 1 { reasons.append("产物视频轨=\(videoCount)") }
                    if audioCount < 1 { reasons.append("产物无音频轨") }
                    if !wroteStss { reasons.append("stss 未写入") }
                    throw PlaylistError.network("转换失败：\(reasons.joined(separator: "，"))。可在设置中关闭“转换时写入同步样本表(stss)”后重试，或反馈该日志")
                }
                produced = true
            } catch {
                DiagnosticsLog.write("[转MP4] S2 失败：\(error.localizedDescription)")
            }
        }

        // S3：兜底——只要有画面就保留（不再整体失败）
        if !produced, fm2.fileExists(atPath: outputURL.path) {
            let videoCount = ((try? await AVURLAsset(url: outputURL).loadTracks(withMediaType: .video)) ?? []).count
            if videoCount > 0 {
                produced = true
                DiagnosticsLog.write("[转MP4] S3：保留画面版本（无音轨）")
            }
        }
        // 2) fMP4 或自研失败：走 AVFoundation（HLS 资产）
        //    大文件跳过：该路径对 HLS 基本不可用（Operation Stopped），且会大量占用内存导致被杀
        if !produced, dirSize > 1_000_000_000 {
            DiagnosticsLog.write("[转MP4] 跳过 AVFoundation 兜底（源 \(dirSize / (1024 * 1024))MB 过大）")
        }
        if !produced, dirSize <= 1_000_000_000 {
            do {
                let playlist = dir.appendingPathComponent("index.m3u8")
                let session = try LocalHLS.open(playlistURL: playlist)
                defer { session.stop() }
                let httpURL = session.url
                try await TSRemuxer.remux(source: httpURL, destination: outputURL)
                produced = true
                DiagnosticsLog.write("[转MP4] AVFoundation 转封装成功")
            } catch {
                DiagnosticsLog.write("[转MP4] AVFoundation 转封装失败：\(error.localizedDescription)")
            }
        }

        // 3) 最后兜底：合并后用系统导出（可能重编码）
        //    大文件（>1.5G）跳过：历史上该路径在导出 3G+ 文件时会内存暴涨被系统杀掉
        if !produced {
            if dirSize > 1_500_000_000 {
                DiagnosticsLog.write("[转MP4] 跳过系统导出兜底（源 \(dirSize / (1024 * 1024))MB 过大，避免内存崩溃）")
            } else {
                let report = try LocalHLS.merge(state: state, dir: dir, container: state.container)
                let mergedURL = report.url
                defer { try? fm.removeItem(at: mergedURL) }
                try await LocalHLS.exportMP4(from: mergedURL, to: outputURL)
                produced = true
            }
        }

        DiagnosticsLog.write("[转MP4] 结构自检 \(MP4Inspector.describe(outputURL))")

        let verify = await LocalHLS.verifyByPlayer(outputURL)
        let trackInfo = await describeTracks(outputURL)
        DiagnosticsLog.write("[转MP4] 轨道信息 \(trackInfo)")

        guard verify.playable, verify.duration > 1 else {
            // 产物无效（无轨道/不可播）：直接删除，避免占用空间并误导用户
            let size = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try? fm.removeItem(at: outputURL)
            DiagnosticsLog.write("[转MP4] 校验未通过，已删除无效产物 \(outputURL.lastPathComponent)（\(size / 1024)KB）")
            let bigFileHint = dirSize > 2_000_000_000
                ? "。源较大，若多次失败建议关闭其它 App 后重试，或用「导出分片」在电脑上转换"
                : ""
            throw ConversionError(message: "转换后校验失败（\(verify.detail)；\(trackInfo)）。原分片已保留，产物 \(outputName) 也在「文件」App 里，可导出到电脑用 VLC 验证\(bigFileHint)。")
        }

        let segmentDirName = (item.fileName as NSString).deletingLastPathComponent
        let keepSegments = (UserDefaults.standard.object(forKey: "mp4KeepSegments") as? Bool) ?? true
        let attrs = try? fm.attributesOfItem(atPath: outputURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if keepSegments {
            DiagnosticsLog.write("[转MP4] 完成 时长=\(String(format: "%.1f", verify.duration))s 大小=\(size)B 已保留分片（约 \(dirSize / (1024 * 1024))MB）")
            delivered = true
            return (outputName, verify.duration, size, segmentDirName)
        } else {
            try? fm.removeItem(at: dir)
            DiagnosticsLog.write("[转MP4] 完成 时长=\(String(format: "%.1f", verify.duration))s 大小=\(size)B 已删除分片")
            delivered = true
            return (outputName, verify.duration, size, nil)
        }
    }

    // MARK: - 工具

    private static func describeTracks(_ url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.load(.tracks), !tracks.isEmpty else {
            return "无轨道"
        }
        var parts: [String] = []
        for track in tracks {
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let range = (try? await track.load(.timeRange))?.duration.seconds ?? 0
            if track.mediaType == .audio {
                var description = "soun"
                if let formats = try? await track.load(.formatDescriptions), let first = formats.first,
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(first)?.pointee {
                    description += " \(Int(asbd.mChannelsPerFrame))ch/\(Int(asbd.mSampleRate))Hz"
                }
                parts.append("\(description) \(String(format: "%.1f", range))s")
            } else {
                parts.append("\(track.mediaType.rawValue) \(Int(size.width))x\(Int(size.height)) \(String(format: "%.1f", range))s")
            }
        }
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        return "总时长=\(String(format: "%.1f", duration))s | " + parts.joined(separator: " | ")
    }

    /// 导出合并 TS（电脑端可用 ffmpeg -i merged.ts -c copy out.mp4 无损转换）
    static func exportMergedTS(dir: URL, title: String) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            guard let state = loadState(dir: dir) else {
                throw ConversionError(message: "缺少任务状态（state.json）")
            }
            let report = try LocalHLS.merge(state: state, dir: dir, container: state.container)
            let ext = report.url.pathExtension.isEmpty ? "ts" : report.url.pathExtension
            let base = title.isEmpty ? UUID().uuidString : title.replacingOccurrences(of: "/", with: "_")
            let dest = VideoLibrary.assetsDir.appendingPathComponent("\(base)-合并.\(ext)")
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: report.url, to: dest)
            let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            DiagnosticsLog.write("[导出TS] 完成 \(dest.lastPathComponent) \(size)B")
            return dest
        }.value
    }
    private static func loadState(dir: URL) -> SegmentJobState? {
        let stateURL = dir.appendingPathComponent("state.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: stateURL),
           let state = try? decoder.decode(SegmentJobState.self, from: data) {
            return state
        }
        // 回退：没有 state.json（剪辑产物 / 外部导入的分片）→ 按 index.m3u8 合成
        let indexURL = dir.appendingPathComponent("index.m3u8")
        guard let entries = HLSEditor.parsePlaylist(indexURL) else { return nil }
        let durations = entries.map { $0.duration }
        DiagnosticsLog.write("[转MP4] 无 state.json，按 index.m3u8 合成状态（段=" + String(entries.count) + "）")
        return SegmentJobState(id: dir.lastPathComponent,
                               title: dir.lastPathComponent,
                               sourceURL: "local://" + dir.lastPathComponent,
                               container: "ts",
                               segmentURLs: entries.map { $0.uri },
                               durations: durations,
                               completed: Array(0..<entries.count),
                               mediaSequence: 0,
                               totalDuration: durations.reduce(0, +),
                               createdAt: Date(),
                               updatedAt: Date(),
                               initURL: nil,
                               keyURI: nil,
                               keyIV: nil,
                               paused: true,
                               failure: nil,
                               discontinuities: nil,
                               keyChanges: nil,
                               excluded: nil,
                               pendingParse: false)
    }

    /// 清理下载中断/历史转换遗留的临时文件，避免虚增分片目录大小
    private static func cleanStaleTemps(in dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        var removed = 0
        var freed: Int64 = 0
        for url in items {
            let name = url.lastPathComponent.lowercased()
            let isTemp = name.hasSuffix(".part") || name.hasSuffix(".tmp")
                || name.hasSuffix(".download") || name.hasSuffix(".vonly.mp4")
                || name == "merged.ts" || name == "merged.mp4"
            guard isTemp else { continue }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if (try? fm.removeItem(at: url)) != nil {
                removed += 1
                freed += Int64(size)
            }
        }
        if removed > 0 {
            DiagnosticsLog.write("[转MP4] 清理残留临时文件 \(removed) 个，释放 \(freed / (1024 * 1024))MB")
        }
    }

    /// P3：用 AVAssetReader 实际解出前 2 秒音频，确认音轨真的能播（防"能转但没声音"）
    private static func hasDecodableAudio(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let track = (try? await asset.loadTracks(withMediaType: .audio))?.first else { return false }
        guard let reader = try? AVAssetReader(asset: asset) else { return false }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else {
            DiagnosticsLog.write("[转MP4] 音频自检：读取器启动失败 \(reader.error?.localizedDescription ?? "-")")
            return false
        }
        defer { reader.cancelReading() }
        var samples = 0
        while samples < 32_000, let buffer = output.copyNextSampleBuffer() {
            samples += CMSampleBufferGetNumSamples(buffer)
        }
        return samples > 0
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

    private static func availableCapacity() -> Int64? {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let values = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
