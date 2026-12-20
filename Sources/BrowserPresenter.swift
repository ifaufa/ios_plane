import SwiftUI
import Combine

/// 全局浏览器入口路由：所有页面通过这里请求打开内置浏览器，
/// 由顶层 ContentView 的单一浏览器层呈现（不各自再挂 sheet/fullScreenCover）。
@MainActor
final class BrowserPresenter: ObservableObject {
    static let shared = BrowserPresenter()

    struct Request: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        let backfillItemID: UUID?
        let backfillEpisode: Int?
    }

    @Published var request: Request?

    private init() {}

    func open(url: URL, backfillItemID: UUID? = nil, backfillEpisode: Int? = nil) {
        request = Request(url: url, backfillItemID: backfillItemID, backfillEpisode: backfillEpisode)
    }

    func consume(_ id: UUID) {
        if request?.id == id { request = nil }
    }
}
