import Cocoa
import ApplicationServices

/// A menu bar extra (status item) of some running app, as seen through Accessibility.
struct MenuExtra {
    let pid: pid_t
    let appName: String
    let bundleID: String?
    /// The app itself. Its icon is only fetched when asked for: a picture of every size takes 350 KB and up.
    let app: NSRunningApplication?
    let element: AXUIElement
    let index: Int
    let title: String
    let detail: String
    /// Global frame, top-left origin (CG / AX coordinates).
    let frame: CGRect
    /// True when macOS does not draw it in the active menu bar (behind the notch / overflowed).
    var hidden: Bool
    /// Same question for the display the shelf is shown on (the one the user is looking at).
    let hiddenHere: Bool
    /// An on-screen menu bar rect (any display) where this item is currently drawn, for icon capture.
    let captureRect: CGRect?
    /// True when `captureRect` is on another display's (inactive, dimmed) menu bar.
    let captureDimmed: Bool
    /// Not in any menu bar: switched off in System Settings > Menu Bar, or hidden by its own app. Its app still answers.
    var notInBar = false

    var displayName: String {
        let label = !title.isEmpty ? title : (!detail.isEmpty ? detail : "")
        if label.isEmpty || label == appName { return appName }
        return "\(appName) — \(label)"
    }

    var cacheKey: String {
        let label = !title.isEmpty ? title : String(detail.split(separator: ",").first ?? "")
        return "\(bundleID ?? appName)#\(label.isEmpty ? String(index) : label)"
    }

    var appIcon: NSImage? { app?.icon }

    var isSystem: Bool {
        guard let b = bundleID else { return false }
        return b.hasPrefix("com.apple.")
    }
}

struct StatusWindow {
    let id: CGWindowID
    let frame: CGRect
    /// Really visible: drawn, and not behind the notch.
    let onScreen: Bool
    /// The window server's flag: macOS gives the item a place in the menu bar (perhaps behind the notch).
    var placed = false
    /// The status item's name (`Clock`, `BentoBox-0` for Control Center, `Item-0`…).
    var name = ""
}

enum MenuExtras {
    /// System Settings > Menu Bar, where apps' menu bar items are switched on and off. No API changes those switches.
    static let menuBarSettingsURL = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!

