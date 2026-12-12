import Foundation
import UIKit

/// 列表页抓到的封面暂存池：按剧名 / 剧集页地址匹配
/// （blob 封面只能在列表页读取，所以先在列表页抓下来，添加追更时再用）
@MainActor
final class FollowCoverPool {
    static let shared = FollowCoverPool()

    struct Entry: Codable {
        var key: String          // 归一化剧名
        var href: String         // 剧集页地址（可为空）
        var file: String         // Documents/FollowCoverPool/<file>
        var addedAt: Date
    }

    private var entries: [Entry] = []
    private let indexName = "FollowCoverPool/index.json"

    private init() { load() }

    // MARK: - 写入

    /// 保存一张（dataURL 形式），返回是否成功
    @discardableResult
    func add(title: String, href: String, dataURL: String) -> Bool {
        guard let comma = dataURL.firstIndex(of: ",") else { return false }
        let base64 = String(dataURL[dataURL.index(after: comma)...])
        guard let data = Data(base64Encoded: base64), data.count > 512,
              let image = UIImage(data: data) else { return false }

        guard let file = saveImage(image) else { return false }
        let key = Self.normalize(title)
        entries.removeAll { $0.key == key && $0.href == href }
        entries.append(Entry(key: key, href: href, file: file, addedAt: Date()))
        persist()
        DiagnosticsLog.write("[封面池] 存入 " + (title.isEmpty ? href : title)
                             + "（" + String(data.count / 1024) + "KB）")
        return true
    }

    // MARK: - 读取

    /// 添加追更时调用：命中则复制成该订阅的封面文件，返回文件名
    func take(title: String, pageURL: String, id: UUID) -> String? {
        prune()
        let key = Self.normalize(title)
        let itemPath = Self.pathComponent(pageURL)

        let hit = entries.last { $0.key == key }
            ?? entries.last { !$0.href.isEmpty && $0.href.contains(itemPath) }
        guard let entry = hit else { return nil }
        guard let sourceURL = Self.poolURL(entry.file),
              let image = UIImage(contentsOfFile: sourceURL.path) else { return nil }
        guard let file = FollowCoverStore.save(image: image, id: id) else { return nil }
        DiagnosticsLog.write("[封面池] 命中并写入订阅封面 " + entry.key)
        return file
    }

    func count() -> Int { entries.count }

    // MARK: - 清理

    /// 超过 7 天自动清理
    func prune(maxAge: TimeInterval = 7 * 24 * 3600) {
        let deadline = Date().addingTimeInterval(-maxAge)
        let stale = entries.filter { $0.addedAt < deadline }
        guard !stale.isEmpty else { return }
        for entry in stale {
            if let url = Self.poolURL(entry.file) { try? FileManager.default.removeItem(at: url) }
        }
        entries.removeAll { $0.addedAt < deadline }
        persist()
        DiagnosticsLog.write("[封面池] 清理过期 " + String(stale.count) + " 张")
    }

    // MARK: - 存储

    private static func poolDir() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("FollowCoverPool", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static func poolURL(_ file: String) -> URL? {
        let url = poolDir().appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func saveImage(_ image: UIImage) -> String? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, 300 / size.width)
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        guard let data = resized.jpegData(compressionQuality: 0.8) else { return nil }
        let name = UUID().uuidString + ".jpg"
        let url = Self.poolDir().appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        let url = Self.poolDir().appendingPathComponent("index.json")
        try? data.write(to: url, options: .atomic)
    }

    private func load() {
        let url = Self.poolDir().appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = (try? decoder.decode([Entry].self, from: data)) ?? []
    }

    // MARK: - 匹配键

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
            .replacingOccurrences(of: "《", with: "")
            .replacingOccurrences(of: "》", with: "")
    }

    /// 从剧集页地址里取一段可匹配的路径（如 /video/15341/）
    private static func pathComponent(_ pageURL: String) -> String {
        guard let url = URL(string: pageURL) else { return pageURL }
        var path = url.path
        if path.hasSuffix("/") { path.removeLast() }
        let parts = path.split(separator: "/")
        if parts.count >= 2 {
            return "/" + parts.suffix(2).joined(separator: "/") + "/"
        }
        return path
    }
}
