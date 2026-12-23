import Foundation
import SwiftUI

/// 字幕中心：管理当前视频的可用字幕、主/次轨选择与显示样式
@MainActor
final class SubtitleCenter: ObservableObject {
    static let shared = SubtitleCenter()

    @Published private(set) var tracks: [SubtitleTrack] = []
    @Published private(set) var primary: SubtitleTrack?
    @Published private(set) var secondary: SubtitleTrack?
    @Published private(set) var currentVideoID: UUID?

    // 显示样式（0/1/2 三档）
    @Published var fontSizeIndex: Int
    @Published var positionIndex: Int
    @Published var backgroundIndex: Int
    /// 0 白 1 黄 2 青 3 绿 4 粉
    @Published var colorIndex: Int
    /// 主字幕时间偏移（秒，叠加在轨道偏移之上）
    @Published var primaryOffset: Double = UserDefaults.standard.object(forKey: "sub.primary.offset") as? Double ?? 0
    /// 次字幕独立样式（颜色/背景/字号/位置/偏移）
    struct SubtitleStyle {
        var colorIndex = 1
        var backgroundIndex = 0
        var fontSizeIndex = 0
        var positionIndex = 0
        var offset: Double = 0
    }
    @Published var secondaryStyle = SubtitleCenter.loadSecondaryStyle()

    private static let fontKey = "subtitle.font"
    private static let posKey = "subtitle.pos"
    private static let bgKey = "subtitle.bg"
    private static let colorKey = "subtitle.color"

    private init() {
        let defaults = UserDefaults.standard
        fontSizeIndex = defaults.object(forKey: Self.fontKey) as? Int ?? 1
        positionIndex = defaults.object(forKey: Self.posKey) as? Int ?? 0
        backgroundIndex = defaults.object(forKey: Self.bgKey) as? Int ?? 1
        colorIndex = defaults.object(forKey: Self.colorKey) as? Int ?? 0
    }

    var hasSubtitles: Bool { !tracks.isEmpty }
    var isActive: Bool {
        guard let primary else { return false }
        return primary.videoID == nil || primary.videoID == currentVideoID
    }

    // MARK: - 关联视频

    func mediaDirectory(for video: VideoItem) -> URL {
        let assets = VideoLibrary.assetsDir
        if video.fileName.lowercased().hasSuffix(".m3u8") {
            return assets.appendingPathComponent((video.fileName as NSString).deletingLastPathComponent)
        }
        if let dir = video.segmentDirName, !dir.isEmpty {
            return assets.appendingPathComponent(dir, isDirectory: true)
        }
        return assets
    }

    /// 每视频独立的字幕目录（与视频形态无关，避免共用 Assets/subtitles 互相覆盖）
    /// 注意：仅计算路径，不创建目录（防止播放/扫描/字幕管理读取时生成大量空目录）
    static func subtitleDirectory(for video: VideoItem) -> URL {
        VideoLibrary.assetsDir
            .appendingPathComponent("Subtitles", isDirectory: true)
            .appendingPathComponent(video.id.uuidString, isDirectory: true)
    }

