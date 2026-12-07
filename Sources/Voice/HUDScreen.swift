import AppKit

/// Which screen the recording pill and learn pop-up appear on.
///
/// Dictated text lands in the focused app's window, so follow that window's
/// screen (`NSScreen.main`) rather than wherever the mouse happens to rest on
/// a multi-display setup. The mouse screen is only the fallback.
enum HUDScreen {
    static func pick<S>(focused: S?, underMouse: S?) -> S? {
        focused ?? underMouse
    }

    static func current() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        let underMouse = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        return pick(focused: NSScreen.main, underMouse: underMouse)
    }
}
