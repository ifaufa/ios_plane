import Foundation
import UIKit

/// 追更封面：下载、缩放、缓存到 Documents/FollowCovers
enum FollowCoverStore {
    static func directory() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("FollowCovers", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func localURL(file: String?) -> URL? {
        guard let file, !file.isEmpty else { return nil }
        let url = directory().appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    static func save(data: Data, id: UUID) -> String? {
        guard let image = UIImage(data: data) else { return nil }
        return save(image: image, id: id)
    }

    @discardableResult
    static func save(image: UIImage, id: UUID) -> String? {
        guard let data = downscale(image) else { return nil }
        let name = id.uuidString + ".jpg"
        let url = directory().appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            DiagnosticsLog.write("[追更] 封面已保存 " + String(data.count / 1024) + "KB")
            return name
        } catch {
            DiagnosticsLog.write("[追更] 封面保存失败：" + error.localizedDescription)
            return nil
        }
    }

    static func fetchAndStore(url text: String,
                              referer: String?,
                              userAgent: String?,
                              cookies: [String: String]?,
                              id: UUID) async -> String? {
        guard let url = URL(string: text) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        if let referer, let refererURL = URL(string: referer) {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let userAgent, !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let cookies, !cookies.isEmpty {
            request.setValue(cookies.map { $0.key + "=" + $0.value }.joined(separator: "; "),
                             forHTTPHeaderField: "Cookie")
        }
        if let name = await attempt(request: request, id: id) { return name }

        // 兜底 1：换站点根 Referer
        if let url = URL(string: text), let scheme = url.scheme, let host = url.host {
            var retry = request
            retry.setValue(scheme + "://" + host + "/", forHTTPHeaderField: "Referer")
            if let name = await attempt(request: retry, id: id) { return name }
            // 兜底 2：不带 Referer
            var last = request
            last.setValue(nil, forHTTPHeaderField: "Referer")
            if let name = await attempt(request: last, id: id) { return name }
        }
        return nil
    }

    private static func attempt(request: URLRequest, id: UUID) async -> String? {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                DiagnosticsLog.write("[追更] 封面下载失败（" + String(http.statusCode) + "）"
                                     + " referer=" + (request.value(forHTTPHeaderField: "Referer") ?? "-"))
                return nil
            }
            if data.count < 512 {
                DiagnosticsLog.write("[追更] 封面下载失败：CDN 返回空包（200/"
                                     + String(data.count) + " 字节，需浏览器上下文）")
                return nil
            }
            guard let image = UIImage(data: data) else {
                DiagnosticsLog.write("[追更] 封面不是有效图片")
                return nil
            }
            return save(image: image, id: id)
        } catch {
            DiagnosticsLog.write("[追更] 封面下载异常：" + error.localizedDescription)
            return nil
        }
    }

    static func remove(file: String?) {
        guard let file, !file.isEmpty else { return }
        try? FileManager.default.removeItem(at: directory().appendingPathComponent(file))
    }

    /// 等比缩放到宽 ≤ 300，JPEG 0.8
    private static func downscale(_ image: UIImage, maxWidth: CGFloat = 300) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxWidth / size.width)
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.8)
    }
}
