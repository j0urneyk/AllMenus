import Cocoa

/// The notch as the opening trigger. The agent watches the pointer there (Agent/main.c); this is where the notch is.
enum NotchTrigger {
    /// The notch of a given screen, in AppKit global coordinates.
    static func notchRect(on s: NSScreen) -> NSRect? {
        guard s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea else { return nil }
        let off: CGFloat = s.frame.contains(NSPoint(x: l.minX, y: l.minY)) ? 0 : s.frame.minX
        return NSRect(x: l.maxX + off, y: s.frame.maxY - s.safeAreaInsets.top, width: r.minX - l.maxX, height: s.safeAreaInsets.top)
    }
}

extension Notification.Name {
    static let shelfDidOpen = Notification.Name("AllMenusDidOpen")
}
