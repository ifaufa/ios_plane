import Foundation

/// 本地网络相关的错误识别、提示与诊断日志
enum LocalNetworkDiagnostics {
    private static let lastPrivateURLKey = "lan.lastProbeURL"

    /// 识别局域网/本机私有地址（用于本地网络权限提示）
    static func isPrivateHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host = String(host.dropLast())
        }
        guard !host.isEmpty else { return false }
        if host == "localhost" || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        let a = parts[0]
        let b = parts[1]
        if a == 10 { return true }
        if a == 127 { return true }
        if a == 192 && b == 168 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 169 && b == 254 { return true }
        return false
    }

    static func isPrivateURL(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        return isPrivateHost(host)
    }

    static func recordLastPrivateURL(_ url: URL) {
        guard isPrivateURL(url) else { return }
        UserDefaults.standard.set(url.absoluteString, forKey: lastPrivateURLKey)
    }

    static var lastPrivateURLString: String? {
        UserDefaults.standard.string(forKey: lastPrivateURLKey)
    }

    static var lastPrivateURL: URL? {
        lastPrivateURLString.flatMap { URL(string: $0) }
    }

    static func clearLastPrivateURL() {
        UserDefaults.standard.removeObject(forKey: lastPrivateURLKey)
    }

    static func httpStatusMessage(_ code: Int) -> String {
        switch code {
        case 401:
            return "HTTP 401（需要登录或凭证）"
        case 403:
            return "HTTP 403（可能需要 Cookie/Referer/UA）"
        default:
            return "HTTP \(code)"
        }
    }

    static func userMessage(for error: Error, url: URL) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet:
                if isPrivateURL(url) {
                    return "无法访问局域网地址：请检查「设置 → 隐私与安全性 → 本地网络」是否允许 PlaneM3U8，并确认 Wi-Fi 网段或 VPN/代理设置"
                }
                return "网络不可用（请检查网络连接或 VPN/代理）"
            case NSURLErrorCannotFindHost:
                return "无法解析服务器域名（请检查网址或 DNS）"
            case NSURLErrorCannotConnectToHost:
                return "无法连接服务器（请检查端口、设备是否在线或防火墙）"
            case NSURLErrorTimedOut:
                return "连接超时（请检查网络或服务器响应）"
            case NSURLErrorNetworkConnectionLost:
                return "网络连接中断（请检查网络或服务器限制）"
            case -1200, -1201, -1202, -1203, -1204, -1205, -1206:
                return "HTTPS 证书校验失败（请检查网址或代理）"
            default:
                break
            }
        }
        return error.localizedDescription
    }

    static func logFailure(url: URL, error: Error, context: String = "") {
        let ns = error as NSError
        let host = url.host ?? "-"
        let privateHost = isPrivateURL(url)
        let extra = context.isEmpty ? "" : " " + context
        DiagnosticsLog.write("[网络] 请求失败 host=\(host) private=\(privateHost) domain=\(ns.domain) code=\(ns.code)\(extra)")
    }

    static func logFailure(url: URL, statusCode: Int, context: String = "") {
        let host = url.host ?? "-"
        let privateHost = isPrivateURL(url)
        let extra = context.isEmpty ? "" : " " + context
        DiagnosticsLog.write("[网络] HTTP失败 host=\(host) private=\(privateHost) status=\(statusCode)\(extra)")
    }
}
