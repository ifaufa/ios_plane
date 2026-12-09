import SwiftUI
import AVKit
import UIKit
import UniformTypeIdentifiers

struct PlayerView: View {
    static let autoLandscapeKey = "playback.autoLandscape"

    @ObservedObject var store: PlaybackStore

    @Environment(\.dismiss) private var dismiss
    private var player: AVPlayer { store.player }
    private var title: String { store.title }
    private var startPosition: Double { 0 }
    @StateObject private var gestures = PlayerGestureModel()
    @State private var immersive = true
    @State private var timeObserver: Any?
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0
    @State private var lastSavedTime: Double = 0
    @State private var initialBrightness: CGFloat = -1
    @State private var showLoopPanel = false
    @State private var lastLongPressAt = Date.distantPast
    /// 手动解锁旋转后，本次播放不再自动锁定方向
    @State private var orientationUnlocked = false
    @State private var showEditor = false
    @ObservedObject private var subtitles = SubtitleCenter.shared
    @State private var subtitleTime: Double = 0
    @State private var subtitleObserver: Any?
    @State private var showSubtitleImporter = false
    @AppStorage(SegmentEditStore.enabledKey) private var editEnabled = true
    /// 全屏常驻时钟：0 关闭，1 仅时间，2 时间+日期
    @AppStorage("playback.clockMode") private var clockMode = 0
    @AppStorage(FeatureFlags.ttsKey) private var ttsMasterEnabled = false
    @AppStorage("tts.session") private var ttsSession = false
    @AppStorage(FeatureFlags.translateKey) private var translateFeatureEnabled = true
    @AppStorage(FeatureFlags.convertKey) private var convertFeatureEnabled = true
    @AppStorage(FeatureFlags.sleepKey) private var sleepFeatureEnabled = true
    @AppStorage(FeatureFlags.asrKey) private var asrFeatureEnabled = true
    @ObservedObject private var subtitleGen = SubtitleGenStore.shared
    @State private var showCustomSleep = false
    @State private var showSubtitleStyle = false
    @State private var showCueEditor = false
    @State private var cueEditIndex = 0
    @State private var cueEditSecondary = false
    @State private var cueEditTime: Double = 0
    @AppStorage("playback.sleepExit") private var sleepExitOnEnd = false
    @State private var customSleepText = ""