    /// 仅在真正写入字幕文件前调用
    @discardableResult
    static func createSubtitleDirectory(for video: VideoItem) -> URL {
        let dir = subtitleDirectory(for: video)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 清理 Assets/Subtitles 下的空目录（启动时调用；只删除空目录，不碰任何字幕文件）
    static func cleanupEmptySubtitleDirectories() {
        let fm = FileManager.default
        let root = VideoLibrary.assetsDir.appendingPathComponent("Subtitles", isDirectory: true)
        guard let dirs = try? fm.contentsOfDirectory(at: root,
                                                     includingPropertiesForKeys: [.isDirectoryKey],
                                                     options: []) else { return }
        var removed = 0
        for dir in dirs {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard isDir else { continue }
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            let meaningful = items.filter { $0.lastPathComponent != ".DS_Store" }
            if meaningful.isEmpty, (try? fm.removeItem(at: dir)) != nil {
                removed += 1
            }
        }
        if removed > 0 {
            DiagnosticsLog.write("[字幕] 清理空字幕目录 \(removed) 个")
        }
    }

    /// 旧位置（只读兼容 + 迁移兜底）；规范位置始终是 subtitleDirectory(for:)
    static func legacySubtitleDirectories(for video: VideoItem) -> [URL] {
        let assets = VideoLibrary.assetsDir
        var legacy: [URL] = []
        if let dir = segmentedMediaDirectory(for: video) {
            legacy.append(dir.appendingPathComponent("subtitles", isDirectory: true))
        }
        // 中间版本：隐藏目录 + 视频 ID（仅该视频）
        legacy.append(assets
            .appendingPathComponent(".subtitles", isDirectory: true)
            .appendingPathComponent(video.id.uuidString, isDirectory: true))
        // 旧的"所有 MP4 共用"目录
        legacy.append(assets.appendingPathComponent("subtitles", isDirectory: true))
        // 旧的隐藏目录（点开头，文件 App 不可见）
        legacy.append(assets.appendingPathComponent(".subtitles", isDirectory: true))
        return dedupDirectories(legacy)
    }

    /// 旧位置（分片目录内 subtitles/ 或 Assets/subtitles）里复制到新目录，旧文件保留
    static func migrateLegacySubtitles(for video: VideoItem) {
        let fm = FileManager.default
        let target = subtitleDirectory(for: video)
        for dir in legacySubtitleDirectories(for: video) where dir.path != target.path {
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for file in files where SubtitleParser.supportedExtensions.contains(file.pathExtension.lowercased()) {
                let destination = target.appendingPathComponent(file.lastPathComponent)
                guard !fm.fileExists(atPath: destination.path) else { continue }
                do {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    try fm.copyItem(at: file, to: destination)
                    DiagnosticsLog.write("[字幕] 迁移 " + file.lastPathComponent + " → Subtitles/" + video.id.uuidString)
                } catch {
                    continue
                }
            }
        }
    }

    // MARK: - 字幕文件解析（剪辑预览 / 导出等读取方统一入口）

    struct ResolvedSubtitle {
        let url: URL
        let cues: [SubtitleCue]
    }

    /// 分片类视频的工作目录；纯 MP4（无分片）返回 nil，避免扫描整个 Assets
    private static func segmentedMediaDirectory(for video: VideoItem) -> URL? {
        let assets = VideoLibrary.assetsDir
        if video.fileName.lowercased().hasSuffix(".m3u8") {
            return assets.appendingPathComponent((video.fileName as NSString).deletingLastPathComponent)
        }
        if let dir = video.segmentDirName, !dir.isEmpty {
            return assets.appendingPathComponent(dir, isDirectory: true)
        }
        return nil
    }

    private static func dedupDirectories(_ dirs: [URL]) -> [URL] {
        var seen = Set<String>()
        return dirs.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// 读取该视频的主字幕：规范目录优先，旧路径兼容回退；优先用户上次选中的主轨。
    /// 只读，不创建目录。
    static func resolveSubtitle(for video: VideoItem) -> ResolvedSubtitle? {
        let dirs = subtitleLookupDirectories(for: video)
        return resolveSubtitle(in: dirs, preferredFileName: preferredSubtitleFileName(for: video.id))
    }

    /// 清单条目已找不到对应 VideoItem 时的兜底：仅按分片相对路径查旧位置
    static func resolveSubtitle(forPlaylistRelativePath rel: String) -> ResolvedSubtitle? {
        let folder = (rel as NSString).deletingLastPathComponent
        guard !folder.isEmpty else { return nil }
        let dir = VideoLibrary.assetsDir.appendingPathComponent(folder, isDirectory: true)
        let dirs = dedupDirectories([dir, dir.appendingPathComponent("subtitles", isDirectory: true)])
        return resolveSubtitle(in: dirs, preferredFileName: nil)
    }

    private static func subtitleLookupDirectories(for video: VideoItem) -> [URL] {
        var dirs: [URL] = []
        let canonical = subtitleDirectory(for: video)
        dirs.append(canonical)
        dirs.append(canonical.appendingPathComponent("subtitles", isDirectory: true))
        if let media = segmentedMediaDirectory(for: video) {
            dirs.append(media)
            dirs.append(media.appendingPathComponent("subtitles", isDirectory: true))
        }
        // 仅旧位置里"属于该视频"的隐藏目录（不含所有 MP4 共用的 Assets/subtitles，避免误取其他视频字幕）
        dirs.append(VideoLibrary.assetsDir
            .appendingPathComponent(".subtitles", isDirectory: true)
            .appendingPathComponent(video.id.uuidString, isDirectory: true))
        return dedupDirectories(dirs)
    }

    private static func preferredSubtitleFileName(for videoID: UUID) -> String? {
        guard let saved = UserDefaults.standard.string(forKey: "subtitle.sel.\(videoID.uuidString)"),
              saved != offSentinel else { return nil }
        return saved
    }

    private static func resolveSubtitle(in directories: [URL], preferredFileName: String?) -> ResolvedSubtitle? {
        let fm = FileManager.default
        let supported = SubtitleParser.supportedExtensions
        var visited = Set<String>()

        func load(_ url: URL) -> ResolvedSubtitle? {
            guard supported.contains(url.pathExtension.lowercased()) else { return nil }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
            guard visited.insert(url.standardizedFileURL.path).inserted else { return nil }
            guard let cues = SubtitleParser.parse(url: url), !cues.isEmpty else { return nil }
            return ResolvedSubtitle(url: url, cues: cues)
        }

        // 1. 优先用户选中的主字幕（保存值可能是 "x.srt" 或 "subtitles/x.srt"）
        if let preferred = preferredFileName?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
            let base = (preferred as NSString).lastPathComponent
            for dir in directories {
                for candidate in [dir.appendingPathComponent(preferred),
                                  dir.appendingPathComponent(base)] {
                    if let hit = load(candidate) { return hit }
                }
            }
        }

        // 2. 按目录优先级、文件名排序取第一条可解析且非空的字幕
        for dir in directories {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if let hit = load(file) { return hit }
            }
        }
        return nil
    }

