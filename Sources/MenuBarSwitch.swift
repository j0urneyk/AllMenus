import Cocoa

/// Shows or hides an app's items in the menu bar by the switch macOS has for it in System Settings > Menu Bar.
/// No API sets that switch, so it is pressed the way a user would: through Accessibility, in the Settings window.
/// The row is found by the app's name, the value is read before and after, and Settings is closed again if it
/// wasn't open before. Anything unexpected and Settings is left open at that pane for the user.
/// The one show/hide under way, for every view to reflect (and to refuse another until it is done).
final class MenuBarSwitchState: ObservableObject {
    static let shared = MenuBarSwitchState()
    struct Pending: Equatable { let app: String; let name: String; let on: Bool }
    @Published private(set) var pending: Pending?

    static func appKey(_ i: MenuExtra) -> String { i.bundleID ?? i.appName }
    func isPending(_ i: MenuExtra) -> Bool { pending?.app == Self.appKey(i) }

    /// False when another one is under way.
    func begin(_ i: MenuExtra, on: Bool) -> Bool {
        guard pending == nil else { return false }
        pending = Pending(app: Self.appKey(i), name: i.appName, on: on)
        return true
    }
    func end() { pending = nil }
}

enum MenuBarSwitch {
    enum Result: Equatable {
        case done
        /// The switch was already like that: the app itself shows or hides its item.
        case already
        /// No row for the app (macOS lists only apps that have had a menu bar item), or the window looks different.
        case notFound
        case failed
    }

    private static let settingsID = "com.apple.systempreferences"
    nonisolated(unsafe) private static var justClosed: Date?

    /// Blocks for a second or two; not for the main thread.
    static func set(_ item: MenuExtra, on: Bool) -> Result {
        let names = candidates(item)
        // A Settings that is still quitting (closed by the previous call) would swallow the request to open it.
        let quitting = Date().addingTimeInterval(4)
        while NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).contains(where: \.isTerminated), Date() < quitting { usleep(100_000) }
        if justClosed.map({ Date().timeIntervalSince($0) < 1.5 }) ?? false { usleep(1_200_000) }
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).isEmpty
        let c = NSWorkspace.OpenConfiguration()
        c.activates = false
        c.addsToRecentItems = false
        let opened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.open(MenuExtras.menuBarSettingsURL, configuration: c) { _, _ in opened.signal() }
        _ = opened.wait(timeout: .now() + 5)

        var result = Result.notFound
        let end = Date().addingTimeInterval(6)
        while Date() < end {
            if let s = row(names) {
                let now = value(s)
                if now == on { result = .already; break }
                AXUIElementPerformAction(s, kAXPressAction as CFString)
                result = .failed
                let check = Date().addingTimeInterval(2)
                while Date() < check {
                    usleep(150_000)
                    if let s2 = row(names), value(s2) == on { result = .done; break }
                }
                break
            }
            usleep(200_000)
        }
        // Leave Settings as it was found; when something went wrong it stays open, at that pane, for the user.
        if !wasRunning, result == .done || result == .already {
            usleep(300_000)
            if let s = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first {
                s.terminate()
                let end = Date().addingTimeInterval(4)
                while !s.isTerminated, Date() < end { usleep(100_000) }
                justClosed = Date()
            }
        } else if result == .notFound || result == .failed {
            DispatchQueue.main.async {
                NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first?.activate()
            }
        }
        return result
    }

    /// Names the app may be listed under: what the Finder shows, the bundle's name, the executable's.
    private static func candidates(_ item: MenuExtra) -> [String] {
        var out = [item.appName]
        if let url = NSRunningApplication(processIdentifier: item.pid)?.bundleURL, let b = Bundle(url: url) {
            for k in ["CFBundleDisplayName", "CFBundleName", "CFBundleExecutable"] { if let n = b.object(forInfoDictionaryKey: k) as? String { out.append(n) } }
            out.append(url.deletingPathExtension().lastPathComponent)
        }
        if let id = item.bundleID { out.append(id) }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    private static func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }

    private static func frame(_ e: AXUIElement) -> CGRect {
        var p = CGPoint.zero, s = CGSize.zero
        if let v = attr(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
        if let v = attr(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
        return CGRect(origin: p, size: s)
    }

    private static func value(_ s: AXUIElement) -> Bool? { (attr(s, kAXValueAttribute) as? Int).map { $0 != 0 } }

    /// The switch on the same row as the first of `names` found (exact match first, then ignoring case).
    private static func row(_ names: [String]) -> AXUIElement? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first?.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var texts: [(String, CGRect)] = [], switches: [(AXUIElement, CGRect)] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth < 40 else { return }
            switch attr(e, kAXRoleAttribute) as? String {
            case "AXCheckBox": switches.append((e, frame(e)))
            case "AXStaticText": if let t = attr(e, kAXValueAttribute) as? String, !t.isEmpty { texts.append((t, frame(e))) }
            default: break
            }
            for k in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { walk(k, depth + 1) }
        }
        for w in attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] { walk(w, 0) }
        for exact in [true, false] {
            for n in names {
                let hits = texts.filter { exact ? $0.0 == n : $0.0.caseInsensitiveCompare(n) == .orderedSame }
                // Exactly one row of that name, with exactly one switch to its right.
                guard hits.count == 1, let t = hits.first else { continue }
                let s = switches.filter { abs($0.1.midY - t.1.midY) < 8 && $0.1.minX > t.1.maxX }
                if s.count == 1 { return s[0].0 }
            }
        }
        return nil
    }
}
