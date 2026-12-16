import SwiftUI

/// Phase 0 验证页：加磁力 → 看元数据/进度/文件列表 → 选文件 → 边下边播
struct BtTestView: View {
    var onRequestClose: (() -> Void)? = nil
    @StateObject private var engine = BtEngine.shared
    @StateObject private var coordinator = BtPlaybackCoordinator.shared
    @State private var magnet = ""
    @State private var toast: String?

    var body: some View {
        List {
            Section {
                TextField("magnet:?xt=urn:btih:…", text: $magnet, axis: .vertical)
                    .lineLimit(2...4)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                Button("添加磁力") {
                    if engine.add(magnet: magnet) != nil {
                        magnet = ""
                        toast = "已添加，等待元数据（约 5–60 秒）"
                    } else {
                        toast = "请输入以 magnet: 开头的链接"
                    }
                }
                .disabled(magnet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("添加")
            } footer: {
                Text("请使用公开/合法测试资源。仅下载你勾选的文件；默认自动勾选最大的视频文件。")
            }

            Section {
                if engine.tasks.isEmpty {
                    Text("暂无任务")
                        .foregroundStyle(.secondary)
                }
                ForEach(engine.tasks) { task in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.name.isEmpty ? "获取元数据中…" : task.name)
                            .font(.subheadline.weight(.semibold))
                        Text(statusLine(task))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !task.error.isEmpty {
                            Text(task.error)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        if task.hasMetadata {
                            ForEach(task.files.prefix(12)) { file in
                                HStack(spacing: 6) {
                                    Button {
                                        let selected = task.selected.contains(file.id)
                                        engine.setSelected(taskId: task.id,
                                                           fileIndex: file.id,
                                                           selected: !selected)
                                    } label: {
                                        Image(systemName: task.selected.contains(file.id)
                                              ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(task.selected.contains(file.id)
                                                             ? Color.accentColor : Color.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    Text(file.path)
                                        .font(.caption2)
                                        .foregroundStyle(task.selected.contains(file.id)
                                                         ? .primary : .secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(Self.sizeText(file.size))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if Self.isMP4(file.path) {
                                        Button(playLabel(task: task, file: file)) {
                                            tapPlay(task: task, file: file)
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }
                            if task.files.count > 12 {
                                Text("… 共 \(task.files.count) 个文件")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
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
            } header: {
                Text("任务")
            } footer: {
                Text("勾选的文件才会下载；未选文件不占带宽与空间。已屏蔽/未选中的文件不显示播放。")
            }
        }
        .navigationTitle("磁力（BT）测试")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { engine.ensureStarted() }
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
        }
        .onChange(of: coordinator.prep) { prep in
            guard let prep, prep.phase == .ready else { return }
            let tid = prep.taskId
            let fid = prep.fileIndex
            let title = prep.title
            coordinator.clearPrep()
            DiagnosticsLog.write("[BT流] 已就绪：关闭设置弹层并打开播放器 文件=\(fid)")
            onRequestClose?()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                await coordinator.presentPlayer(taskId: tid, fileIndex: fid, title: title)
            }
        }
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
        parts.append(engine.stateText(task.state))
        if task.total > 0 {
            let percent = Double(task.downloaded) / Double(task.total) * 100
            parts.append(String(format: "%.1f%%", percent))
            parts.append(Self.sizeText(task.downloaded) + " / " + Self.sizeText(task.total))
        }
        parts.append("peer \(task.peers)")
        if task.rate > 0 {
            parts.append(Self.sizeText(task.rate) + "/s")
        }
        return parts.joined(separator: " · ")
    }

    static func sizeText(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: value)
    }

    static func isMP4(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v")
    }
}