    /// 打开视频时准备字幕（自动匹配同名/目录内文件）
    private static let offSentinel = "__off__"

    func prepare(for video: VideoItem?) {
        guard let video else { clear(); return }

        // 换视频：先彻底清空上一次的轨道，避免串台
        if currentVideoID != video.id {
            primary = nil
            secondary = nil
        }
        currentVideoID = video.id
        currentVideo = video
        Self.migrateLegacySubtitles(for: video)
        rescan(directory: Self.subtitleDirectory(for: video))

        let defaults = UserDefaults.standard
        let primaryKey = "subtitle.sel.\(video.id.uuidString)"
        let secondaryKey = "subtitle.sel2.\(video.id.uuidString)"

        if let saved = defaults.string(forKey: primaryKey) {
            if saved == Self.offSentinel {
                primary = nil                     // 用户上次主动关闭 → 保持关闭
            } else {
                primary = tracks.first { $0.fileName == saved }
            }
        } else {
            primary = tracks.first                // 从未设置 → 自动选中第一条
        }

        if let saved2 = defaults.string(forKey: secondaryKey) {
            secondary = saved2 == Self.offSentinel ? nil : tracks.first { $0.fileName == saved2 }
        } else {
            secondary = nil
        }

        if let track = primary {
            DiagnosticsLog.write("[字幕] 载入 " + track.fileName + " 共 " + String(track.cues.count) + " 条")
        } else {
            DiagnosticsLog.write("[字幕] 当前无主字幕（文件 " + String(tracks.count) + " 条）")
        }
    }

    /// 当前视频（供翻译写盘定位目录）
    private(set) var currentVideo: VideoItem?

    var primaryCues: [SubtitleCue] { primary?.cues ?? [] }

    /// 写入译文轨（与主字幕同目录），并自动设为次轨
    @discardableResult
    func writeTranslatedTrack(named name: String, vtt: String) -> Bool {
        guard let video = currentVideo else { return false }
        let dir = Self.createSubtitleDirectory(for: video)
        let url = dir.appendingPathComponent(name)
        do {
            try vtt.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            DiagnosticsLog.write("[翻译] 写入译文失败：" + error.localizedDescription)
            return false
        }
        Self.migrateLegacySubtitles(for: video)
        rescan(directory: Self.subtitleDirectory(for: video))
        if let track = tracks.first(where: { $0.fileName == "subtitles/" + name }) {
            selectSecondary(track)
            DiagnosticsLog.write("[翻译] 已生成译文轨 " + name)
            return true
        }
        return false
    }

