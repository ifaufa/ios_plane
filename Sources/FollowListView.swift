import SwiftUI

/// 追更列表
struct FollowListView: View {
    @ObservedObject private var store = FollowStore.shared
    @State private var checking = false

    var body: some View {
        List {
            if store.items.isEmpty {
                Section {
                    Text("还没有追更的剧集")
                        .foregroundStyle(.secondary)
                    Text("在浏览器里打开剧集目录页，点「追更此剧」即可添加。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(store.items) { item in
                row(item)
            }
        }
        .navigationTitle("追更")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task {
                        checking = true
                        await FollowScheduler.shared.checkAll(force: true)
                        checking = false
                    }
                } label: {
                    if checking {
                        ProgressView()
                    } else {
                        Label("检查更新", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(checking || store.items.isEmpty)
            }
        }
        .task { await FollowScheduler.shared.checkAll(force: false) }
    }

    @ViewBuilder
    private func row(_ item: FollowItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(item.seriesTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if item.hasUnread {
                    Text("NEW")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                }
                Spacer()
                if !item.enabled {
                    Text("已暂停")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Text("最新 第 \(item.latestEpisode) 集")
                if let last = item.lastCheckedAt {
                    Text("·")
                    Text(Self.relative(last))
                }
                if item.failureCount > 0 {
                    Text("· 检查失败 \(item.failureCount) 次")
                        .foregroundStyle(.orange)
                }
                Spacer()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button("下载本集") {
                    download(item)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .disabled(item.latestEpisodeURL == nil)

                if item.hasUnread {
                    Button("标记已读") { store.markRead(id: item.id) }
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
                Spacer()
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                store.remove(id: item.id)
            } label: {
                Label("取消追更", systemImage: "trash")
            }
        }
        .contextMenu {
            Button {
                var copy = item
                copy.enabled.toggle()
                store.update(id: item.id) { $0.enabled = copy.enabled }
            } label: {
                Label(item.enabled ? "暂停追更" : "恢复追更", systemImage: "pause.circle")
            }
            Button {
                store.update(id: item.id) { $0.autoDownload.toggle() }
            } label: {
                Label(item.autoDownload ? "关闭自动下载" : "开启自动下载", systemImage: "arrow.down.circle")
            }
            Button {
                Task { await FollowScheduler.shared.checkAll(force: true) }
            } label: {
                Label("立即检查", systemImage: "arrow.clockwise")
            }
        }
    }

    private func download(_ item: FollowItem) {
        guard let text = item.latestEpisodeURL, let url = URL(string: text) else { return }
        DownloadManager.shared.start(url: url,
                                     title: item.seriesTitle + " 第" + String(item.latestEpisode) + "集")
        store.markRead(id: item.id)
        DiagnosticsLog.write("[追更] 手动下载 第 " + String(item.latestEpisode) + " 集")
    }

    private static func relative(_ date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 { return "刚刚检查" }
        if seconds < 3600 { return String(seconds / 60) + " 分钟前" }
        if seconds < 86400 { return String(seconds / 3600) + " 小时前" }
        return String(seconds / 86400) + " 天前"
    }
}

/// 追更确认面板（允许手动改正集号与地址）
struct FollowConfirmSheet: View {
    let scout: FollowScout.Scout
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var episode: String
    @State private var urlText: String

    init(scout: FollowScout.Scout) {
        self.scout = scout
        _title = State(initialValue: scout.seriesTitle)
        _episode = State(initialValue: String(scout.latestEpisode))
        _urlText = State(initialValue: scout.latestURL ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("剧集") {
                    TextField("剧名", text: $title)
                    TextField("最新集号", text: $episode)
                        .keyboardType(.numberPad)
                }
                Section {
                    if urlText.trimmingCharacters(in: .whitespaces).isEmpty {
                        Label("未识别到下载地址，请手动填写，否则「下载本集」不可用",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    TextField("最新集的 m3u8 地址", text: $urlText, axis: .vertical)
                        .lineLimit(2...4)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("下载地址")
                } footer: {
                    Text("自动识别不一定准确，可手动修正。地址可留空，之后在追更列表里补。")
                }
                Section {
                    Button("开始追更") { save() }
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("追更此剧")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                DiagnosticsLog.write("[追更] 面板已呈现 剧名=" + scout.seriesTitle
                                     + " 集号=" + String(scout.latestEpisode)
                                     + " 地址=" + (scout.latestURL == nil ? "无" : "有"))
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func save() {
        let number = Int(episode.trimmingCharacters(in: .whitespaces)) ?? scout.latestEpisode
        var item = FollowItem(seriesTitle: title.trimmingCharacters(in: .whitespaces),
                             pageURL: scout.pageURL.absoluteString,
                             latestEpisode: number,
                             latestEpisodeURL: urlText.isEmpty ? nil : urlText)
        item.knownEpisodes = scout.episodeMap
        if let mapped = scout.episodeMap[number] { item.latestEpisodeURL = mapped }
        item.lastCheckedAt = Date()
        _ = FollowStore.shared.add(item)
        FollowNotifier.ensureAuthorization()
        dismiss()
    }
}
