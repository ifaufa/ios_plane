import Foundation

/// 字幕下载：支持单文件（.vtt/.srt/.ass）与 HLS 字幕流（m3u8 分片 VTT，需合并）
enum SubtitleFetcher {
    struct Result {
        var fileName: String
        var text: String
        var isMerged: Bool
    }

    struct FetchError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: - 下载

    static func fetch(url: URL) async throws -> Result {
        if url.pathExtension.lowercased() == "m3u8" {
            return try await fetchHLS(url: url)
        }
        let data = try await load(url)
        guard let text = decode(data), !text.isEmpty else {
            throw FetchError(message: "字幕内容为空或无法解析")
        }
        let name = url.lastPathComponent.isEmpty ? "subtitle.vtt" : url.lastPathComponent
        return Result(fileName: name, text: text, isMerged: false)
    }

    private static func load(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (key, value) in RequestSettings.headers(for: url) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FetchError(message: "没有 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FetchError(message: "HTTP \(http.statusCode)（链接可能已过期）")
        }
        return data
    }

    private static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let text = String(data: data, encoding: gb) { return text }
        return String(data: data, encoding: .isoLatin1)
    }

    // MARK: - HLS 字幕流合并

    private static func fetchHLS(url: URL) async throws -> Result {
        let playlistData = try await load(url)
        guard let playlist = decode(playlistData) else {
            throw FetchError(message: "字幕播放列表无法解析")
        }

        var entries: [(duration: Double, uri: String)] = []
        var pending: Double?
        for raw in playlist.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                pending = Double(value) ?? 0
            } else if !line.isEmpty, !line.hasPrefix("#"), let duration = pending {
                entries.append((duration, line))
                pending = nil
            }
        }
        guard !entries.isEmpty else {
            throw FetchError(message: "字幕播放列表里没有分片")
        }

        var cues: [(start: Double, end: Double, text: String)] = []
        var offset: Double = 0
        for entry in entries {
            defer { offset += entry.duration }
            guard let partURL = URL(string: entry.uri, relativeTo: url) else { continue }
            guard let data = try? await load(partURL), let text = decode(data) else { continue }
            cues.append(contentsOf: parseVTT(text, offset: offset))
        }
        guard !cues.isEmpty else {
            throw FetchError(message: "合并后的字幕为空")
        }
        cues.sort { $0.start < $1.start }

        let name = url.deletingPathExtension().lastPathComponent + ".vtt"
        return Result(fileName: name, text: buildVTT(cues), isMerged: true)
    }

    private static func parseVTT(_ text: String, offset: Double) -> [(start: Double, end: Double, text: String)] {
        var cues: [(Double, Double, String)] = []
        var current: (Double, Double)?
        var buffer: [String] = []

        func flush() {
            guard let (start, end) = current else { buffer.removeAll(); return }
            let body = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                cues.append((start + offset, end + offset, body))
            }
            buffer.removeAll()
        }

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.contains("-->") {
                flush()
                let parts = line.components(separatedBy: "-->")
                if parts.count >= 2,
                   let start = parseTime(parts[0]),
                   let end = parseTime(parts[1].components(separatedBy: " ").first ?? "") {
                    current = (start, max(start, end))
                } else {
                    current = nil
                }
                continue
            }
            if line.isEmpty {
                flush()
                current = nil
                continue
            }
            if line.hasPrefix("WEBVTT") || line.hasPrefix("NOTE") { continue }
            if current != nil { buffer.append(line) }
        }
        flush()
        return cues
    }

    private static func parseTime(_ raw: String) -> Double? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        switch parts.count {
        case 3:
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
            return h * 3600 + m * 60 + s
        case 2:
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60 + s
        default:
            return nil
        }
    }

    private static func buildVTT(_ cues: [(start: Double, end: Double, text: String)]) -> String {
        var output = "WEBVTT\n\n"
        for cue in cues {
            output += timeText(cue.start) + " --> " + timeText(cue.end) + "\n"
            output += cue.text + "\n\n"
        }
        return output
    }

    private static func timeText(_ seconds: Double) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        let h = ms / 3_600_000
        let m = (ms % 3_600_000) / 60_000
        let s = (ms % 60_000) / 1000
        let f = ms % 1000
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, f)
    }

    // MARK: - 保存

    /// 保存到目标视频的 subtitles/ 目录；video 为 nil 时存到 _subtitleInbox（待用字幕）
    @discardableResult
    static func save(_ result: Result,
                     to video: VideoItem?,
                     libraryNameHint: String?) throws -> URL {
        let fm = FileManager.default
        let dir: URL
        if let video, let segDir = segmentDirectoryIfAvailable(video) {
            dir = segDir.appendingPathComponent("subtitles", isDirectory: true)
        } else {
            dir = VideoLibrary.assetsDir.appendingPathComponent("_subtitleInbox", isDirectory: true)
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var base = (result.fileName as NSString).deletingPathExtension
        if base.isEmpty { base = "subtitle" }
        if let hint = libraryNameHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            base = sanitize(hint)
        }
        // 统一存为 .vtt（srt 内容也能被解析器识别，但 vtt 更通用）
        let ext = result.text.hasPrefix("WEBVTT") ? "vtt" : (result.fileName as NSString).pathExtension.lowercased()
        let finalExt = ext.isEmpty ? "vtt" : ext

        var destination = dir.appendingPathComponent(base + "." + finalExt)
        var index = 2
        while fm.fileExists(atPath: destination.path) {
            destination = dir.appendingPathComponent(base + "-" + String(index) + "." + finalExt)
            index += 1
        }
        try result.text.write(to: destination, atomically: true, encoding: .utf8)
        return destination
    }

    private static func segmentDirectoryIfAvailable(_ item: VideoItem) -> URL? {
        let fm = FileManager.default
        if item.fileName.lowercased().hasSuffix(".m3u8") {
            let dir = VideoLibrary.assetsDir.appendingPathComponent((item.fileName as NSString).deletingLastPathComponent)
            return fm.fileExists(atPath: dir.path) ? dir : nil
        }
        if let name = item.segmentDirName, !name.isEmpty {
            let dir = VideoLibrary.assetsDir.appendingPathComponent(name, isDirectory: true)
            return fm.fileExists(atPath: dir.path) ? dir : nil
        }
        return nil
    }

    private static func sanitize(_ text: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return text.components(separatedBy: invalid).joined(separator: "_")
    }

    /// 待用字幕目录里的文件（供播放器手动载入）
    static func inboxFiles() -> [URL] {
        let dir = VideoLibrary.assetsDir.appendingPathComponent("_subtitleInbox", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { SubtitleParser.supportedExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
