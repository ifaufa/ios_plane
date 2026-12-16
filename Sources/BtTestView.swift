import SwiftUI

/// Phase 0 验证页：加磁力 → 看元数据/进度/文件列表
struct BtTestView: View {
    var onRequestClose: (() -> Void)? = nil
    @StateObject private var engine = BtEngine.shared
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
                Text("添加（仅用于 Phase 0 验证）")
            } footer: {
                Text("请使用公开/合法测试资源（如 Debian 官方 torrent 的磁力链接）。")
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
                            ForEach(task.files.prefix(10)) { file in
                                HStack(spacing: 6) {
                                    Text(file.path)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(Self.sizeText(file.size))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if Self.isMP4(file.path) {
                                        Button("播放") {
                                            toast = "正在缓冲首个片段…"
                                            // 播放器全屏挂在根视图；测试页在“设置”sheet 内，
                                            // 必须先关闭该 sheet，否则 fullScreenCover 无法呈现（只有声音没画面）
                                            onRequestClose?()
                                            let tid = task.id
                                            let fid = file.id
                                            let name = task.name
                                            DiagnosticsLog.write("[BT流] 关闭设置弹层，准备播放 文件=\(fid)")
                                            Task { @MainActor in
                                                try? await Task.sleep(nanoseconds: 500_000_000)
                                                BtPlaybackCoordinator.shared.play(taskId: tid,
                                                                                  fileIndex: fid,
                                                                                  title: name)
                                            }
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }
                            if task.files.count > 10 {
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
