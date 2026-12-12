import SwiftUI
import PhotosUI

/// 修改追更封面：粘贴图片地址下载，或从相册选
struct CoverEditSheet: View {
    let item: FollowItem
    @ObservedObject private var store = FollowStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var pickerItem: PhotosPickerItem?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("图片地址（https://…）", text: $urlText, axis: .vertical)
                        .lineLimit(2...3)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("从地址下载") { downloadFromURL() }
                        .disabled(busy || urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: {
                    Text("在线地址")
                }

                Section {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label("从相册选择", systemImage: "photo.on.rectangle")
                    }
                } footer: {
                    Text("图片会缩放到宽度 300 像素后保存在本地（约 30–60KB）。")
                }

                Section {
                    Button("移除封面", role: .destructive) {
                        store.update(id: item.id) {
                            $0.coverFile = nil
                            $0.coverURL = nil
                        }
                        FollowCoverStore.remove(file: item.coverFile)
                        dismiss()
                    }
                    .disabled(item.coverFile == nil && item.coverURL == nil)
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if busy {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("处理中…")
                                .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("更换封面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onChange(of: pickerItem) { newValue in
                guard let newValue else { return }
                Task { await importFromPhotos(newValue) }
            }
        }
        .presentationDetents([.medium])
    }

    private func downloadFromURL() {
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        busy = true
        message = nil
        Task {
            let file = await FollowCoverStore.fetchAndStore(url: text,
                                                           referer: item.pageURL,
                                                           userAgent: item.userAgent,
                                                           cookies: item.cookies,
                                                           id: item.id)
            await MainActor.run {
                busy = false
                if let file {
                    store.update(id: item.id) {
                        $0.coverFile = file
                        $0.coverURL = text
                    }
                    dismiss()
                } else {
                    message = "下载失败：地址无效、被防盗链拒绝或不是图片"
                }
            }
        }
    }

    private func importFromPhotos(_ picker: PhotosPickerItem) async {
        busy = true
        message = nil
        defer { Task { @MainActor in busy = false } }
        guard let data = try? await picker.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            await MainActor.run { message = "读取相册图片失败" }
            return
        }
        await MainActor.run {
            if let file = FollowCoverStore.save(image: image, id: item.id) {
                store.update(id: item.id) { $0.coverFile = file }
                dismiss()
            } else {
                message = "保存失败"
            }
        }
    }
}
