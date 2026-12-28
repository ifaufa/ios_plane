import SwiftUI

/// 追更列表
struct FollowListView: View {
    @ObservedObject private var store = FollowStore.shared
    @State private var checking = false
    @State private var missingTarget: FollowItem?
    @State private var coverTarget: FollowItem?
    @State private var windowTarget: FollowItem?

    @ObservedObject private var scheduler = FollowScheduler.shared
    @ObservedObject private var window = FollowWindowManager.shared

    var body: some View {
        List {
            if let progress = scheduler.progressText {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(progress)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if store.items.isEmpty {
                Section {
                    Text("还没有追更的剧集")
                        .foregroundStyle(.secondary)
                    Text("在浏览器里打开剧集目录页，点「追更此剧」即可添加。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(store.sortedItems) { item in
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
        .sheet(item: $missingTarget) { item in
            MissingEpisodesSheet(item: item)
        }
        .sheet(item: $coverTarget) { item in
            CoverEditSheet(item: item)
        }
        .sheet(item: $windowTarget) { item in
            KeepUnwatchedSheet(item: item)
        }
        .task { await FollowScheduler.shared.checkAll(force: false) }
    }

    @ViewBuilder
    private func row(_ item: FollowItem) -> some View {
        let ownedMax = FollowScheduler.shared.maxOwnedEpisode(seriesTitle: item.seriesTitle)
        let available = FollowScheduler.shared.availableEpisodes(for: item)

        HStack(alignment: .top, spacing: 10) {
            coverView(item)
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
                if item.isCompleted == true {
                    Text(item.completionBadge ?? "已完结")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.green.opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(Color.green.opacity(0.45), lineWidth: 0.6))
                        .foregroundStyle(Color.green)
                        .accessibilityLabel(item.completionBadge ?? "已完结")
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
                if ownedMax > 0 {
                    Text("· 库内已拥有至 第\(ownedMax)集")
                } else {
                    Text("· 库内暂无")
                }
                if let last = item.lastCheckedAt {
                    Text("· " + Self.relative(last))
                }
                if item.failureCount > 0 {
                    Text("· 失败 \(item.failureCount) 次"
                         + (item.lastFailureReason.map { "（\($0)）" } ?? ""))
                        .foregroundStyle(.orange)
                }
                Spacer()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if available.isEmpty {
                if ownedMax > 0 {
                    Text("库内已拥有至 第\(ownedMax)集")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    ForEach(available.prefix(5), id: \.episode) { row in
                        let isLatest = row.episode == available.last?.episode
                        let label = row.media != nil
                            ? "第\(row.episode)集" + (isLatest ? "（最新）" : "")
                            : "第\(row.episode)集·"
                        Button(label) {
                            if row.media != nil {
                                download(item, episode: row.episode)
                            } else if let page = row.page {
                                openInBrowser(item, episode: row.episode, pageURL: page)
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .buttonStyle(.bordered)
                        .disabled(row.media == nil && row.page == nil)
                        .accessibilityLabel(row.media != nil
                                            ? "第\(row.episode)集" + (isLatest ? "，最新" : "")
                                            : "第\(row.episode)集，该站未提供直链，点击用内置浏览器打开")
                    }
                    if available.count > 5 {
                        Text("另有 \(available.count - 5) 集")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                if available.contains(where: { $0.media == nil }) {
                    Text("「第N集·」= 该站未提供直链，点击用内置浏览器打开该集（嗅探到 m3u8 后可加入下载）")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            if !item.urlChanged.isEmpty {
                Text("地址已更新：" + item.urlChanged.map { "第\($0)集" }.joined(separator: "、"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            let keepN = window.keepCount(for: item)
            if keepN > 0 {
                let managed = window.managedItems(for: item)
                let unwatched = managed.filter { window.isUnwatched($0, item: item) }.count
                let retainedWatched = managed.count - unwatched
                let pending = item.pendingAutoEpisodes ?? []
                HStack(spacing: 6) {
                    Text("未看完 \(unwatched)/\(keepN) 集"
                         + (retainedWatched > 0 ? " · 已看完保留 \(retainedWatched) 集" : ""))
                    if !pending.isEmpty {
                        Text("· 待下载 " + pending.prefix(3).map { "第\($0)集" }.joined(separator: "、") +
                             (pending.count > 3 ? " 等 \(pending.count) 集" : ""))
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button("补下缺失集") { missingTarget = item }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                if item.hasUnread {
                    Button("标记已读") { store.markRead(id: item.id) }
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
                Spacer()
            }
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
            if item.isCompleted == true {
                Button {
                    store.clearCompletion(id: item.id)
                } label: {
                    Label("取消完结标记", systemImage: "xmark.seal")
                }
            } else if item.completionDismissed == true {
                Button {
                    store.restoreCompletionDetection(id: item.id)
                } label: {
                    Label("恢复完结识别", systemImage: "arrow.clockwise.circle")
                }
            }
            Button {
                store.update(id: item.id) { $0.enabled.toggle() }
            } label: {
                Label(item.enabled ? "暂停追更" : "恢复追更", systemImage: "pause.circle")
            }
            Button {
                store.update(id: item.id) { $0.autoDownload.toggle() }
            } label: {
                Label(item.autoDownload ? "关闭自动下载" : "开启自动下载", systemImage: "arrow.down.circle")
            }
            Button {
                windowTarget = item
            } label: {
                Label("保留未看完集数…", systemImage: "number.circle")
            }
            Button {
                Task { await FollowScheduler.shared.checkAll(force: true) }
            } label: {
                Label("立即检查", systemImage: "arrow.clockwise")
            }
            Button {
                coverTarget = item
            } label: {
                Label("手动设置封面", systemImage: "photo")
            }
            Button {
                refetchCover(item)
            } label: {
                Label("从页面重新获取封面", systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
                repairPageMap(item)
            } label: {
                Label("修复页面地址", systemImage: "link.badge.plus")
            }
            Button {
                store.resetToPageOnly(id: item.id)
            } label: {
                Label("恢复页面地址", systemImage: "arrow.uturn.backward")
            }
        }
    }

    /// 重新抓剧集页，重建"集号→页面地址"（只补空缺，不动直链）
    private func repairPageMap(_ item: FollowItem) {
        Task {
            guard let url = URL(string: item.pageURL) else { return }
            let outcome = await FollowScout.fetch(url, cookies: item.cookies, userAgent: item.userAgent)
            guard let html = outcome.html else {
                DiagnosticsLog.write("[追更] 修复页面地址失败：抓取失败")
                return
            }
            let pages = FollowScout.episodePageLinks(in: html, base: url)
            guard !pages.isEmpty else {
                DiagnosticsLog.write("[追更] 修复页面地址失败：页面未提供集链接")
                return
            }
            FollowStore.shared.update(id: item.id) { stored in
                var map = stored.episodePageMap ?? [:]
                for (episode, link) in pages where map[episode] == nil {
                    map[episode] = link
                }
                stored.episodePageMap = map
            }
            DiagnosticsLog.write("[追更] 修复页面地址 " + String(pages.count) + " 条")
        }
    }

    /// 重新抓一次目录页，找封面并下载
    private func refetchCover(_ item: FollowItem) {
        Task {
            guard let url = URL(string: item.pageURL) else { return }
            let outcome = await FollowScout.fetch(url, cookies: item.cookies, userAgent: item.userAgent)
            guard let html = outcome.html,
                  let poster = FollowScout.posterURL(in: html, base: url) else {
                DiagnosticsLog.write("[追更] 重新获取封面失败：未识别到图片")
                return
            }
            FollowStore.shared.update(id: item.id) { $0.coverURL = poster }
            if let file = await FollowCoverStore.fetchAndStore(url: poster,
                                                               referer: item.pageURL,
                                                               userAgent: item.userAgent,
                                                               cookies: item.cookies,
                                                               id: item.id) {
                FollowStore.shared.update(id: item.id) { $0.coverFile = file }
            }
        }
    }

    @ViewBuilder
    private func coverView(_ item: FollowItem) -> some View {
        Group {
            if let url = FollowCoverStore.localURL(file: item.coverFile),
               let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.gray.opacity(0.16)
                    Text(String(item.seriesTitle.prefix(1)))
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 56, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onTapGesture { coverTarget = item }
    }

    private func download(_ item: FollowItem, episode: Int) {
        guard let text = item.mediaURL(episode) else {
            // 直链过期或不存在：回收并改用浏览器
            if item.rawMediaURL(episode) != nil {
                store.invalidateMedia(id: item.id, episode: episode, reason: "超过有效期")
            }
            if let page = item.pageURL(episode) {
                openInBrowser(item, episode: episode, pageURL: page)
            }
            return
        }
        guard let url = URL(string: text) else { return }
        DownloadManager.shared.start(url: url,
                                     title: item.seriesTitle + " 第" + String(episode) + "集")
        store.markEpisodeHandled(id: item.id, episode: episode)
        DiagnosticsLog.write("[追更] 手动下载 第 " + String(episode) + " 集")
    }

    private func openInBrowser(_ item: FollowItem, episode: Int, pageURL: String) {
        guard let url = URL(string: pageURL) else { return }
        BrowserPresenter.shared.open(url: url, backfillItemID: item.id, backfillEpisode: episode)
        DiagnosticsLog.write("[追更] 打开该集页面 第 " + String(episode) + " 集 → " + pageURL)
    }

    private static func relative(_ date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 { return "刚刚检查" }
        if seconds < 3600 { return String(seconds / 60) + " 分钟前" }
        if seconds < 86400 { return String(seconds / 3600) + " 小时前" }
        return String(seconds / 86400) + " 天前"
    }
}

/// 补下缺失集：逐集检查"页面有地址、库内没有"
struct MissingEpisodesSheet: View {
    let item: FollowItem
    @ObservedObject private var store = FollowStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<Int> = []
    @State private var loaded = false

    /// 弹窗打开期间追更检查可能更新条目，始终以 store 中最新数据为准
    private var currentItem: FollowItem {
        store.items.first(where: { $0.id == item.id }) ?? item
    }

    private var list: [(episode: Int, media: String?, page: String?, owned: Bool)] {
        FollowScheduler.shared.episodeRows(for: currentItem)
    }

    /// 可勾选的集（库内没有且存在直链）
    private var selectableEpisodes: [Int] {
        list.filter { !$0.owned && $0.media != nil }.map { $0.episode }
    }

    /// 是否已全选（用于按钮文案切换）
    private var allSelected: Bool {
        !selectableEpisodes.isEmpty && selected.count == selectableEpisodes.count
    }

    var body: some View {
        NavigationStack {
            List {
                if list.isEmpty {
                    Text("页面未提供任何集地址")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(list, id: \.episode) { row in
                    let canDownload = !row.owned && row.media != nil
                    let canOpen = !row.owned && row.media == nil && row.page != nil
                    if canOpen {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("第 \(row.episode) 集")
                                if let page = row.page {
                                    Text(page)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Button("打开该集") {
                                if let page = row.page, let url = URL(string: page) {
                                    BrowserPresenter.shared.open(url: url,
                                                                 backfillItemID: currentItem.id,
                                                                 backfillEpisode: row.episode)
                                    dismiss()
                                }
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                        }
                    } else {
                        Toggle(isOn: Binding(
                            get: { selected.contains(row.episode) },
                            set: { value in
                                if value { selected.insert(row.episode) } else { selected.remove(row.episode) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("第 \(row.episode) 集")
                                    if row.owned {
                                        Text("库内已有")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if row.page == nil && row.media == nil {
                                        Text("地址缺失")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                if let media = row.media {
                                    Text(media)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(row.owned ? .secondary : .primary)
                        }
                        .disabled(!canDownload)
                    }
                }
            }
            .navigationTitle("补下缺失集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button(allSelected ? "取消全选" : "全选可下载") {
                        if allSelected {
                            selected.removeAll()
                        } else {
                            selected = Set(selectableEpisodes)
                        }
                    }
                    .disabled(selectableEpisodes.isEmpty)
                    Spacer()
                    Button("下载选中 \(selected.count)") { run() }
                        .disabled(selected.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            if !loaded {
                loaded = true
                selected.removeAll()      // 默认全不选
            }
        }
        .onChange(of: store.items) { _ in
            let valid = Set(selectableEpisodes)
            selected = selected.intersection(valid)
        }
    }

    private func run() {
        let current = currentItem
        for episode in selected.sorted() {
            guard let text = current.mediaURL(episode), let url = URL(string: text) else { continue }
            DownloadManager.shared.start(url: url,
                                         title: current.seriesTitle + " 第" + String(episode) + "集")
            store.markEpisodeHandled(id: current.id, episode: episode)
        }
        DiagnosticsLog.write("[追更] 补下缺失集 " + String(selected.count) + " 集")
        dismiss()
    }
}

/// 追更确认面板（允许手动改正集号与地址）
struct FollowConfirmSheet: View {
    let scout: FollowScout.Scout
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var episode: String
    @State private var urlText: String
    @State private var posterURL: String?
    @State private var posterDraft = ""
    @State private var showPosterEdit = false

    init(scout: FollowScout.Scout) {
        self.scout = scout
        _title = State(initialValue: scout.seriesTitle)
        _episode = State(initialValue: String(scout.latestEpisode))
        _urlText = State(initialValue: scout.latestURL ?? "")
        _posterURL = State(initialValue: scout.posterURL)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        posterPreview
                        VStack(alignment: .leading, spacing: 4) {
                            Text(posterURL == nil ? "未识别到封面" : "点击封面可更换")
                                .font(.caption)
                                .foregroundStyle(posterURL == nil ? .orange : .secondary)
                            Text("支持粘贴图片地址；也可稍后在追更列表里更换")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        posterDraft = posterURL ?? ""
                        showPosterEdit = true
                    }
                }

                Section("剧集") {
                    TextField("剧名", text: $title)
                    TextField("最新集号", text: $episode)
                        .keyboardType(.numberPad)
                    if let completion = scout.completion, completion.completed {
                        Label(completion.badge ?? "已完结", systemImage: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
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
            .alert("封面图片地址", isPresented: $showPosterEdit) {
                TextField("https://…", text: $posterDraft)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("使用") {
                    let text = posterDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    posterURL = text.isEmpty ? nil : text
                }
                Button("清空封面", role: .destructive) { posterURL = nil }
                Button("取消", role: .cancel) {}
            } message: {
                Text("留空或点「清空封面」则使用占位图。")
            }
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

    @ViewBuilder
    private var posterPreview: some View {
        Group {
            if let text = posterURL, let url = URL(string: text) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        ZStack {
                            Color.gray.opacity(0.16)
                            Image(systemName: "photo")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                ZStack {
                    Color.gray.opacity(0.16)
                    Image(systemName: "photo.badge.plus")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 56, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
    }

    private func save() {
        let number = Int(episode.trimmingCharacters(in: .whitespaces)) ?? scout.latestEpisode
        var item = FollowItem(seriesTitle: title.trimmingCharacters(in: .whitespaces),
                             pageURL: scout.pageURL.absoluteString,
                             latestEpisode: number,
                             latestEpisodeURL: urlText.isEmpty ? nil : urlText)
        item.knownEpisodes = scout.episodeMap.merging(scout.episodePages) { media, _ in media }
        item.mediaMap = scout.episodeMap.isEmpty ? nil : scout.episodeMap
        item.episodePageMap = scout.episodePages.isEmpty ? nil : scout.episodePages
        if let mapped = scout.episodeMap[number] { item.latestEpisodeURL = mapped }
        item.lastSeenEpisode = number
        item.cookies = scout.cookies
        item.userAgent = scout.userAgent
        item.coverURL = posterURL
        if let completion = scout.completion, completion.completed {
            item.isCompleted = true
            item.completionTotal = completion.totalEpisodes
            item.completionBadge = completion.badge
            item.completedAt = Date()
        }
        // 先在"列表页封面暂存池"里找（blob 封面只能这样拿）
        if let pooled = FollowCoverPool.shared.take(title: item.seriesTitle,
                                                    pageURL: scout.pageURL.absoluteString,
                                                    id: item.id) {
            item.coverFile = pooled
        }
        item.lastCheckedAt = Date()
        let defaultKeep = FeatureFlags.followKeepUnwatched
        if defaultKeep > 0 {
            item.keepUnwatched = defaultKeep
            item.autoDownload = true
        }
        let added = FollowStore.shared.add(item)
        if added, defaultKeep > 0 {
            FollowWindowManager.shared.setKeepUnwatched(itemID: item.id, count: defaultKeep)
        }
        FollowNotifier.ensureAuthorization()

        // 后台下载封面（不阻塞添加；已有暂存池封面则不覆盖）
        if let poster = posterURL, item.coverFile == nil {
            let id = item.id
            let referer = scout.pageURL.absoluteString
            Task {
                if let file = await FollowCoverStore.fetchAndStore(url: poster,
                                                                   referer: referer,
                                                                   userAgent: scout.userAgent,
                                                                   cookies: scout.cookies,
                                                                   id: id) {
                    FollowStore.shared.update(id: id) { $0.coverFile = file }
                }
            }
        }
        _ = added
        dismiss()
    }
}

/// 保留未看完集数设置（每天从观看进度往后保留接下来 N 集未看完）
private struct KeepUnwatchedSheet: View {
    let itemID: UUID
    @ObservedObject private var store = FollowStore.shared
    @ObservedObject private var window = FollowWindowManager.shared
    @State private var count: Int
    @Environment(\.dismiss) private var dismiss

    init(item: FollowItem) {
        self.itemID = item.id
        _count = State(initialValue: FollowWindowManager.shared.keepCount(for: item))
    }

    private var item: FollowItem? {
        store.items.first(where: { $0.id == itemID })
    }

    private var matches: [VideoItem] {
        guard let item else { return [] }
        return window.matchingExistingItems(for: item)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: $count, in: 0...99) {
                        Text(count == 0 ? "不限制（关闭）" : "保留未看完 \(count) 集")
                    }
                } header: {
                    Text("保留未看完集数")
                } footer: {
                    Text("N 是未看完的待看集数。从观看进度往后按顺序保持接下来 N 集未看完；看完的集先作为已看完占位保留、不立即删除；只有新集下载成功入库后，才按库内总数超额清理最早的已看完占位，使该剧库内总数保持 N 集。未看完已满 N 时新集先挂起待下载，不自动删除未看完的集。")
                }

                if count > 0, let item {
                    Section {
                        if matches.isEmpty {
                            Text("库内没有需要纳入的已有条目")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("库内检测到 \(matches.count) 个匹配条目，保存后将纳入该剧管理（只计为未看完，不会自动删除未看完的集）")
                        }
                        if let watched = item.watchedEpisodes, !watched.isEmpty {
                            Text("已记录看完：" + watched.map { "第\($0)集" }.joined(separator: "、"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("首次开启会把匹配条目纳入管理；若现有未看完已超过 N 集，不会自动删除未看完，只暂停补下，等看完后自然收敛。")
                    }
                }

                Section {
                    Button("保存") {
                        window.setKeepUnwatched(itemID: itemID, count: count)
                        dismiss()
                    }
                }
            }
            .navigationTitle("保留未看完集数")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
