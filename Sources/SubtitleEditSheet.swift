import SwiftUI
import UIKit

/// 编辑"当前这一句"字幕：主/次切换、文本、时间轴、合并/拆分/删除/新增
struct SubtitleEditSheet: View {
    @ObservedObject var center: SubtitleCenter
    let playheadTime: Double
    let onFinish: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isSecondary: Bool
    @State private var index: Int
    @State private var text: String
    @State private var start: Double
    @State private var end: Double
    @State private var dirty = false

    init(center: SubtitleCenter,
         index: Int,
         isSecondary: Bool,
         playheadTime: Double,
         onFinish: @escaping (Bool) -> Void) {
        self.center = center
        self.playheadTime = playheadTime
        self.onFinish = onFinish
        _isSecondary = State(initialValue: isSecondary)
        _index = State(initialValue: index)
        let track = isSecondary ? center.secondary : center.primary
        let cue = (track?.cues.indices.contains(index) == true) ? track!.cues[index] : nil
        _text = State(initialValue: cue?.text ?? "")
        _start = State(initialValue: cue?.start ?? 0)
        _end = State(initialValue: cue?.end ?? 1)
    }

    private var track: SubtitleTrack? { isSecondary ? center.secondary : center.primary }
    private var total: Int { track?.cues.count ?? 0 }
    private var canSwitchToPrimary: Bool { center.primary != nil }
    private var canSwitchToSecondary: Bool { center.secondary != nil }
    private var currentCue: SubtitleCue? {
        guard let track, track.cues.indices.contains(index) else { return nil }
        return track.cues[index]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    card {
                        Picker("作用对象", selection: $isSecondary) {
                            Text("主字幕").tag(false)
                            Text("次字幕").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: isSecondary) { value in
                            switchRole(to: value)
                        }
                    }

                    card(title: isSecondary ? "编辑次字幕" : "编辑主字幕") {
                        Text("第 \(index + 1)/\(total) 句")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $text)
                            .frame(minHeight: 90)
                            .padding(6)
                            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
                            .onChange(of: text) { _ in dirty = true }
                    }

                    card(footer: "切换句子会先保存当前修改，下方文本与时间会同步刷新。") {
                        HStack {
                            Button("← 上一句") { move(-1) }
                                .buttonStyle(.bordered)
                                .disabled(index <= 0)
                            Spacer()
                            Button("下一句 →") { move(1) }
                                .buttonStyle(.bordered)
                                .disabled(index >= total - 1)
                        }
                    }

                    card(title: "时间轴", footer: "保存时一并写入文件；终点不会超过下一句起点。") {
                        timeRow(title: "起点", value: start) { start = max(0, start + $0) }
                        timeRow(title: "终点", value: end) { end = max(0, end + $0) }
                        HStack {
                            Text("时长")
                            Spacer()
                            Text(String(format: "%.1f 秒", max(0, end - start)))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }

                    card(title: "结构") {
                        VStack(alignment: .leading, spacing: 0) {
                            actionRow("与下一句合并", disabled: index + 1 >= total) { mergeNext() }
                            Divider()
                            actionRow("按中点拆分") { split() }
                            Divider()
                            actionRow("在这句后新增一句") { insertAfter() }
                            Divider()
                            actionRow("删除这一句", destructive: true, disabled: total <= 1) { deleteCurrent() }
                        }
                    }

                    card {
                        Button {
                            save()
                            onFinish(true)
                            dismiss()
                        } label: {
                            Text("保存并继续播放")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("还原这一句") { reload() }
                            .buttonStyle(.plain)
                            .foregroundStyle(.orange)
                            .padding(.top, 4)
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("编辑字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onFinish(false); dismiss() }
                }
            }
            .onAppear {
                if currentCue == nil { relocate() }
            }
        }
        .presentationDetents([.large])
    }

    // MARK: - 卡片布局

    @ViewBuilder
    private func card<Content: View>(title: String? = nil,
                                     footer: String? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func actionRow(_ title: String,
                            destructive: Bool = false,
                            disabled: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? Color.secondary : (destructive ? Color.red : Color.accentColor))
        .disabled(disabled)
        .padding(.vertical, 8)
    }

    private func timeRow(title: String, value: Double, adjust: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.1f s", value))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button("−0.5") { adjust(-0.5) }
                Button("−0.1") { adjust(-0.1) }
                Button("+0.1") { adjust(0.1) }
                Button("+0.5") { adjust(0.5) }
            }
            .buttonStyle(.bordered)
            .font(.caption)
        }
    }

    // MARK: - 行为

    private func switchRole(to secondary: Bool) {
        if dirty { save() }
        isSecondary = secondary
        relocate()
    }

    /// 按当前播放位置在目标轨上重新定位
    private func relocate() {
        if let hit = center.cueIndex(at: playheadTime, isSecondary: isSecondary) {
            index = hit
        } else {
            index = min(max(0, index), max(0, total - 1))
        }
        reload()
        DiagnosticsLog.write("[字幕] 编辑目标 时间=" + String(format: "%.1f", playheadTime)
                             + "s 第=" + String(index + 1) + " 句 轨=" + (isSecondary ? "次" : "主"))
    }

    private func reload() {
        guard let cue = currentCue else {
            text = ""
            start = 0
            end = 1
            dirty = false
            return
        }
        text = cue.text
        start = cue.start
        end = cue.end
        dirty = false
    }

    private func save() {
        _ = center.updateCue(text: text, index: index, isSecondary: isSecondary)
        _ = center.updateCueTiming(index: index, start: start, end: end, isSecondary: isSecondary)
        SubtitleSpeaker.shared.resetDedup()
        dirty = false
    }

    private func move(_ delta: Int) {
        let next = index + delta
        guard next >= 0, next < total else { return }
        if dirty { save() }
        index = next
        reload()
    }

    private func mergeNext() {
        if dirty { save() }
        _ = center.mergeWithNext(index: index, isSecondary: isSecondary)
        reload()
    }

    private func split() {
        if dirty { save() }
        _ = center.splitCue(index: index, isSecondary: isSecondary)
        reload()
    }

    private func insertAfter() {
        if dirty { save() }
        _ = center.insertCueAfter(index: index, isSecondary: isSecondary)
        let next = index + 1
        if next < total {
            index = next
            reload()
        }
    }

    private func deleteCurrent() {
        _ = center.deleteCue(index: index, isSecondary: isSecondary)
        if total == 0 {
            onFinish(false)
            dismiss()
            return
        }
        index = min(index, total - 1)
        reload()
    }
}
