import SwiftUI

/// 编辑"当前这一句"字幕：支持上一句/下一句、保存并继续播放
struct SubtitleEditSheet: View {
    @ObservedObject var center: SubtitleCenter
    let isSecondary: Bool
    let onFinish: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int
    @State private var text: String
    @State private var dirty = false
    @FocusState private var focused: Bool

    init(center: SubtitleCenter, index: Int, isSecondary: Bool, onFinish: @escaping (Bool) -> Void) {
        self.center = center
        self.isSecondary = isSecondary
        self.onFinish = onFinish
        _index = State(initialValue: index)
        let track = isSecondary ? center.secondary : center.primary
        let cue = track?.cues.indices.contains(index) == true ? track!.cues[index] : nil
        _text = State(initialValue: cue?.text ?? "")
    }

    private var track: SubtitleTrack? {
        isSecondary ? center.secondary : center.primary
    }

    private var total: Int { track?.cues.count ?? 0 }

    private var currentCue: SubtitleCue? {
        guard let track, track.cues.indices.contains(index) else { return nil }
        return track.cues[index]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let cue = currentCue {
                        Text(stamp(cue.start) + " – " + stamp(cue.end)
                             + "　第 " + String(index + 1) + "/" + String(total) + " 句")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    TextEditor(text: $text)
                        .frame(minHeight: 96)
                        .focused($focused)
                        .onChange(of: text) { _ in dirty = true }
                } header: {
                    Text(isSecondary ? "编辑次字幕" : "编辑主字幕")
                }

                Section {
                    HStack {
                        Button("← 上一句") { move(-1) }
                            .disabled(index <= 0)
                        Spacer()
                        Button("下一句 →") { move(1) }
                            .disabled(index >= total - 1)
                    }
                } footer: {
                    Text("切换句子会先保存当前修改。保存后文件会立即更新，并标记为手工编辑（自动生成/翻译不会再覆盖它）。")
                }

                Section {
                    Button("保存并继续播放") {
                        save()
                        onFinish(true)
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("还原这一句") {
                        if let cue = currentCue {
                            text = cue.text
                        }
                        dirty = false
                    }
                    .foregroundStyle(.orange)
                }
            }
            .navigationTitle("编辑字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        onFinish(false)
                        dismiss()
                    }
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func move(_ delta: Int) {
        let next = index + delta
        guard next >= 0, next < total else { return }
        if dirty { _ = center.updateCue(text: text, index: index, isSecondary: isSecondary) }
        index = next
        text = track?.cues[next].text ?? ""
        dirty = false
    }

    private func save() {
        _ = center.updateCue(text: text, index: index, isSecondary: isSecondary)
        SubtitleSpeaker.shared.resetDedup()
        dirty = false
    }

    private func stamp(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
