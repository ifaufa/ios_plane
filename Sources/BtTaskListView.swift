import SwiftUI
import AVFoundation

/// 正式磁力任务页：添加磁力、任务进度、选文件、播放（边下边播）、暂停/继续、删除、转存到视频库
struct BtTaskListView: View {
    var isSheetRoot: Bool = false
    var onRequestClose: (() -> Void)? = nil

    @EnvironmentObject private var library: VideoLibrary
    @Environment(\.dismiss) private var dismiss
    @StateObject private var engine = BtEngine.shared
    @StateObject private var coordinator = BtPlaybackCoordinator.shared
    @AppStorage("bt.legalAck") private var legalAck = false
    @AppStorage("bt.enabled") private var btEnabled = true

    @State private var magnet = ""
    @State private var toast: String?
    @State private var showLegal = false
    @State private var expanded: Set<String> = []
    @State private var adopting: Set<String> = []

    var body: some View {
        List {
            addSection
            tasksSection
        }
        .navigationTitle("磁力下载")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isSheetRoot {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .onAppear {
            engine.ensureStarted()
            if !legalAck { showLegal = true }
        }
        .alert("使用提示", isPresented: $showLegal) {
            Button("我已知晓") { legalAck = true }
        } message: {
            Text("磁力下载仅提供协议能力，请确保你下载/观看的内容来源合法。")
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 2_600_000_000)
                        self.toast = nil
                    }
            }
        }
        .overlay {
            if let p = coordinator.prep, p.phase != .ready {
                prepCard(p)
            }
        }
        .onChange(of: coordinator.prep) { prep in
            guard let prep, prep.phase == .ready else { return }
            let tid = prep.taskId
            let fid = prep.fileIndex
            let title = prep.title
            coordinator.clearPrep()
            DiagnosticsLog.write("[BT流] 已就绪：关闭弹层并打开播放器 文件=\(fid)")
            closeForPlayback()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                await coordinator.presentPlayer(taskId: tid, fileIndex: fid, title: title)
            }
        }
    }

    // MARK: - 添加

    private var addSection: some View {
        Section {
            TextField("magnet:?xt=urn:btih:…", text: $magnet, axis: .vertical)
                .lineLimit(2...4)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            Button("添加磁力") {
                guard btEnabled else {
                    toast = "已关闭磁力下载（可在设置 → 磁力下载中开启）"
                    return
                }
                if engine.add(magnet: magnet) != nil {
                    magnet = ""
                    toast = "已添加，等待元数据（约 5–60 秒）"
                } else {
                    toast = "请输入以 magnet: 开头的链接"
                }
            }
            .disabled(magnet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } footer: {
            Text("添加后会获取元数据并自动勾选最大的视频文件；只有勾选的文件才会下载。")
        }
    }

    // MARK: - 任务列表

    private var tasksSection: some View {
        Section {
            if engine.tasks.isEmpty {
                Text("暂无任务")
                    .foregroundStyle(.secondary)
            }
            ForEach(engine.tasks) { task in
                taskRow(task)
            }
        } header: {
            Text("任务（\(engine.tasks.count)）")
        } footer: {
            Text("已暂停的任务点「继续」恢复；App 退到后台会自动暂停下载、回到前台自动继续（仅前台有效）；下载完成后会提示并可手动「转存到视频库」。\npeer 数可能因连接尝试短暂冲高后回落，速度主要看「已连 / 未choke / 种子」。")
        }
    }

    @ViewBuilder
    private func taskRow(_ task: BtEngine.TaskState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(task.name.isEmpty ? "获取元数据中…" : task.name)
                .font(.subheadline.weight(.semibold))
            Text(statusLine(task))
                .font(.caption)
                .foregroundStyle(.secondary)
            if task.total > 0 {
                ProgressView(value: task.total > 0
                             ? min(1.0, Double(task.downloaded) / Double(task.total))
                             : 0)
            }
            if !task.error.isEmpty {
                Text(task.error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if !task.hint.isEmpty {
                HStack(spacing: 8) {
                    Text(task.hint)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("重试") {
                        engine.retryTask(id: task.id)
                    }
                    .font(.caption2)
                    .buttonStyle(.bordered)
                }
            }
            HStack(spacing: 8) {
                if let file = primaryPlayable(task) {
                    Button(playLabel(task: task, file: file)) {
                        tapPlay(task: task, file: file)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                }
                if !task.completed {
                    Button(task.paused ? "继续" : "暂停") {
                        engine.togglePause(id: task.id)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
                if task.completed {
                    Button(adopting.contains(task.id) ? "转存中…" : "转存到视频库") {
                        adopt(task)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .disabled(adopting.contains(task.id))
                }
                Spacer()
                if task.hasMetadata {
                    Button {
                        if expanded.contains(task.id) {
                            expanded.remove(task.id)
                        } else {
                            expanded.insert(task.id)
                        }
                    } label: {
                        Text((expanded.contains(task.id) ? "收起" : "文件与选择") + "（\(task.files.count)）")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                }
            }
            if task.hasMetadata, expanded.contains(task.id) {
                fileList(task)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                engine.remove(id: task.id)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func fileList(_ task: BtEngine.TaskState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(task.files) { file in
                HStack(spacing: 6) {
                    Button {
                        let selected = task.selected.contains(file.id)
                        engine.setSelected(taskId: task.id, fileIndex: file.id, selected: !selected)
                    } label: {
                        Image(systemName: task.selected.contains(file.id)
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(task.selected.contains(file.id)
                                             ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    Text(file.path)
                        .font(.caption2)
                        .foregroundStyle(task.selected.contains(file.id) ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(BtEngine.sizeText(file.size))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if BtEngine.isPlayable(file.path) {
                        Button(playLabel(task: task, file: file)) {
                            tapPlay(task: task, file: file)
                        }
                        .font(.caption2)
                        .buttonStyle(.bordered)
                    } else if BtEngine.isUnsupportedVideo(file.path) {
                        Text("暂不支持播放")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 播放准备卡片

    @ViewBuilder
    private func prepCard(_ p: BtPlaybackCoordinator.Prep) -> some View {
        ZStack {
            Color.black.opacity(0.25).ignoresSafeArea()
            VStack(spacing: 12) {
                Text(p.phase == .failed ? "准备失败" : "准备播放")
                    .font(.headline)
                ProgressView(value: p.phase == .failed ? 0 : min(max(p.progress, 0), 1))
                    .frame(width: 220)
                Text("\(Int((p.progress * 100).rounded()))% · \(p.detail)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 16) {
                    Button("取消", role: .cancel) {
                        coordinator.cancelPrep()
                    }
                    .buttonStyle(.bordered)
                    if p.phase == .failed {
                        Button("重试") {
                            coordinator.beginPlayback(taskId: p.taskId,
                                                      fileIndex: p.fileIndex,
                                                      title: p.title)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(24)
        }
    }

    // MARK: - 操作

    private func closeForPlayback() {
        if let onRequestClose {
            onRequestClose()
        } else {
            dismiss()
        }
    }

    private func primaryPlayable(_ task: BtEngine.TaskState) -> BtEngine.FileInfo? {
        task.files.first { task.selected.contains($0.id) && BtEngine.isPlayable($0.path) }
    }

    private func tapPlay(task: BtEngine.TaskState, file: BtEngine.FileInfo) {
        if !task.selected.contains(file.id) {
            engine.setSelected(taskId: task.id, fileIndex: file.id, selected: true)
        }
        BtPlaybackCoordinator.shared.beginPlayback(taskId: task.id,
                                                   fileIndex: file.id,
                                                   title: task.name)
    }

    private func playLabel(task: BtEngine.TaskState, file: BtEngine.FileInfo) -> String {
        guard let p = coordinator.readyPrep(taskId: task.id, fileIndex: file.id) else {
            return "播放"
        }
        switch p.phase {
        case .ready:
            return "播放"
        case .waitingHead, .locatingMoov, .waitingMoov:
            return "缓冲 \(Int((p.progress * 100).rounded()))%"
        case .failed:
            return "重试"
        case .cancelled, .idle:
            return "播放"
        }
    }

    private func statusLine(_ task: BtEngine.TaskState) -> String {
        var parts: [String] = []
        parts.append(task.paused ? "已暂停" : engine.stateText(task.state))
        if task.total > 0 {
            let percent = Double(task.downloaded) / Double(task.total) * 100
            parts.append(String(format: "%.1f%%", percent))
            parts.append(BtEngine.sizeText(task.downloaded) + " / " + BtEngine.sizeText(task.total))
        }
        parts.append("peer \(task.peers)")
        if task.connectedPeers > 0 || task.seedPeers > 0 || task.unchokedPeers > 0
            || task.connectingPeers > 0 || task.handshakingPeers > 0 {
            parts.append("已连 \(task.connectedPeers) · 未choke \(task.unchokedPeers) · 种子 \(task.seedPeers)")
            if task.connectingPeers > 0 {
                parts.append("连接中 \(task.connectingPeers)")
            }
        }
        if task.rate > 0 {
            parts.append(BtEngine.sizeText(task.rate) + "/s")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 转存到视频库

    private func adopt(_ task: BtEngine.TaskState) {
        guard !adopting.contains(task.id) else { return }
        guard let layout = BtLayoutStore.shared.layout(taskId: task.id) else {
            toast = "缺少文件布局，无法转存"
            return
        }
        let selectedFiles = layout.files.filter { task.selected.contains($0.index) }
        guard !selectedFiles.isEmpty else {
            toast = "请先勾选要转存的文件"
            return
        }
        adopting.insert(task.id)
        toast = "正在转存到视频库…"
        let taskName = task.name.isEmpty ? "磁力视频" : task.name
        let multi = selectedFiles.count > 1
        Task.detached {
            var results: [(title: String, fileName: String, size: Int64, duration: Double)] = []
            for file in selectedFiles {
                let src = BtLayoutStore.fileURL(taskId: task.id, relativePath: file.path)
                guard FileManager.default.fileExists(atPath: src.path) else { continue }
                let base = (file.path as NSString).lastPathComponent
                let safeBase = base.replacingOccurrences(of: "/", with: "_")
                let dstName = "BT_" + String(UUID().uuidString.prefix(6)) + "_" + safeBase
                let dst = VideoLibrary.assetsDir.appendingPathComponent(dstName)
                do {
                    try FileManager.default.copyItem(at: src, to: dst)
                } catch {
                    continue
                }
                let asset = AVURLAsset(url: dst)
                let duration = (try? await asset.load(.duration))?.seconds ?? 0
                let title = multi ? (taskName + " - " + safeBase) : taskName
                results.append((title, dstName, file.size, duration.isFinite ? duration : 0))
            }
            await MainActor.run {
                adopting.remove(task.id)
                var count = 0
                for r in results {
                    let item = VideoItem(id: UUID(),
                                         title: r.title,
                                         sourceURL: "bt://" + task.id,
                                         fileName: r.fileName,
                                         duration: r.duration,
                                         fileSize: r.size,
                                         createdAt: Date(),
                                         lastPosition: nil)
                    library.add(item)
                    count += 1
                }
                toast = count > 0 ? "已转存 \(count) 个视频到视频库" : "转存失败（文件不存在）"
                DiagnosticsLog.write("[BT] 转存到视频库 \(count) 个（任务 \(taskName)）")
            }
        }
    }
}
