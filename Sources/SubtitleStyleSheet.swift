import SwiftUI

/// 主/次字幕样式分别设置
struct SubtitleStyleSheet: View {
    @ObservedObject var subtitles: SubtitleCenter
    @Environment(\.dismiss) private var dismiss
    @State private var editingSecondary = false

    private var previewPrimary: String { "主字幕示例 Primary line" }
    private var previewSecondary: String { "次字幕示例 Secondary line" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("作用对象", selection: $editingSecondary) {
                        Text("主字幕").tag(false)
                        Text("次字幕").tag(true)
                    }
                    .pickerStyle(.segmented)
                }

                Section("时间偏移") {
                    HStack {
                        Text(editingSecondary ? "次字幕当前" : "主字幕当前")
                        Spacer()
                        Text(String(format: "%+.1fs", currentOffset))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Button("提前 0.5 秒") {
                        setOffset(currentOffset - 0.5)
                    }
                    .buttonStyle(.borderless)
                    Button("延后 0.5 秒") {
                        setOffset(currentOffset + 0.5)
                    }
                    .buttonStyle(.borderless)
                    Button("归零") {
                        setOffset(0)
                    }
                    .buttonStyle(.borderless)
                }

                Section("字号") {
                    Picker("字号", selection: fontSizeBinding) {
                        Text("小").tag(0)
                        Text("中").tag(1)
                        Text("大").tag(2)
                    }
                    .pickerStyle(.segmented)
                }

                Section("颜色") {
                    Picker("颜色", selection: colorBinding) {
                        Text("白").tag(0)
                        Text("黄").tag(1)
                        Text("青").tag(2)
                        Text("绿").tag(3)
                        Text("粉").tag(4)
                    }
                    .pickerStyle(.segmented)
                }

                Section("背景") {
                    Picker("背景", selection: backgroundBinding) {
                        Text("无").tag(0)
                        Text("半透明").tag(1)
                        Text("深底").tag(2)
                    }
                    .pickerStyle(.segmented)
                }

                Section("位置") {
                    Picker("位置", selection: positionBinding) {
                        Text("底部").tag(0)
                        Text("居中").tag(1)
                    }
                    .pickerStyle(.segmented)
                }

                Section("预览") {
                    VStack(spacing: 6) {
                        line(previewPrimary, secondary: false)
                        line(previewSecondary, secondary: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                }

                Section {
                    Button("复制主字幕样式 → 次字幕") {
                        subtitles.secondaryStyle.colorIndex = subtitles.colorIndex
                        subtitles.secondaryStyle.backgroundIndex = subtitles.backgroundIndex
                        subtitles.secondaryStyle.fontSizeIndex = subtitles.fontSizeIndex
                        subtitles.secondaryStyle.positionIndex = subtitles.positionIndex
                        subtitles.secondaryStyle.offset = subtitles.primaryOffset
                        subtitles.persistSecondaryStyle()
                    }
                } footer: {
                    Text("正值 = 字幕延后，负值 = 字幕提前（范围 ±30 秒）。样式为全局设置；主次同位置时自动上下堆叠（主在上、次在下）。")
                }
            }
            .navigationTitle("字幕样式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onDisappear { subtitles.persistSecondaryStyle() }
        }
    }

    // MARK: - 绑定

    private var currentOffset: Double {
        editingSecondary ? subtitles.secondaryStyle.offset : subtitles.primaryOffset
    }

    private func adjustOffset(_ delta: Double) {
        setOffset(max(-30, min(30, currentOffset + delta)))
    }

    private func setOffset(_ value: Double) {
        if editingSecondary {
            subtitles.setSecondaryOffset(value)
        } else {
            subtitles.setPrimaryOffset(value)
        }
    }

    private func adjustBoth(_ delta: Double) {
        subtitles.adjustBothOffsets(delta)
    }

    private var fontSizeBinding: Binding<Int> {
        Binding(get: { editingSecondary ? subtitles.secondaryStyle.fontSizeIndex : subtitles.fontSizeIndex },
                set: { value in
                    if editingSecondary { subtitles.secondaryStyle.fontSizeIndex = value }
                    else { subtitles.fontSizeIndex = value; subtitles.persistStyle() }
                    subtitles.persistSecondaryStyle()
                })
    }

    private var colorBinding: Binding<Int> {
        Binding(get: { editingSecondary ? subtitles.secondaryStyle.colorIndex : subtitles.colorIndex },
                set: { value in
                    if editingSecondary { subtitles.secondaryStyle.colorIndex = value }
                    else { subtitles.colorIndex = value; subtitles.persistStyle() }
                    subtitles.persistSecondaryStyle()
                })
    }

    private var backgroundBinding: Binding<Int> {
        Binding(get: { editingSecondary ? subtitles.secondaryStyle.backgroundIndex : subtitles.backgroundIndex },
                set: { value in
                    if editingSecondary { subtitles.secondaryStyle.backgroundIndex = value }
                    else { subtitles.backgroundIndex = value; subtitles.persistStyle() }
                    subtitles.persistSecondaryStyle()
                })
    }

    private var positionBinding: Binding<Int> {
        Binding(get: { editingSecondary ? subtitles.secondaryStyle.positionIndex : subtitles.positionIndex },
                set: { value in
                    if editingSecondary { subtitles.secondaryStyle.positionIndex = value }
                    else { subtitles.positionIndex = value; subtitles.persistStyle() }
                    subtitles.persistSecondaryStyle()
                })
    }

    // MARK: - 预览行

    @ViewBuilder
    private func line(_ text: String, secondary: Bool) -> some View {
        let colorIndex = secondary ? subtitles.secondaryStyle.colorIndex : subtitles.colorIndex
        let fontSizeIndex = secondary ? subtitles.secondaryStyle.fontSizeIndex : subtitles.fontSizeIndex
        let background = secondary ? subtitles.secondaryStyle.backgroundIndex : subtitles.backgroundIndex
        Text(text)
            .font(.system(size: SubtitleCenter.fontSize(for: fontSizeIndex), weight: .semibold))
            .foregroundStyle(SubtitleCenter.color(for: colorIndex))
            .padding(.horizontal, 8)
            .padding(.vertical, background == 0 ? 0 : 3)
            .background(background == 0 ? Color.clear : (background == 2 ? Color.black.opacity(0.7) : Color.black.opacity(0.35)),
                        in: RoundedRectangle(cornerRadius: 4))
    }
}
