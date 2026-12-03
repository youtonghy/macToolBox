import Foundation

/// User-facing description of a screenshot failure reported by
/// `ScreenshotCoordinator`. Returns nil for errors the user does not need to
/// be told about (in-session selection mistakes).
struct ScreenshotFailureMessage: Equatable {
    var title: String
    var message: String
    var offersPermissionSettings: Bool

    static func make(for error: ScreenshotCoordinatorError) -> ScreenshotFailureMessage? {
        switch error {
        case .selection:
            return nil
        case .permissionDenied:
            return ScreenshotFailureMessage(
                title: L10n.string("无法截图"),
                message: L10n.string("ToolBox 没有屏幕录制权限。请在系统设置中允许 ToolBox 录制屏幕，然后重试。"),
                offersPermissionSettings: true
            )
        case .capture(.frozenFrameBudgetExceeded):
            return ScreenshotFailureMessage(
                title: L10n.string("无法截图"),
                message: L10n.string("已连接显示器的总分辨率过高，无法冻结截图画面。"),
                offersPermissionSettings: false
            )
        case .capture(.displayTopologyChanged):
            return ScreenshotFailureMessage(
                title: L10n.string("无法截图"),
                message: L10n.string("截图时显示器布局发生了变化，请重试。"),
                offersPermissionSettings: false
            )
        case .capture, .overlay, .composition:
            return ScreenshotFailureMessage(
                title: L10n.string("无法截图"),
                message: L10n.string("截图失败，请重试。"),
                offersPermissionSettings: false
            )
        case .longCaptureFailed:
            return ScreenshotFailureMessage(
                title: L10n.string("滚动截图失败"),
                message: L10n.string("请确认所选区域完全位于同一个窗口内，且该窗口保持在前台，然后重试。"),
                offersPermissionSettings: false
            )
        }
    }
}
