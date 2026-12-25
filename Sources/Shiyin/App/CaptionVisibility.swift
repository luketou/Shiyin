import AppKit

/// 有沒有人看得到還會變的字（design §145.5）：都看不到時不用一直更新，省電。
/// 只排除確定沒有字的（選單列的圖示、收起來的錄音島），其他看得到的視窗都算，寧可多更新
@MainActor
enum CaptionVisibility {
    static var isShown: Bool {
        NSApp.windows.contains { window in
            guard window.isVisible, window.occlusionState.contains(.visible) else { return false }
            if window is IslandPanel { return RecordingIsland.shared.state.hover }
            return !window.className.contains("StatusBar")
        }
    }
}
