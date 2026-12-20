import SwiftUI

/// 字幕管理：查看/删除/导出每个视频的字幕文件
struct SubtitleManagerView: View {
    @EnvironmentObject private var library: VideoLibrary
    @State private var refreshToken = 0
    @State private var pendingDelete: DeleteTarget?

    struct DeleteTarget: Identifiable {
        let id = UUID()
        let title: String
        let url: URL
    }

    private var groups: [(item: VideoItem, files: [URL])] {
        _ = refreshToken
        return library.items.compactMap { item in
            let dir = SubtitleCenter.subtitleDirectory(for: item)
            let files = ((try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil
            )) ?? [])
                .filter { SubtitleParser.supportedExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            return files.isEmpty ? nil : (item, files)
        }
    }

    var body: some View {
        List {
            if groups.isEmpty {
                Section {
                    Text("还没有生成或导入过字幕")
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(groups, id: \.item.id) { group in
                Section {
                    ForEach(group.files, id: \.self) { file in
                        row(file: file, title: group.item.title)
                    }
                } header: {
                    Text(group.item.title)
                }
            }

            Section {
                Text("字幕文件位于 App 的 Assets/Subtitles/<视频ID>/ 下，可在「文件」App 中查看与拷贝。删除视频时会一并清理其字幕。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("字幕管理")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除这个字幕文件？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible,
                            presenting: pendingDelete) { target in
            Button("删除", role: .destructive) {
                let fm = FileManager.default
                let dir = target.url.deletingLastPathComponent()
                try? fm.removeItem(at: target.url)
                // 删除最后一个字幕后若目录为空，顺手移除空目录
                if let rest = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    let meaningful = rest.filter { $0.lastPathComponent != ".DS_Store" }
                    if meaningful.isEmpty { try? fm.removeItem(at: dir) }
                }
                pendingDelete = nil
                refreshToken += 1
                DiagnosticsLog.write("[字幕] 手动删除 " + target.url.lastPathComponent)
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { target in
            Text("《" + target.title + "》· " + target.url.lastPathComponent)
        }
    }

    @ViewBuilder
    private func row(file: URL, title: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(file.lastPathComponent)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(sourceLabel(file.lastPathComponent))
                    Text(sizeText(file))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer()
            ShareLink(item: file) {
                Image(systemName: "square.and.arrow.up")
                    .font(.body)
            }
            Button(role: .destructive) {
                pendingDelete = DeleteTarget(title: title, url: file)
            } label: {
                Image(systemName: "trash")
                    .font(.body)
            }
            .buttonStyle(.borderless)
        }
    }

    private func sourceLabel(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.hasPrefix("asr-original") { return "语音转写" }
        if lower.hasPrefix("asr-zh") { return "译文" }
        if lower == "zh.vtt" { return "译文" }
        return "导入/下载"
    }

    private func sizeText(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}