    private static func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }

    static func displayBounds() -> [CGRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.map { CGDisplayBounds($0) }
    }

    /// Status items are only drawn to the right of the notch. The window server's on-screen flag alone isn't
    /// enough: an item that was shown and then pushed back behind the notch keeps the flag.
    private static func behindNotch(_ r: CGRect, _ notches: [(display: CGRect, notch: CGRect)]) -> Bool {
        notches.contains { n in
            // A status window has 8 points of padding around what it draws: one starting just left of the notch's edge still
            // draws right of it.
            abs(r.minY - n.notch.minY) < 2 && r.midX >= n.display.minX && r.midX <= n.display.maxX && r.minX + 7 < n.notch.maxX
        }
    }

    /// Menu-bar-sized windows at the status layer, grouped by display, each group sorted right-to-left.
    static func statusWindowsByDisplay() -> [(display: CGRect, windows: [StatusWindow])] {
        let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let displays = displayBounds()
        let notches = (Notches.current ?? []).compactMap { n in displays.first { $0.contains(CGPoint(x: n.midX, y: n.midY)) }.map { ($0, n) } }
        var all: [StatusWindow] = []
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 25,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b),
                  r.height > 0, r.height < 50 else { continue }
            all.append(StatusWindow(id: w[kCGWindowNumber as String] as? CGWindowID ?? 0,
                                    frame: r,
                                    onScreen: (w[kCGWindowIsOnscreen as String] as? Bool ?? false) && !behindNotch(r, notches),
                                    placed: w[kCGWindowIsOnscreen as String] as? Bool ?? false,
                                    name: w[kCGWindowName as String] as? String ?? ""))
        }
        return displays.compactMap { d in
            let ws = all.filter { abs($0.frame.minY - d.minY) < 2 && $0.frame.midX >= d.minX - 400 && $0.frame.midX <= d.maxX + 400 }
            return ws.isEmpty ? nil : (d, ws.sorted { $0.frame.maxX > $1.frame.maxX })
        }
    }

    /// NSScreen frame -> global CG (top-left origin) bounds.
    static func cgBounds(_ s: NSScreen) -> CGRect {
        let h = NSScreen.screens[0].frame.maxY
        return CGRect(x: s.frame.minX, y: h - s.frame.maxY, width: s.frame.width, height: s.frame.height)
    }

    /// - Parameter viewDisplay: CG bounds of the display the user is looking at; `hiddenHere` is judged there.
    static func enumerate(viewDisplay: CGRect? = nil) -> [MenuExtra] {
        // Known before anything is read on other threads: finding out takes the main thread, which may be waiting here.
        if Notches.current == nil { if Thread.isMainThread { Notches.update() } else { DispatchQueue.main.sync { Notches.update() } } }
        let displays = displayBounds()
        let me = ProcessInfo.processInfo.processIdentifier
        // The window list and the apps' answers don't depend on each other: the first is read alongside.
        nonisolated(unsafe) var groups: [(display: CGRect, windows: [StatusWindow])] = []
        let windowsRead = DispatchGroup()
        windowsRead.enter()
        DispatchQueue.global(qos: .userInteractive).async { groups = statusWindowsByDisplay(); windowsRead.leave() }
        // All apps are asked at the same time: nearly all of the time is spent waiting for their answers, and one that is
        // slow to answer (up to 0.25 s) holds up nobody else.
        let apps = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != me && $0.processIdentifier > 0 }
        let lock = NSLock()
        nonisolated(unsafe) var found = [[MenuExtra]](repeating: [], count: apps.count)
        DispatchQueue.concurrentPerform(iterations: apps.count) { n in
            let app = apps[n]
            var out: [MenuExtra] = []
            defer { if !out.isEmpty { lock.withLock { found[n] = out } } }
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appEl, 0.25)
            guard let bar = attr(appEl, "AXExtrasMenuBar") else { return }
            let kids = attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []
            guard !kids.isEmpty else { return }
            windowsRead.wait()
            for (i, k) in kids.enumerated() {
                var p = CGPoint.zero, s = CGSize.zero
                if let v = attr(k, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
                if let v = attr(k, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
                let frame = CGRect(origin: p, size: s)
                guard s.width > 0 else { continue }   // macOS's own placeholders
                // An item in a menu bar lies within its band. One switched off in System Settings > Menu Bar doesn't:
                // started that way it reports the screen's lower left corner; switched off while running, its last
                // spot moved just above the bar. Its app still opens its menu when asked.
                guard p.x >= 0, let disp = displays.first(where: {
                    $0.minX <= frame.midX && frame.midX <= $0.maxX + 400 && frame.minY >= $0.minY - 0.5 && frame.maxY <= $0.minY + 40
                }) else {
                    var off = MenuExtra(pid: app.processIdentifier, appName: app.localizedName ?? app.bundleIdentifier ?? "?",
                                        bundleID: app.bundleIdentifier, app: app, element: k, index: i,
                                        title: attr(k, kAXTitleAttribute) as? String ?? "",
                                        detail: (attr(k, kAXDescriptionAttribute) as? String) ?? (attr(k, kAXHelpAttribute) as? String) ?? "",
                                        frame: .zero, hidden: true, hiddenHere: true, captureRect: nil, captureDimmed: false)
                    off.notInBar = true
                    out.append(off)
                    continue
                }

                var hidden = true
                var hiddenHere = true
                var capture: CGRect? = nil
                var dimmed = false
                if let gi = groups.firstIndex(where: { $0.display == disp }) {
                    let ws = groups[gi].windows
                    if let wi = ws.firstIndex(where: { $0.frame.minX - 1 <= frame.midX && frame.midX <= $0.frame.maxX + 1 }) {
                        hidden = !ws[wi].onScreen
                        // The same item drawn on another display's menu bar. Order can differ between
                        // displays, so pair windows of equal width in right-to-left order.
                        let width = ws[wi].frame.width
                        let rank = ws[..<wi].filter { abs($0.frame.width - width) < 2 }.count
                        func counterpart(_ g: [StatusWindow]) -> StatusWindow? {
                            guard g.count == ws.count else { return nil }
                            let same = g.filter { abs($0.frame.width - width) < 2 }
                            return rank < same.count ? same[rank] : nil
                        }
                        if !hidden { capture = ws[wi].frame }
                        else {
                            for (oi, g) in groups.enumerated() where oi != gi {
                                if let w = counterpart(g.windows), w.onScreen { capture = w.frame; dimmed = true; break }
                            }
                        }
                        hiddenHere = hidden
                        if let v = viewDisplay, v != disp, let g = groups.first(where: { $0.display == v }) {
                            hiddenHere = !(counterpart(g.windows)?.onScreen ?? false)
                        }
                    }
                }

                out.append(MenuExtra(
                    pid: app.processIdentifier,
                    appName: app.localizedName ?? app.bundleIdentifier ?? "?",
                    bundleID: app.bundleIdentifier,
                    app: app,
                    element: k,
                    index: i,
                    title: attr(k, kAXTitleAttribute) as? String ?? "",
                    detail: (attr(k, kAXDescriptionAttribute) as? String) ?? (attr(k, kAXHelpAttribute) as? String) ?? "",
                    frame: frame,
                    hidden: hidden,
                    hiddenHere: hiddenHere,
                    captureRect: capture,
                    captureDimmed: dimmed))
            }
        }
        // Same order as the menu bar: left to right.
        windowsRead.wait()
        return found.flatMap { $0 }.sorted { $0.frame.minX < $1.frame.minX }
    }

    /// IDs of on-screen windows that look like an opened menu or popover (not the menu bar icons themselves).
    /// - Parameter pids: only windows of these processes.
    static func popupWindowIDs(of pids: Set<pid_t>? = nil) -> Set<CGWindowID> {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(info.compactMap { w in
            guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.height > 20, r.width > 20 else { return nil }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            guard layer != 25 || r.height > 50 else { return nil }
            // Our own windows (the shelf, the flying icon) are never "the menu that opened".
            let owner = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
            if owner == ProcessInfo.processInfo.processIdentifier || (PanelLink.active && owner == getppid()) { return nil }
            if let pids, !pids.contains(w[kCGWindowOwnerPID as String] as? pid_t ?? 0) { return nil }
            return w[kCGWindowNumber as String] as? CGWindowID
        })
    }

    /// Opens the item's own menu (or popover) as a click in the menu bar would; see `ItemOpener`.
    static func press(_ item: MenuExtra) { ItemOpener.open(item) }

    /// A real click at a visible icon, then the cursor is put back.
    static func click(at p: CGPoint) {
        let back = CGEvent(source: nil)?.location ?? p
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        CGWarpMouseCursorPosition(back)
    }
}