    /// 重新扫描当前视频的字幕目录（生成字幕增量写入后调用）
    func refresh() {
        guard let id = currentVideoID,
              let video = SegmentEditStore.shared.library?.items.first(where: { $0.id == id }) else { return }
        Self.migrateLegacySubtitles(for: video)
        rescan(directory: Self.subtitleDirectory(for: video))
        if primary == nil, let first = tracks.first { primary = first }
    }

    // MARK: - 当前句编辑（P1）

    struct EditableCue {
        let index: Int
        let cue: SubtitleCue
        let isSecondary: Bool
        let trackTitle: String
    }

    /// 取当前可编辑的那一句（优先主字幕；为主字幕为空时看次字幕）。
    /// grace: 字幕刚消失后仍允许编辑上一句（秒）
    func editableCue(at time: Double, grace: Double = 3) -> EditableCue? {
        guard let currentVideoID else { return nil }
        if let track = primary, track.videoID == nil || track.videoID == currentVideoID {
            if let hit = locate(track: track, time: time, grace: grace) {
                return EditableCue(index: hit, cue: track.cues[hit], isSecondary: false, trackTitle: track.title)
            }
        }
        if let track = secondary, track.videoID == nil || track.videoID == currentVideoID {
            if let hit = locate(track: track, time: time, grace: grace) {
                return EditableCue(index: hit, cue: track.cues[hit], isSecondary: true, trackTitle: track.title)
            }
        }
        return nil
    }

    /// 指定轨在某个时间对应的句索引（供编辑时切换主/次使用）
    func cueIndex(at time: Double, isSecondary: Bool, grace: Double = 3) -> Int? {
        guard let currentVideoID else { return nil }
        let track = isSecondary ? secondary : primary
        guard let track, track.videoID == nil || track.videoID == currentVideoID else { return nil }
        return locate(track: track, time: time, grace: grace)
    }

