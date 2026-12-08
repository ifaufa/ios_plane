import SwiftUI

/// 编辑"当前这一句"字幕：文本、时间轴、合并/拆分/删除/新增
struct SubtitleEditSheet: View {
    @ObservedObject var center: SubtitleCenter
    let isSecondary: Bool
    let onFinish: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int
    @State private var text: String
    @State private var start: Double
    @State private var end: Double
    @State private var dirty = false
    @FocusState private var focused: Bool

    init(center: SubtitleCenter, index: Int, isSecondary: Bool, onFinish: @escaping (Bool) -> Void) {
        self.center = center
        self.isSecondary = isSecondary
        self.onFinish = onFinish
        _index = State(initialValue: index)
        let track = isSecondary ? center.secondary : center.primary
        let cue = (track?.cues.indices.contains(index) == true) ? track!.cues[index] : nil
        _text = State(initialValue: cue?.text ?? "")
        _start = State(initialValue: cue?.start ?? 0)
        _end = State(initialValue: cue?.end ?? 1)
    }

    private var track: SubtitleTrack? { isSecondary ? center.secondary : center.primary }
    private var total: Int { track?.cues.count ?? 0 }
    private var currentCue: SubtitleCue? {
        guard let track, track.cues.indices.contains(index) else { return nil }
        return track.cues[index]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("第 \(index + 1)/\(total) 句")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $text)
                        .frame(minHeight: 90)
                        .focused($focused)
                        .onChange(of: text) { _ in dirty = true }
                } header: {
                    Text(isSecondary ? "编辑次字幕" : "编辑主字幕")
                }

                Section {
                    timeRow(title: "起点", value: start) { start = clamp(start + $0) }
                    timeRow(title: "终点", value: end) { end = clamp(end + $0) }
                    HStack {
                        Text("时长")
                        Spacer()
                        Text(String(format: "%.1f 秒", max(0, end - start)))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } header: {
                    Text("时间轴")
                } footer: {
                    Text("调整后保存会同时写入文件；终点不会超过下一句的起点。")
                }

                Section {
                    Button("与下一句合并") { mergeNext() }
                        .disabled(index + 1 >= total)
                    Button("按中点拆分") { split() }
                    Button("在这句后新增一句") { insertAfter() }
                    Button("删除这一句", role: .destructive) { deleteCurrent() }
                        .disabled(total <= 1)
                } header: {
                    Text("结构")
                }

                Section {
                    HStack {
                        Button("← 上一句") { move(-1) }
                            .disabled(index <= 0)
                        Spacer()
                        Button("下一句 →") { move(1) }
                            .disabled(index >= total - 1)
                    }
                }

                Section {
                    Button("保存并继续播放") {
                        save()
                        onFinish(true)
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("还原这一句") { reload() }
                        .foregroundStyle(.orange)
                }
            }
            .navigationTitle("编辑字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onFinish(false); dismiss() }
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 行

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

    // MARK: - 操作

    private func clamp(_ value: Double) -> Double { max(0, value) }

    private func reload() {
        guard let cue = currentCue else { return }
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
            focused = true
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