    private static let clockDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMdEEE")
        return formatter
    }()

    private static let clockTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("Hm")
        return formatter
    }()

    private static func clockDate(_ date: Date) -> String {
        clockDateFormatter.string(from: date)
    }

    private static func clockTime(_ date: Date) -> String {
        clockTimeFormatter.string(from: date)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            PlayerHostView(player: player, model: gestures, gravity: store.gravityMode)
                .ignoresSafeArea()

            if let hud = gestures.hud {
                PlayerHUDView(hud: hud)
                    .allowsHitTesting(false)
            }

            subtitleOverlay

            if let editable = cueEditTarget {
                VStack {
                    Spacer()
                    Button {
                        let live = store.player.currentTime().seconds
                        let seconds = live.isFinite ? live : subtitleTime
                        cueEditIndex = editable.index
                        cueEditSecondary = editable.isSecondary
                        if let hit = subtitles.cueIndex(at: seconds, isSecondary: editable.isSecondary) {
                            cueEditIndex = hit
                        }
                        cueEditTime = seconds
                        if store.isPlaying { store.player.pause() }
                        subtitleTime = seconds
                        showCueEditor = true
                        DiagnosticsLog.write("[字幕] 编辑目标 时间=" + String(format: "%.1f", seconds)
                                             + "s 第=" + String(cueEditIndex + 1)
                                             + " 句 轨=" + (editable.isSecondary ? "次" : "主"))
                    } label: {
                        Label("编辑这句", systemImage: "square.and.pencil")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.6), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, subtitles.positionIndex == 0 ? 142 : 120)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // 常驻时钟：仅在控制条隐藏时显示（控制条展开时顶部已有完整日期时间）
            if clockMode > 0, !gestures.chromeVisible {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    HStack(spacing: 5) {
                        Image(systemName: "clock")
                            .font(.system(size: 10, weight: .semibold))
                        Text(clockMode == 2
                             ? Self.clockDate(context.date) + " " + Self.clockTime(context.date)
                             : Self.clockTime(context.date))
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.85), radius: 3, x: 0, y: 1)
                }
                .allowsHitTesting(false)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 10)
                .padding(.trailing, 14)
                .transition(.opacity)
            }

            if gestures.chromeVisible {
                chrome
            }

            if let next = store.countdownNext {
                countdownCard(next: next)
            }

            if store.isFinished {
                VStack(spacing: 12) {
                    Text("已播放完")
                        .font(.headline)
                    Button {
                        store.player.seek(to: .zero)
                        store.play()
                    } label: {
                        Text("重新播放")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 7)
                            .background(.white.opacity(0.18), in: Capsule())
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 26)
                .padding(.vertical, 18)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16))
            }


            if store.isMarkingPoints {
                HStack(spacing: 8) {
                    Button {
                        if gestures.chromeVisible {
                            gestures.chromeVisible = false
                        } else {
                            gestures.pokeChrome()
                        }
                    } label: {
                        Text("控制条")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.white.opacity(0.22), in: Capsule())
                    }
                    Text("左=－1s ｜ 中上=设A 中下=设B ｜ 右=＋1s")
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Button("完成") { store.isMarkingPoints = false }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.white.opacity(0.22), in: Capsule())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.black.opacity(0.75), in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 44)
            }

            if let notice = store.loopNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.75), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 72)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .statusBarHidden(immersive)
        .fileImporter(isPresented: $showSubtitleImporter,
                      allowedContentTypes: subtitleTypes,
                      allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            if SubtitleCenter.shared.importFile(from: url) {
                DiagnosticsLog.write("[字幕] 导入成功 " + url.lastPathComponent)
            }
        }
        .sheet(isPresented: $showLoopPanel) {
            LoopRangeSheet(store: store, duration: duration)
        }
        .sheet(isPresented: $showCueEditor) {
            SubtitleEditSheet(center: subtitles,
                              index: cueEditIndex,
                              isSecondary: cueEditSecondary,
                              playheadTime: cueEditTime) { saved in
                if saved, !store.isPlaying {
                    store.player.play()
                }
            }
        }
        .sheet(isPresented: $showSubtitleStyle) {
            SubtitleStyleSheet(subtitles: subtitles)
        }
        .sheet(isPresented: $showCustomSleep) {
            CustomSleepSheet { minutes in
                store.setSleep(minutes: minutes)
            }
        }
        .sheet(isPresented: $showEditor) {
            SegmentEditSheet(playback: store)
        }
        .persistentSystemOverlays(immersive ? .hidden : .automatic)
        .onChange(of: store.videoID) { _ in
            // 连播切集：播放器不重建，需要重新准备该集的字幕
            SubtitleCenter.shared.prepare(for: store.currentVideo)
            // 字幕生成状态跟随视频：切走后旧视频的"生成中/已生成"不再显示
            SubtitleGenStore.shared.resetIfNeeded(for: store.currentVideo?.id)
        }
        .onDisappear { SubtitleCenter.shared.clear() }
        .subtitleTranslationHost()
        .task {
            if ttsMasterEnabled, UserDefaults.standard.object(forKey: "tts.session") == nil {
                ttsSession = true
            }
        }
        .onChange(of: subtitleTime) { _ in
            guard ttsMasterEnabled, ttsSession else { return }
            SubtitleSpeaker.shared.handle(text: readableSubtitleText())
        }
        .onChange(of: store.sleepExitRequested) { requested in
            if requested {
                store.sleepExitRequested = false
                store.close(notify: false)
                dismiss()
            }
        }
        .onChange(of: store.isPlaying) { playing in
            if !playing { SubtitleSpeaker.shared.stopAll() }
        }
        .onChange(of: store.gravityMode) { mode in
            gestures.show(PlayerHUD(kind: .seek, progress: 0, text: mode.title, detail: mode.detail))
            gestures.scheduleHide()
        }
        .onChange(of: store.isMarkingPoints) { active in
            if active {
                gestures.chromeVisible = true
                DiagnosticsLog.write("[手势] 进入设点模式（顶部 150pt 让给提示条，其余由 UIKit 四区处理）")
            } else {
                DiagnosticsLog.write("[手势] 退出设点模式")
            }
        }
        .onAppear {
            startPlayback()
            if store.pendingOpenEditor {
                store.pendingOpenEditor = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { showEditor = true }
            }
        }
        .onDisappear { stopPlayback() }
    }

    // MARK: - 自绘控制层

    private var chrome: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button {
                    store.close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(.black.opacity(0.45), in: Circle())
                        .contentShape(Circle())
                }

                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer()

                Button {
                    store.exitFullscreen()
                    gestures.pokeChrome()
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(.black.opacity(0.45), in: Circle())
                        .contentShape(Circle())
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, immersive ? 8 : 16)

            TimelineView(.periodic(from: .now, by: 30)) { context in
                HStack(spacing: 6) {
                    Text(Self.clockDate(context.date))
                        .font(.caption2)
                    Text("·")
                        .opacity(0.5)
                    Text(Self.clockTime(context.date))
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(.black.opacity(0.4), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
            }
            .allowsHitTesting(false)
            .padding(.top, 6)

            Spacer()

            bottomBar
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
        }
        .transition(.opacity)
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button { togglePlay() } label: {
                    Image(systemName: gestures.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 32, height: 32)
                }

                Text("\(Self.formatTime(displayedTime)) / \(Self.formatTime(duration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))

                if store.isAirPlaying {
                    Label("投屏中", systemImage: "airplayvideo")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.18), in: Capsule())
                }

                AirPlayRouteButton()
                    .frame(width: 30, height: 30)

                Button {
                    toggleOrientationUnlock()
                } label: {
                    Image(systemName: orientationUnlocked ? "lock.rotation.open" : "lock.rotation")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(orientationUnlocked ? 1 : 0.75))
                        .frame(width: 28, height: 28)
                }

                if editEnabled {
                    Button {
                        showEditor = true
                    } label: {
                        Image(systemName: "scissors")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(width: 28, height: 28)
                    }
                }

                subtitleMenu
                if sleepFeatureEnabled {
                    Menu {
                        Text(sleepExitOnEnd ? "到点：退出播放器" : "到点：暂停播放")
                        Divider()
                        Button("15 分钟") { store.setSleep(minutes: 15) }
                        Button("30 分钟") { store.setSleep(minutes: 30) }
                        Button("60 分钟") { store.setSleep(minutes: 60) }
                        Button("自定义…") { showCustomSleep = true }
                        Divider()
                        Button("本集结束后停止") { store.setSleepUntilEndOfEpisode() }
                        if store.sleepActive {
                            Divider()
                            Button("取消定时", role: .destructive) { store.cancelSleep() }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: store.sleepActive ? "moon.zzz.fill" : "moon.zzz")
                                .font(.caption)
                            if store.sleepActive, store.sleepRemaining > 0 {
                                Text(Self.sleepRemainingText(store.sleepRemaining))
                                    .font(.caption2.monospacedDigit())
                            }
                        }
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(height: 28)
                    }
                }
                gravityMenu
                rateMenu

                Spacer()

                loopControls
            }

            markingBar

            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubTime : currentTime },
                    set: { scrubTime = $0 }
                ),
                in: 0...max(duration, 0.1),
                onEditingChanged: { editing in
                    if editing {
                        isScrubbing = true
                        scrubTime = currentTime
                        store.beginScrub()
                        gestures.isPlaying = false
                    } else {
                        player.seek(to: CMTime(seconds: scrubTime, preferredTimescale: 600),
                                    toleranceBefore: .zero,
                                    toleranceAfter: .zero)
                        isScrubbing = false
                        store.endScrub()
                        store.handleSeek(to: scrubTime)
                        gestures.isPlaying = store.isPlaying
                    }
                    gestures.pokeChrome()
                }
            )
            .tint(.white)
            .disabled(duration <= 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
        .foregroundStyle(.white)
    }

    private var displayedTime: Double {
        isScrubbing ? scrubTime : currentTime
    }

    // MARK: - 片头片尾打点

    // MARK: - A-B 循环控制条

    private var loopMarkTitle: String {
        if let start = store.loopStart, store.loopEnd != nil {
            return "重设"
        } else if store.loopStart != nil {
            return "设 B"
        }
        return "设 A"
    }

    private var loopRangeTitle: String {
        guard let start = store.loopStart else { return "" }
        if let end = store.loopEnd {
            return "A " + Self.formatTime(start) + " ↔ B " + Self.formatTime(end)
        }
        return "A " + Self.formatTime(start)
    }

    private var loopControls: some View {
        HStack(spacing: 6) {
            Text(loopMarkTitle)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(.white.opacity(0.16), in: Capsule())
                .contentShape(Capsule())
                .onTapGesture {
                    if Date().timeIntervalSince(lastLongPressAt) < 0.6 { return }
                    store.markLoopPoint()
                }
                .onLongPressGesture(minimumDuration: 0.6) {
                    lastLongPressAt = Date()
                    store.clearLoopPoints()
                    store.stopLooping()
                }

            if store.loopStart != nil {
                Button {
                    showLoopPanel = true
                } label: {
                    Text(loopRangeTitle)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(store.isLooping ? Color.cyan : .white.opacity(0.9))
                        .underline()
                }
            }

            Button {
                store.toggleLooping()
            } label: {
                Text(store.isLooping ? "循环中" : "循环")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(store.isLooping ? Color.cyan.opacity(0.45) : Color.white.opacity(0.16),
                                in: Capsule())
            }
            .disabled(store.loopStart == nil || store.loopEnd == nil)
            .opacity((store.loopStart == nil || store.loopEnd == nil) ? 0.45 : 1)
        }
    }

    private var markingBar: some View {
        HStack(spacing: 10) {
            Button {
                store.markIntroHere()
            } label: {
                Label("片头", systemImage: "text.insert")
            }

            if let intro = store.seriesTiming?.introLength, intro > 0 {
                Text(PlaybackStore.timeText(intro))
                    .font(.caption2.monospacedDigit())
                    .opacity(0.85)
            }

            Divider().frame(height: 14).overlay(.white.opacity(0.3))

            Button {
                store.markOutroHere()
            } label: {
                Label("片尾", systemImage: "text.append")
            }

            if let outro = store.seriesTiming?.outroLength, outro > 0 {
                Text(PlaybackStore.timeText(outro))
                    .font(.caption2.monospacedDigit())
                    .opacity(0.85)
            } else if store.seriesTiming != nil {
                Text("无片尾")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.6))
            }

            Spacer(minLength: 0)

            Button {
                store.skipForThisEpisode()
            } label: {
                Text("本集不跳过")
            }
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.white.opacity(0.92))
        .labelStyle(.titleAndIcon)
    }

    private func countdownCard(next: VideoItem) -> some View {
        VStack(spacing: 10) {
            Text("\(store.countdownRemaining) 秒后播放下一集")
                .font(.subheadline.weight(.semibold))
            Text(next.title)
                .font(.caption)
                .opacity(0.85)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button {
                    store.skipCountdownNow()
                } label: {
                    Text("立即跳转")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.9), in: Capsule())
                        .foregroundStyle(.black)
                }
                Button {
                    store.cancelCountdown()
                } label: {
                    Text("取消")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.18), in: Capsule())
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 16))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(.trailing, 28)
        .padding(.bottom, 120)
    }

    // MARK: - 播放控制

    private func togglePlay() {
        store.togglePlay()
        gestures.isPlaying = store.isPlaying
        gestures.pokeChrome()
    }

    private var gravityMenu: some View {
        Menu {
            ForEach(PlaybackStore.VideoGravityMode.allCases, id: \.self) { mode in
                Button(gravityLabel(mode)) { store.setGravity(mode) }
            }
        } label: {
            Image(systemName: store.gravityMode.icon)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 28, height: 28)
        } primaryAction: {
            store.cycleGravity()
        }
    }

    private func gravityLabel(_ mode: PlaybackStore.VideoGravityMode) -> String {
        let mark = store.gravityMode == mode ? "✓ " : ""
        return mark + mode.title + "（" + mode.detail + "）"
    }

    private var rateMenu: some View {
        Menu {
            ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { value in
                Button {
                    store.setPlaybackRate(Float(value))
                } label: {
                    if abs(Double(store.playbackRate) - value) < 0.01 {
                        Label(Self.rateText(value), systemImage: "checkmark")
                    } else {
                        Text(Self.rateText(value))
                    }
                }
            }
        } label: {
            Text(Self.rateText(Double(store.playbackRate)))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 34, height: 28)
        }
    }

    private static func secondsText(_ seconds: Double) -> String {
        seconds >= 1 ? String(format: "%.0f 秒", seconds) : "无"
    }

    private static func rateText(_ value: Double) -> String {
        if abs(value - 1.0) < 0.01 { return "1×" }
        return String(format: "%g×", value)
    }

    // MARK: - 字幕

    @ViewBuilder
    private var subtitleOverlay: some View {
        let texts = subtitles.texts(at: subtitleTime)
        let generating = (texts.primary == nil && texts.secondary == nil)
            && SubtitleGenStore.shared.isGenerating(for: store.currentVideo?.id)
        let primaryPos = subtitles.positionIndex
        let secondaryPos = subtitles.secondaryStyle.positionIndex
        if texts.primary != nil || texts.secondary != nil || generating {
            if primaryPos == secondaryPos {
                VStack(spacing: 4) {
                    if let primary = texts.primary { subtitleLine(primary, secondary: false) }
                    if let secondary = texts.secondary { subtitleLine(secondary, secondary: true) }
                    if generating { subtitleLine("字幕生成中…", secondary: true) }
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: primaryPos == 0 ? .bottom : .center)
                .padding(.bottom, primaryPos == 0 ? 96 : 0)
                .allowsHitTesting(false)
            } else {
                ZStack {
                    if let primary = texts.primary {
                        subtitleLine(primary, secondary: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity,
                                   alignment: primaryPos == 0 ? .bottom : .center)
                            .padding(.bottom, primaryPos == 0 ? 96 : 0)
                    }
                    if let secondary = texts.secondary {
                        subtitleLine(secondary, secondary: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity,
                                   alignment: secondaryPos == 0 ? .bottom : .center)
                            .padding(.bottom, secondaryPos == 0 ? 96 : 0)
                    }
                    if generating {
                        subtitleLine("字幕生成中…", secondary: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity,
                                   alignment: secondaryPos == 0 ? .bottom : .center)
                            .padding(.bottom, secondaryPos == 0 ? 96 : 0)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }


    /// 把当前主字幕翻译为中文（写入 zh.vtt 并设为次轨）
    @ViewBuilder
    private var translationStatusItem: some View {
        if #available(iOS 18.0, *) {
            if let error = SubtitleTranslator.shared.lastError {
                Text("翻译失败：" + error)
                    .font(.caption2)
            }
        }
    }

    private func translateCurrentSubtitle() {
        guard #available(iOS 18.0, *) else { return }
        let cues = subtitles.primaryCues
        guard !cues.isEmpty else { return }
        Task { @MainActor in
            let texts = cues.map { $0.text }
            let outcome = await SubtitleTranslator.shared.translate(texts, to: "zh-Hans")
            guard outcome.error == nil, outcome.texts.count == cues.count else {
                store.notifyTransient(outcome.error ?? "翻译未完成")
                return
            }
            let vtt = SubtitleTranslationWriter.vtt(from: cues, translations: outcome.texts)
            _ = SubtitleCenter.shared.writeTranslatedTrack(named: "zh.vtt", vtt: vtt)
        }
    }

    private static func sleepRemainingText(_ seconds: Int) -> String {
        seconds >= 60 ? String(seconds / 60) + " 分后停" : String(max(0, seconds)) + " 秒后停"
    }

    private var playerDuration: Double {
        let value = store.player.currentItem?.duration.seconds ?? 0
        return value.isFinite && value > 0 ? value : 0
    }

    /// 暂停时可编辑的目标句（暂停 + 当前句存在/刚消失 3 秒内）
    private var cueEditTarget: SubtitleCenter.EditableCue? {
        guard !store.isPlaying else { return nil }
        return subtitles.editableCue(at: subtitleTime)
    }

    private func readableSubtitleText() -> String? {
        let texts = subtitles.texts(at: subtitleTime)
        switch SubtitleSpeaker.trackIndex {
        case 1:
            return texts.secondary
        case 2:
            let parts = [texts.primary, texts.secondary].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: "，")
        default:
            return texts.primary
        }
    }

    private func subtitleLine(_ text: String, secondary: Bool) -> some View {
        let colorIndex = secondary ? subtitles.secondaryStyle.colorIndex : subtitles.colorIndex
        let fontSizeIndex = secondary ? subtitles.secondaryStyle.fontSizeIndex : subtitles.fontSizeIndex
        let background = secondary ? subtitles.secondaryStyle.backgroundIndex : subtitles.backgroundIndex
        return Text(text)
            .font(.system(size: SubtitleCenter.fontSize(for: fontSizeIndex), weight: .semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(SubtitleCenter.color(for: colorIndex))
            .padding(.horizontal, background == 0 ? 10 : 6)
            .padding(.vertical, background == 0 ? 0 : 2)
            .background(background == 0 ? Color.clear : (background == 2 ? Color.black.opacity(0.7) : Color.black.opacity(0.35)),
                        in: RoundedRectangle(cornerRadius: 4))
    }

    private var subtitleTypes: [UTType] {
        var types: [UTType] = ["srt", "vtt", "ass", "ssa"].compactMap { UTType(filenameExtension: $0) }
        types.append(.plainText)
        return types
    }

    @ViewBuilder
    private var subtitleMenu: some View {
        Menu {
            Button("关闭主字幕") { subtitles.selectPrimary(nil) }
            ForEach(subtitles.tracks) { track in
                Button((subtitles.primary?.id == track.id ? "✓ " : "") + track.title) {
                    subtitles.selectPrimary(track)
                }
            }

            if subtitles.tracks.count > 1 {
                Menu("次字幕（双语）") {
                    Button("关闭次字幕") { subtitles.selectSecondary(nil) }
                    ForEach(subtitles.tracks) { track in
                        Button((subtitles.secondary?.id == track.id ? "✓ " : "") + track.title) {
                            subtitles.selectSecondary(track)
                        }
                    }
                }
            }

            Divider()
            // 字号 / 颜色 / 背景 / 位置 统一在「字幕样式（主/次）」面板里设置
            Button("字幕偏移 −0.5 秒（主+次 提前）") {
                subtitles.adjustBothOffsets(-0.5)
                store.notifyTransient("字幕偏移 主 " + String(format: "%+.1f", subtitles.primaryOffset)
                                      + "s / 次 " + String(format: "%+.1f", subtitles.secondaryStyle.offset) + "s")
            }
            Button("字幕偏移 +0.5 秒（主+次 延后）") {
                subtitles.adjustBothOffsets(0.5)
                store.notifyTransient("字幕偏移 主 " + String(format: "%+.1f", subtitles.primaryOffset)
                                      + "s / 次 " + String(format: "%+.1f", subtitles.secondaryStyle.offset) + "s")
            }
            if ttsMasterEnabled {
                Divider()
                Button {
                    ttsSession.toggle()
                    if !ttsSession { SubtitleSpeaker.shared.stopAll() }
                    DiagnosticsLog.write("[朗读] 临时开关=" + (ttsSession ? "开" : "关"))
                } label: {
                    Text(ttsSession ? "朗读字幕：开 ✓" : "朗读字幕：关")
                }
            }
            Divider()
            if asrFeatureEnabled {
                Button {
                    guard let video = store.currentVideo else { return }
                    let url = VideoLibrary.assetsDir.appendingPathComponent(video.fileName)
                    let language = UserDefaults.standard.string(forKey: "asr.language") ?? "zh-CN"
                    SubtitleGenStore.shared.start(video: video, localURL: url, language: language)
                } label: {
                    Text(subtitleGen.menuTitle)
                }
                .disabled(subtitleGen.isRunning || store.currentVideo == nil)
            }
            Menu("从待用字幕载入…") {
                let files = SubtitleFetcher.inboxFiles()
                if files.isEmpty {
                    Text("待用目录为空")
                } else {
                    ForEach(files, id: \.self) { file in
                        Button(file.lastPathComponent) {
                            _ = SubtitleCenter.shared.importFile(from: file)
                        }
                    }
                }
            }
            Button("字幕样式（主/次）…") { showSubtitleStyle = true }
            Divider()
            if translateFeatureEnabled {
                translationStatusItem
                Button("翻译当前字幕为中文") {
                translateCurrentSubtitle()
            }
                .disabled(subtitles.primaryCues.isEmpty || !TranslationSupport.isAvailable)
            }
            Button("加载字幕文件…") { showSubtitleImporter = true }
        } label: {
            Image(systemName: subtitles.isActive ? "captions.bubble.fill" : "captions.bubble")
                .font(.caption)
                .foregroundStyle(.white.opacity(subtitles.hasSubtitles ? 1 : 0.75))
                .frame(width: 28, height: 28)
        }
    }

    private func startPlayback() {
        UIApplication.shared.isIdleTimerDisabled = true
        initialBrightness = ScreenBrightness.current
        applyOrientationForCurrentVideo()

        SubtitleCenter.shared.prepare(for: store.currentVideo)
        SubtitleSpeaker.shared.onSpeakingChanged = { speaking in
            let duck = SubtitleSpeaker.duckEnabled ? Float(SubtitleSpeaker.duckLevel) : 1.0
            player.volume = speaking ? duck : 1.0
        }
        if subtitleObserver == nil {
            let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
            subtitleObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
                let seconds = time.seconds
                if seconds.isFinite { subtitleTime = seconds }
            }
        }

        if store.expectsPlaying, player.rate == 0 { player.play() }
        gestures.isPlaying = player.rate > 0
        gestures.pokeChrome()

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            let seconds = time.seconds
            guard seconds.isFinite else { return }
            if !isScrubbing { currentTime = seconds }
            if let total = player.currentItem?.duration.seconds, total.isFinite, total > 0 {
                duration = total
            }
            let playing = player.rate > 0
            if gestures.isPlaying != playing {
                gestures.isPlaying = playing
                if playing { gestures.scheduleAutoHide() }
            }
            if abs(seconds - lastSavedTime) >= 5 {
                lastSavedTime = seconds
                store.reportProgress(seconds)
            }
        }
    }
    /// 按视频画幅决定播放方向：
    /// 横视频 → 锁横屏（保持原有体验）；竖视频 → 锁竖屏；接近方形 → 跟随设备
    /// 设置里关闭「播放时自动旋转为横屏」后，一律跟随设备
    private func applyOrientationForCurrentVideo() {
        guard !orientationUnlocked else {
            OrientationLock.apply(.all)
            return
        }
        let autoLandscape = (UserDefaults.standard.object(forKey: PlayerView.autoLandscapeKey) as? Bool) ?? true
        guard autoLandscape else {
            OrientationLock.apply(.all)
            return
        }
        guard let item = player.currentItem else {
            OrientationLock.apply(.landscape)
            return
        }
        Task { @MainActor in
            let displaySize = await Self.videoDisplaySize(item: item)
            guard !orientationUnlocked else { return }
            guard displaySize.width > 1, displaySize.height > 1 else {
                DiagnosticsLog.write("[播放] 方向：尺寸未知，按横屏处理")
                OrientationLock.apply(.landscape)
                return
            }
            let ratio = displaySize.width / displaySize.height
            let mask: UIInterfaceOrientationMask
            let label: String
            if ratio >= 1.2 {
                mask = .landscape; label = "横视频 → 横屏"
            } else if ratio <= 1 / 1.2 {
                mask = .portrait; label = "竖视频 → 竖屏"
            } else {
                mask = .all; label = "近似方形 → 跟随设备"
            }
            let width = Int(displaySize.width)
            let height = Int(displaySize.height)
            let detail = "[播放] 方向：" + label + "（" + String(width) + "x" + String(height) + "）"
            DiagnosticsLog.write(detail)
            OrientationLock.apply(mask)
        }
    }

    /// 视频的显示尺寸（已叠加旋转信息；竖拍视频常见 1920x1080 + 90° 变换）
    private static func videoDisplaySize(item: AVPlayerItem) async -> CGSize {
        guard let tracks = try? await item.asset.loadTracks(withMediaType: .video),
              let track = tracks.first else { return .zero }
        guard let natural = try? await track.load(.naturalSize) else { return .zero }
        guard let transform = try? await track.load(.preferredTransform) else {
            return natural
        }
        let rotated = natural.applying(transform)
        return CGSize(width: abs(rotated.width), height: abs(rotated.height))
    }

    private func toggleOrientationUnlock() {
        orientationUnlocked.toggle()
        if orientationUnlocked {
            OrientationLock.apply(.all)
            DiagnosticsLog.write("[播放] 方向：已解锁，跟随设备旋转")
        } else {
            applyOrientationForCurrentVideo()
            DiagnosticsLog.write("[播放] 方向：已恢复自动锁定")
        }
    }

    private func stopPlayback() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let subtitleObserver {
            player.removeTimeObserver(subtitleObserver)
            self.subtitleObserver = nil
        }
        SubtitleSpeaker.shared.stopAll()
        let current = player.currentTime().seconds
        if current.isFinite { store.reportProgress(current) }

        if initialBrightness >= 0 {
            ScreenBrightness.set(initialBrightness)
            initialBrightness = -1
        }
        UIApplication.shared.isIdleTimerDisabled = false
        OrientationLock.apply(.all)
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

/// 系统 AirPlay 路由选择按钮（Apple TV / 支持 AirPlay 2 的电视）
struct AirPlayRouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .systemBlue
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 循环区间微调面板

private struct LoopRangeSheet: View {
    @ObservedObject var store: PlaybackStore
    let duration: Double
    @Environment(\.dismiss) private var dismiss

    private var rangeText: String {
        guard let start = store.loopStart, let end = store.loopEnd else { return "未设置" }
        return String(format: "%.1f 秒", max(0, end - start))
    }

    private var aBinding: Binding<Double>? {
        guard store.loopStart != nil else { return nil }
        return Binding(get: { store.loopStart ?? 0 }, set: { store.updateLoopStart($0) })
    }

    private var bBinding: Binding<Double>? {
        guard store.loopEnd != nil else { return nil }
        return Binding(get: { store.loopEnd ?? 0 }, set: { store.updateLoopEnd($0) })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    adjustRow(title: "起点 A", binding: aBinding, onAdjust: { store.adjustLoopStart(by: $0) })
                    Button("用当前时间设为 A") { store.setLoopStartToCurrent() }
                } header: {
                    Text("起点 A")
                } footer: {
                    Text("A 必须早于 B 至少 1 秒；调整后立即生效。")
                }

                Section {
                    adjustRow(title: "终点 B", binding: bBinding, onAdjust: { store.adjustLoopEnd(by: $0) })
                    Button("用当前时间设为 B") { store.setLoopEndToCurrent() }
                        .disabled(store.loopStart == nil)
                } header: {
                    Text("终点 B")
                }

                Section {
                    HStack {
                        Text("区间长度")
                        Spacer()
                        Text(rangeText)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("循环状态")
                        Spacer()
                        Text(store.isLooping ? "循环中" : "未开启")
                            .foregroundStyle(store.isLooping ? Color.accentColor : .secondary)
                    }
                }

                Section {
                    Button("清空区间", role: .destructive) {
                        store.clearLoopPoints()
                        dismiss()
                    }
                }
            }
            .navigationTitle("循环区间")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                let a = store.loopStart.map { String(format: "%.1f", $0) } ?? "nil"
                let b = store.loopEnd.map { String(format: "%.1f", $0) } ?? "nil"
                DiagnosticsLog.write("[循环] 面板打开 A=\(a)s B=\(b)s")
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    @ViewBuilder
    private func adjustRow(title: String,
                           binding: Binding<Double>?,
                           onAdjust: @escaping (Double) -> Void) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text(title)
                Spacer()
                if let binding {
                    TimeMaskField(value: binding,
                                  maxSeconds: max(1, duration))
                        .frame(width: 112, height: 34)
                } else {
                    Text("未设置")
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                ForEach([(-5.0, "-5s"), (-1.0, "-1s"), (1.0, "+1s"), (5.0, "+5s")], id: \.0) { item in
                    Button(item.1) { onAdjust(item.0) }
                        .buttonStyle(.bordered)
                        .frame(minWidth: 54, minHeight: 40)
                        .disabled(binding == nil)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 分片剪辑面板
// MARK: - 自定义睡眠定时

private struct CustomSleepSheet: View {
    let onStart: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = "30"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("分钟（1–300）", text: $text)
                        .keyboardType(.numberPad)
                } footer: {
                    Text("倒计时结束会先淡出音量再暂停，不会突然黑屏。")
                }
                Section {
                    Button("开始倒计时") {
                        let minutes = Int(text.trimmingCharacters(in: .whitespaces)) ?? 30
                        onStart(min(300, max(1, minutes)))
                        dismiss()
                    }
                }
            }
            .navigationTitle("自定义定时")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.height(240)])
    }
}