    private func locate(track: SubtitleTrack, time: Double, grace: Double) -> Int? {
        let t = time - track.offset
        guard !track.cues.isEmpty else { return nil }
        var low = 0, high = track.cues.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let cue = track.cues[mid]
            if t < cue.start {
                high = mid - 1
            } else if t > cue.end {
                if t - cue.end <= grace, mid == track.cues.count - 1 || t < track.cues[mid + 1].start {
                    return mid
                }
                low = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    /// 更新某一句文本：内存即时生效 + 回写文件 + 打手工编辑标记
    @discardableResult
    func updateCue(text: String, index: Int, isSecondary: Bool, grace: Double = 3) -> Bool {
        var track: SubtitleTrack?
        if isSecondary { track = secondary } else { track = primary }
        guard var editing = track, editing.cues.indices.contains(index) else { return false }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != editing.cues[index].text else { return false }

        editing.cues[index].text = clean
        if isSecondary { secondary = editing } else { primary = editing }

        if let url = fileURL(for: editing) {
            do {
                let outcome = try SubtitleWriter.write(cues: editing.cues, to: url)
                markEdited(url: url)
                DiagnosticsLog.write("[字幕] 编辑第 " + String(index + 1) + " 句 → " + url.lastPathComponent
                                     + (outcome.convertedToUTF8 ? "（已转为 UTF-8）" : ""))
            } catch {
                DiagnosticsLog.write("[字幕] 回写失败：" + error.localizedDescription)
                return false
            }
        }
        objectWillChange.send()
        return true
    }

    /// 调整某句起止时间（秒）
    @discardableResult
    func updateCueTiming(index: Int, start: Double, end: Double, isSecondary: Bool) -> Bool {
        guard var editing = (isSecondary ? secondary : primary),
              editing.cues.indices.contains(index) else { return false }
        let lower = max(0, min(start, end - 0.2))
        let upper = max(lower + 0.2, end)
        editing.cues[index].start = lower
        editing.cues[index].end = upper
        if index + 1 < editing.cues.count, editing.cues[index + 1].start < upper {
            editing.cues[index].end = editing.cues[index + 1].start
        }
        if isSecondary { secondary = editing } else { primary = editing }
        persist(editing)
        objectWillChange.send()
        return true
    }

    /// 与下一句合并
    @discardableResult
    func mergeWithNext(index: Int, isSecondary: Bool) -> Bool {
        guard var editing = (isSecondary ? secondary : primary),
              editing.cues.indices.contains(index),
              index + 1 < editing.cues.count else { return false }
        let next = editing.cues[index + 1]
        let head = editing.cues[index].text
        let separator = (head.hasSuffix("，") || head.hasSuffix("。") || head.hasSuffix("！")) ? "" : "，"
        editing.cues[index].text = head + separator + next.text
        editing.cues[index].end = next.end
        editing.cues.remove(at: index + 1)
        if isSecondary { secondary = editing } else { primary = editing }
        persist(editing)
        objectWillChange.send()
        DiagnosticsLog.write("[字幕] 合并第 " + String(index + 1) + " 与下一句")
        return true
    }

    /// 按中点拆分
    @discardableResult
    func splitCue(index: Int, isSecondary: Bool) -> Bool {
        guard var editing = (isSecondary ? secondary : primary),
              editing.cues.indices.contains(index) else { return false }
        let cue = editing.cues[index]
        guard cue.end - cue.start > 0.6 else { return false }
        let chars = Array(cue.text)
        guard chars.count >= 4 else { return false }
        let mid = cue.start + (cue.end - cue.start) / 2
        let cut = chars.count / 2
        editing.cues[index].end = mid
        editing.cues[index].text = String(chars[..<cut])
        editing.cues.insert(SubtitleCue(start: mid, end: cue.end, text: String(chars[cut...])),
                            at: index + 1)
        if isSecondary { secondary = editing } else { primary = editing }
        persist(editing)
        objectWillChange.send()
        DiagnosticsLog.write("[字幕] 拆分第 " + String(index + 1) + " 句")
        return true
    }

    /// 删除某句
    @discardableResult
    func deleteCue(index: Int, isSecondary: Bool) -> Bool {
        guard var editing = (isSecondary ? secondary : primary),
              editing.cues.indices.contains(index),
              editing.cues.count > 1 else { return false }
        editing.cues.remove(at: index)
        if isSecondary { secondary = editing } else { primary = editing }
        persist(editing)
        objectWillChange.send()
        DiagnosticsLog.write("[字幕] 删除第 " + String(index + 1) + " 句")
        return true
    }

    /// 在某句之后插入一条新字幕
    @discardableResult
    func insertCueAfter(index: Int, text: String = "新字幕", isSecondary: Bool) -> Bool {
        guard var editing = (isSecondary ? secondary : primary),
              editing.cues.indices.contains(index) else { return false }
        let base = editing.cues[index].end
        let nextStart = index + 1 < editing.cues.count ? editing.cues[index + 1].start : base + 1.5
        let end = max(base + 0.4, min(base + 1.5, nextStart))
        editing.cues.insert(SubtitleCue(start: base, end: end, text: text), at: index + 1)
        if isSecondary { secondary = editing } else { primary = editing }
        persist(editing)
        objectWillChange.send()
        DiagnosticsLog.write("[字幕] 在第 " + String(index + 1) + " 句后新增一句")
        return true
    }

    /// 回写 + 打锁（供结构编辑复用）
    private func persist(_ track: SubtitleTrack) {
        guard let url = fileURL(for: track) else { return }
        do {
            _ = try SubtitleWriter.write(cues: track.cues, to: url)
            markEdited(url: url)
        } catch {
            DiagnosticsLog.write("[字幕] 回写失败：" + error.localizedDescription)
        }
    }

    func fileURL(for track: SubtitleTrack) -> URL? {
        let url = VideoLibrary.assetsDir.appendingPathComponent(track.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 手工编辑标记：防止 ASR / 自动翻译覆盖
    private func markEdited(url: URL) {
        let marker = url.deletingPathExtension().appendingPathExtension("edited.lock")
        try? "1".write(to: marker, atomically: true, encoding: .utf8)
    }

    static func isEdited(url: URL) -> Bool {
        let marker = url.deletingPathExtension().appendingPathExtension("edited.lock")
        return FileManager.default.fileExists(atPath: marker.path)
    }

    func clear() {
        tracks = []
        primary = nil
        secondary = nil
        currentVideoID = nil
    }

    private func rescan(directory: URL) {
        let fm = FileManager.default
        var found: [SubtitleTrack] = []
        var seen = Set<String>()

        func scan(_ folder: URL, prefix: String) {
            guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let ext = file.pathExtension.lowercased()
                guard SubtitleParser.supportedExtensions.contains(ext) else { continue }
                let rel = prefix + file.lastPathComponent
                guard !seen.contains(rel) else { continue }
                seen.insert(rel)
                guard let cues = SubtitleParser.parse(url: file), !cues.isEmpty else { continue }
                found.append(SubtitleTrack(id: UUID(),
                                           videoID: currentVideoID,
                                           title: file.deletingPathExtension().lastPathComponent,
                                           fileName: rel,
                                           cues: cues))
            }
        }

        scan(directory, prefix: "")
        scan(directory.appendingPathComponent("subtitles", isDirectory: true), prefix: "subtitles/")
        tracks = found

        // 已选中的轨道用新解析结果替换；找不到就置空（绝不保留旧视频的轨道）
        primary = primary.flatMap { current in found.first { $0.fileName == current.fileName } }
        secondary = secondary.flatMap { current in found.first { $0.fileName == current.fileName } }
    }

    // MARK: - 选择

    func selectPrimary(_ track: SubtitleTrack?) {
        primary = track
        if let id = currentVideoID {
            UserDefaults.standard.set(track?.fileName ?? Self.offSentinel,
                                      forKey: "subtitle.sel.\(id.uuidString)")
        }
        DiagnosticsLog.write("[字幕] 主轨=" + (track?.title ?? "关闭"))
    }

    func selectSecondary(_ track: SubtitleTrack?) {
        secondary = track
        if let id = currentVideoID {
            UserDefaults.standard.set(track?.fileName ?? Self.offSentinel,
                                      forKey: "subtitle.sel2.\(id.uuidString)")
        }
        DiagnosticsLog.write("[字幕] 次轨=" + (track?.title ?? "关闭"))
    }

    /// 导入字幕文件：拷到 <视频目录>/subtitles/ 下
    @discardableResult
    func importFile(from url: URL) -> Bool {
        guard let videoID = currentVideoID,
              let video = SegmentEditStore.shared.library?.items.first(where: { $0.id == videoID }) else {
            return false
        }
        let dir = Self.createSubtitleDirectory(for: video)
        let destination = dir.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.copyItem(at: url, to: destination)
        } catch {
            DiagnosticsLog.write("[字幕] 导入失败：" + error.localizedDescription)
            return false
        }
        Self.migrateLegacySubtitles(for: video)
        rescan(directory: Self.subtitleDirectory(for: video))
        if let track = tracks.first(where: { $0.fileName == "subtitles/" + url.lastPathComponent }) {
            selectPrimary(track)
        }
        return true
    }

    // MARK: - 样式与偏移

    // MARK: - 偏移写接口（整体赋值，确保必定广播）

    private func clampOffset(_ value: Double) -> Double {
        max(-30, min(30, value))
    }

    func setPrimaryOffset(_ value: Double) {
        primaryOffset = clampOffset(value)
        persistSecondaryStyle()
        objectWillChange.send()
        DiagnosticsLog.write("[字幕] 主偏移=" + String(format: "%+.1f", primaryOffset) + "s（面板）")
    }

    func setSecondaryOffset(_ value: Double) {
        var style = secondaryStyle
        style.offset = clampOffset(value)
        secondaryStyle = style
        persistSecondaryStyle()
        objectWillChange.send()
        DiagnosticsLog.write("[字幕] 次偏移=" + String(format: "%+.1f", style.offset) + "s（面板）")
    }

    /// 主+次同时平移（菜单用），保持两行相对关系
    func adjustBothOffsets(_ delta: Double) {
        primaryOffset = clampOffset(primaryOffset + delta)
        var style = secondaryStyle
        style.offset = clampOffset(style.offset + delta)
        secondaryStyle = style
        persistSecondaryStyle()
        objectWillChange.send()
        DiagnosticsLog.write("[字幕] 偏移 主=" + String(format: "%+.1f", primaryOffset)
                             + "s 次=" + String(format: "%+.1f", style.offset) + "s（菜单）")
    }
    /// 主字幕样式偏移（正值 = 字幕延后）
    func adjustPrimaryOffset(_ delta: Double) {
        primaryOffset = max(-30, min(30, primaryOffset + delta))
        persistSecondaryStyle()
        objectWillChange.send()
        DiagnosticsLog.write("[字幕] 偏移 主=" + String(format: "%+.1f", primaryOffset)
                             + "s 次=" + String(format: "%+.1f", secondaryStyle.offset) + "s")
    }

    func adjustOffset(_ delta: Double) {
        guard var track = primary else { return }
        track.offset = max(-30, min(30, track.offset + delta))
        primary = track
        DiagnosticsLog.write("[字幕] 偏移 " + String(format: "%.1f", track.offset) + "s")
    }

    func persistStyle() {
        let defaults = UserDefaults.standard
        defaults.set(fontSizeIndex, forKey: Self.fontKey)
        defaults.set(positionIndex, forKey: Self.posKey)
        defaults.set(backgroundIndex, forKey: Self.bgKey)
        defaults.set(colorIndex, forKey: Self.colorKey)
    }

    static func loadSecondaryStyle() -> SubtitleStyle {
        let d = UserDefaults.standard
        var style = SubtitleStyle()
        if let value = d.object(forKey: "sub.secondary.color") as? Int { style.colorIndex = value }
        if let value = d.object(forKey: "sub.secondary.bg") as? Int { style.backgroundIndex = value }
        if let value = d.object(forKey: "sub.secondary.font") as? Int { style.fontSizeIndex = value }
        if let value = d.object(forKey: "sub.secondary.pos") as? Int { style.positionIndex = value }
        if let value = d.object(forKey: "sub.secondary.offset") as? Double { style.offset = value }
        return style
    }

    func persistSecondaryStyle() {
        let d = UserDefaults.standard
        d.set(secondaryStyle.colorIndex, forKey: "sub.secondary.color")
        d.set(secondaryStyle.backgroundIndex, forKey: "sub.secondary.bg")
        d.set(secondaryStyle.fontSizeIndex, forKey: "sub.secondary.font")
        d.set(secondaryStyle.positionIndex, forKey: "sub.secondary.pos")
        d.set(secondaryStyle.offset, forKey: "sub.secondary.offset")
        d.set(primaryOffset, forKey: "sub.primary.offset")
    }

    static func color(for index: Int) -> Color {
        switch index {
        case 1: return .yellow
        case 2: return .cyan
        case 3: return .green
        case 4: return Color(red: 1.0, green: 0.62, blue: 0.78)
        default: return .white
        }
    }

    static func fontSize(for index: Int) -> CGFloat {
        switch index {
        case 0: return 16
        case 2: return 24
        default: return 20
        }
    }

    var textColor: Color {
        switch colorIndex {
        case 1: return .yellow
        case 2: return .cyan
        case 3: return .green
        case 4: return Color(red: 1.0, green: 0.62, blue: 0.78)
        default: return .white
        }
    }

    var fontSize: CGFloat {
        switch fontSizeIndex {
        case 0: return 16
        case 2: return 24
        default: return 20
        }
    }

    /// 主/次两条轨在指定时间的文本（带归属校验，杜绝跨视频串台）
    func texts(at time: Double) -> (primary: String?, secondary: String?) {
        guard let currentVideoID else { return (nil, nil) }
        let first = (primary?.videoID == nil || primary?.videoID == currentVideoID)
            ? primary?.text(at: time - primaryOffset) : nil
        let second = (secondary?.videoID == nil || secondary?.videoID == currentVideoID)
            ? secondary?.text(at: time - secondaryStyle.offset) : nil
        return (first, second)
    }
}