extension MenuExtra: Identifiable {
    var id: String { "\(pid):\(index)" }

    /// Short label for under the icon.
    var shortName: String {
        if !title.isEmpty && title.count <= 14 && title != "StatusItem" { return title }
        if isSystem, let first = detail.split(separator: ",").first, !first.isEmpty { return String(first) }
        return appName
    }

    var searchText: String { [appName, title, detail, shortName, bundleID ?? ""].joined(separator: " ") }
}

/// The menu bar items, read on a background thread ahead of an opening (the pointer has reached the notch, the shortcut's
/// modifiers are down), so opening the shelf doesn't wait for the running apps to answer.
final class ItemsCache {
    static let shared = ItemsCache()
    private let queue = DispatchQueue(label: "allmenus.items", qos: .userInteractive)
    private let state = NSCondition()
    private var cached: [MenuExtra] = []
    private var cachedFor: CGRect?
    private var stamp = Date.distantPast
    private var inFlight: CGRect?
    private var waiting: [() -> Void] = []

    /// The display under the pointer, where the shelf would open. Callable from any thread, before AppKit is up.
    static func displayUnderPointer() -> CGRect? {
        guard let p = CGEvent(source: nil)?.location else { return nil }
        return MenuExtras.displayBounds().first { $0.contains(p) }
    }

    /// Reads the items in the background unless that was done just now; `done` is called on the main thread.
    func prefetch(for display: CGRect?, maxAge: TimeInterval = 0, done: (() -> Void)? = nil) {
        state.lock()
        if cachedFor == display, Date().timeIntervalSince(stamp) < maxAge {
            state.unlock()
            if let done { DispatchQueue.main.async(execute: done) }
            return
        }
        if let done { waiting.append(done) }
        if inFlight != nil { state.unlock(); return }
        inFlight = display ?? .null
        state.unlock()
        queue.async { [self] in
            let t0 = CACurrentMediaTime()
            let items = MenuExtras.enumerate(viewDisplay: display)
            let t1 = CACurrentMediaTime()
            for i in items { _ = IconCache.shared.cached(i) }   // from disk, once per process
            if ProcessInfo.processInfo.environment["AM_TIMING"] != nil {
                FileHandle.standardError.write(String(format: "%.1f items: read in %.1f ms, pictures %.1f ms\n", t0 * 1000, (t1 - t0) * 1000, (CACurrentMediaTime() - t1) * 1000).data(using: .utf8)!)
            }
            state.lock()
            cached = items; cachedFor = display; stamp = Date(); inFlight = nil
            let w = waiting; waiting = []
            state.broadcast()
            state.unlock()
            if !w.isEmpty { DispatchQueue.main.async { w.forEach { $0() } } }
        }
    }

    /// Items for showing now: those read ahead when fresh enough and judged for the same display (waiting for a read under
    /// way), otherwise a synchronous read.
    func items(for display: CGRect?, maxAge: TimeInterval = 6) -> [MenuExtra] {
        state.lock()
        // The notch may have to be looked up on the main thread by that read (only the very first one): then don't wait here.
        if Notches.current != nil { while inFlight == (display ?? .null) { state.wait() } }
        let ok = Date().timeIntervalSince(stamp) < maxAge && cachedFor == display
        let c = cached
        state.unlock()
        if ok { return c }
        let items = MenuExtras.enumerate(viewDisplay: display)
        state.lock(); cached = items; cachedFor = display; stamp = Date(); state.unlock()
        return items
    }
}
