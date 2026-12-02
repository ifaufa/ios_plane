import Foundation
import AVFoundation

/// 片头/片尾建议：音频能量启发式（仅 MP4/单体文件；分片先提示手动标记）
enum IntroOutroAnalyzer {
    struct Suggestion {
        var intro: Double
        var outro: Double
        var reason: String
    }

    /// 返回建议值；nil 表示置信度不足（宁可不给）
    static func analyze(url: URL, duration: Double) async -> Suggestion? {
        guard duration > 120 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }

        // 片头：前 8 分钟
        let introEnd = min(480, duration)
        let head = await envelope(asset: asset, track: track,
                                  start: 0, length: introEnd)
        // 片尾：最后 5 分钟
        let tailLength = min(300, duration)
        let tail = await envelope(asset: asset, track: track,
                                  start: max(0, duration - tailLength), length: tailLength)

        guard let headRMS = head, !headRMS.isEmpty else { return nil }
        let median = headRMS.sorted()[headRMS.count / 2]
        guard median > 0.0005 else { return nil }

        // 片头：连续 ≥15 秒的高能量段（主题曲）
        var introSeconds: Double = 0
        var runStart: Double = -1
        for (index, value) in headRMS.enumerated() {
            let t = Double(index) * 0.5
            if value > median * 1.6 {
                if runStart < 0 { runStart = t }
                if t - runStart >= 15 {
                    introSeconds = max(3, runStart + 3)
                    break
                }
            } else if runStart >= 0, t - runStart < 15 {
                runStart = -1
            }
        }

        // 片尾：末尾连续 ≥10 秒的近静音
        var outroSeconds: Double = 0
        if let tailRMS = tail, !tailRMS.isEmpty {
            let tailMedian = tailRMS.sorted()[tailRMS.count / 2]
            for index in stride(from: tailRMS.count - 1, through: 0, by: -1) {
                let value = tailRMS[index]
                guard value < max(0.0008, tailMedian * 0.25) else { break }
                outroSeconds = Double(tailRMS.count - index) * 0.5
                if outroSeconds > 120 { break }
            }
            if outroSeconds < 10 { outroSeconds = 0 }
        }

        guard introSeconds >= 5 || outroSeconds >= 10 else { return nil }
        // 钳制
        if introSeconds > 300 { introSeconds = 0 }
        if outroSeconds > 600 { outroSeconds = 0 }
        if introSeconds + outroSeconds > duration * 0.4 { return nil }
        return Suggestion(intro: introSeconds, outro: outroSeconds, reason: "音频能量分析")
    }

    /// 按 0.5 秒统计 RMS（读指定区间）
    private static func envelope(asset: AVURLAsset,
                                 track: AVAssetTrack,
                                 start: Double,
                                 length: Double) async -> [Float]? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 8000,
            AVNumberOfChannelsKey: 1
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                duration: CMTime(seconds: length, preferredTimescale: 600))
        reader.timeRange = range
        guard reader.startReading() else { return nil }

        var values: [Float] = []
        var accumulator: Double = 0
        var sampleCount: Int = 0
        let perBucket = 4000   // 8000Hz * 0.5s

        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var lengthAtOffset = 0
            var totalLength = 0
            var pointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block,
                                              atOffset: 0,
                                              lengthAtOffsetOut: &lengthAtOffset,
                                              totalLengthOut: &totalLength,
                                              dataPointerOut: &pointer) == noErr,
                  let base = pointer else { continue }
            let samples = totalLength / 2
            base.withMemoryRebound(to: Int16.self, capacity: samples) { p in
                for index in 0..<samples {
                    let value = Double(p[index]) / 32768.0
                    accumulator += value * value
                    sampleCount += 1
                    if sampleCount >= perBucket {
                        values.append(Float((accumulator / Double(sampleCount)).squareRoot()))
                        accumulator = 0
                        sampleCount = 0
                    }
                }
            }
            CMSampleBufferInvalidate(buffer)
        }
        reader.cancelReading()
        return values
    }
}
