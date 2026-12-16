import SwiftUI

/// 根视图统一处理全屏请求：
/// 1) 先关闭可能挡在前面的弹层/页签（sheet 未关闭时 fullScreenCover 无法呈现）
/// 2) 延迟 0.45s 后再进入全屏
/// 3) 若全屏未真实出现，回退为悬浮小窗（避免"只有声音没有界面"）
struct FullscreenPresenterModifier: ViewModifier {
    @ObservedObject var playback: PlaybackStore
    let dismissModals: () -> Void

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $playback.isFullscreen) {
                PlayerView(store: playback)
                    .onAppear {
                        playback.fullscreenDidAppear = true
                        DiagnosticsLog.write("[播放] 全屏播放器已呈现")
                    }
            }
            .onChange(of: playback.pendingFullscreen) { want in
                handlePending(want)
            }
    }

    private func handlePending(_ want: Bool) {
        guard want else { return }
        DiagnosticsLog.write("[播放] 请求全屏：先关闭弹层，0.45s 后进入全屏")
        dismissModals()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            playback.pendingFullscreen = false
            playback.fullscreenDidAppear = false
            playback.enterFullscreen()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if playback.isFullscreen, !playback.fullscreenDidAppear {
                    playback.isFullscreen = false
                    DiagnosticsLog.write("[播放] 全屏未能呈现，回退为悬浮小窗")
                }
            }
        }
    }
}
