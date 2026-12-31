import Cocoa
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let shelf = ShelfController()
    var subs = Set<AnyCancellable>()
    var suite: BuiltinSuite?
    var recorder: DemoRecorder?
    var bench: HoverBench?
    var layoutBench: LayoutBench?
    var scrollBench: ScrollBench?

    func applicationDidFinishLaunching(_ n: Notification) {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count {
            NSApp.appearance = NSAppearance(named: args[i + 1] == "dark" ? .darkAqua : .aqua)
        }
        let s = Settings.shared
        if let i = args.firstIndex(of: "--style"), i + 1 < args.count, let st = PanelStyle(rawValue: args[i + 1]) { s.panelStyle = st }

        shelf.onSettings = { SettingsWindow.shared.show() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in Notches.update() }
        if PanelLink.active {   // under way already, see startPanel
            DispatchQueue.main.async { [shelf] in NSApp.setActivationPolicy(.accessory); shelf.launched() }
            return
        }

        // From here on: run directly, for tests and tools (no agent, so neither the notch nor the shortcut opens anything).
        Notches.update()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.shelf.prewarm() }
        if !DemoContent.enabled { IconCache.shared.refresh(MenuExtras.enumerate()) { _ in } }

        if args.contains("--onboarding") || !s.onboardingDone || !Permissions.accessibility {
            OnboardingWindow.shared.show()
        }
        if let i = args.firstIndex(of: "--settings") {
            let pane = i + 1 < args.count ? SettingsPane(rawValue: args[i + 1]) : nil
            SettingsWindow.shared.show(pane: pane)
        }
        if args.contains("--show") { shelf.show(byHover: false) }
        if args.contains("--scroll-bench") {
            // Judge for a shelf taller than the screen (moves the pointer over the shelf; no clicks).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                guard let b = ScrollBench(shelf: shelf) else { print("RESULT FAIL: no built-in display"); exit(1) }
                scrollBench = b
                b.run()
            }
        }
        if let i = args.firstIndex(of: "--layout-bench") {
            // Judge for switching grid ⇄ list while open (no pointer needed).
            let out = i + 1 < args.count && !args[i + 1].hasPrefix("-") ? args[i + 1] : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                guard let b = LayoutBench(shelf: shelf, out: out) else { print("RESULT FAIL: no built-in display"); exit(1) }
                layoutBench = b
                b.run()
            }
        }
        if let i = args.firstIndex(of: "--hover-bench") {
            // Judge for how the selection follows the pointer (moves the pointer over the shelf; no clicks).
            let only = i + 1 < args.count && !args[i + 1].hasPrefix("-") ? args[i + 1] : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                guard let b = HoverBench(shelf: shelf, only: only) else { print("RESULT FAIL: no built-in display"); exit(1) }
                bench = b
                b.run()
            }
        }
        if let i = args.firstIndex(where: { $0 == "--flytest" || $0 == "--clickthrough" }), i + 1 < args.count {
            // Judge for the fly-to path: open the shelf (hover mode, keyboard untouched), screenshot it,
            // then either pick an item (screenshot the flight, time until the real menu shows) or click
            // the real menu bar item beside the neck (does the click pass through our window?).
            let name = args[i + 1].lowercased(), out = i + 2 < args.count ? args[i + 2] : NSTemporaryDirectory()
            func shot(_ win: Int, _ file: String) {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "-o", "-l", String(win), "\(out)/\(file)"]; try? p.run(); p.waitUntilExit()
            }
            func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.shelf.show(byHover: true)
                // Act before the hover-opened shelf auto-closes (pointer is elsewhere during tests).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
                    shot(self.shelf.windowNumber, "panel.png")
                    // "auto": a visible menu bar item that sits under the shelf window's (transparent) top strip.
                    let under = FlyTo.appKitRect
                    let wf = NSApp.windows.first { $0.windowNumber == self.shelf.windowNumber }?.frame ?? .zero
                    let pick = name == "auto"
                        ? self.shelf.model.items.first(where: { !$0.hidden && !$0.isSystem && wf.contains(NSPoint(x: under($0.frame).midX, y: under($0.frame).midY)) })
                        : self.shelf.model.items.first(where: { $0.displayName.lowercased().contains(name) })
                    guard let item = pick else { log("no item \(name) (window \(wf))"); exit(1) }
                    log("target \(item.displayName) at \(under(item.frame)) inside shelf window \(wf)")
                    let before = MenuExtras.popupWindowIDs()
                    let t0 = Date()
                    if args[i] == "--flytest" {
                        log("tile frame tracked: \(self.shelf.model.itemFrames[item.id] != nil)")
                        self.shelf.pickForTest(item)
                        // Route judge: sample the flying icon every 15 ms; count samples inside any notch.
                        var samples = 0, inNotch = 0, maxY = -CGFloat.infinity
                        let notches = NSScreen.screens.compactMap { NotchTrigger.notchRect(on: $0) }
                        let route = FlyTo.route(to: item, glyph: FlyTo.glyph(for: IconCache.shared.cached(item) ?? IconCache.fallback(item)))
                        Timer.scheduledTimer(withTimeInterval: 0.015, repeats: true) { t in
                            guard let p = FlyTo.livePosition else { if samples > 0 { t.invalidate() }; return }
                            samples += 1; maxY = max(maxY, p.y)
                            if notches.contains(where: { $0.contains(p) }) { inNotch += 1 }
                            if samples >= 26 {
                                t.invalidate()
                                log(String(format: "route: %d samples, %d inside the notch, %@ (landing y=%.0f, menu bar bottom %.0f, item hidden=%@)",
                                           samples, inNotch, route.intoNotch ? "absorbed into the notch" : (route.intoBar ? "rises into the bar" : "lands under the bar"),
                                           route.landing.midY, route.barBottom, item.hidden ? "yes" : "no"))
                            }
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { shot(FlyTo.lastWindowNumber, "flight.png") }
                    } else {
                        MenuExtras.click(at: CGPoint(x: item.frame.midX, y: item.frame.midY))
                    }
                    Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { t in
                        let opened = !MenuExtras.popupWindowIDs().subtracting(before).isEmpty
                        let el = Date().timeIntervalSince(t0)
                        if opened || el > 2 {
                            t.invalidate()
                            log(String(format: "%@ %@ — menu %@ after %.0f ms", args[i], item.displayName, opened ? "OPENED" : "did NOT open", el * 1000))
                            if opened { SelfTest.closePopups() }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { exit(opened ? 0 : 1) }
                        }
                    }
                }
            }
        }
        if let i = args.firstIndex(of: "--landtest"), i + 1 < args.count {
            // Fly to an item as if it were hidden (lands under the menu bar), let its menu stay open,
            // and check that the flying icon is gone shortly after landing.
            let name = args[i + 1].lowercased()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard let it = MenuExtras.enumerate().first(where: { $0.displayName.lowercased().contains(name) }) else { print("no item"); exit(1) }
                let hidden = MenuExtra(pid: it.pid, appName: it.appName, bundleID: it.bundleID, app: it.app, element: it.element,
                                       index: it.index, title: it.title, detail: it.detail, frame: it.frame, hidden: true, hiddenHere: true,
                                       captureRect: it.captureRect, captureDimmed: it.captureDimmed)
                let m = NSEvent.mouseLocation
                FlyTo.fly(icon: IconCache.shared.cached(it) ?? IconCache.fallback(it), tinted: true,
                          from: NSRect(x: m.x - 24, y: m.y - 19, width: 48, height: 38), to: hidden) { MenuExtras.press(hidden) }
                let wn = FlyTo.lastWindowNumber
                for ms in [300, 420, 500, 700, 1200] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
                        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                        let on = info.contains { ($0[kCGWindowNumber as String] as? Int) == wn }
                        let w = info.first { ($0[kCGWindowNumber as String] as? Int) == wn }
                        let layer = w?[kCGWindowLayer as String].map { "\($0)" } ?? "-"
                        let glyph = FlyTo.liveNode?.sublayers?.last?.presentation()?.opacity ?? -1
                        print(String(format: "t=%4dms icon window on screen: %@  window level: %@  glyph opacity: %.2f", ms, on ? "yes" : "no ", layer, glyph))
                        if ms == 1200 { SelfTest.closePopups(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) } }
                    }
                }
            }
        }
        if let i = args.firstIndex(of: "--builtin-suite"), i + 1 < args.count {
            let targets = Array(args[(i + 2)...])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.suite = BuiltinSuite(shelf: self.shelf, out: args[i + 1], targets: targets.filter { $0 != "--fps" })
                self.suite?.measureFPS = targets.contains("--fps")
                self.suite?.run() ?? { print("no notched display"); exit(1) }()
            }
        }
        if args.contains("--repro-search") {
            // Bug repro: type "rex", close (animated), reopen immediately; does the shelf size match its content?
            func check(_ label: String) {
                let c = self.shelf.sizeCheck
                let ok = abs(c.laidOut.width - c.actual.width) < 1 && abs(c.laidOut.height - c.actual.height) < 1
                print(String(format: "%-22@ laid out %3.0f x %3.0f · content needs %3.0f x %3.0f · %@", label as NSString,
                             c.laidOut.width, c.laidOut.height, c.actual.width, c.actual.height, ok ? "OK" : "MISMATCH"))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.shelf.show(byHover: true); self.shelf.keepOpenForTest()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    check("opened")
                    self.shelf.typeForTest("rex")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        check("after typing rex")
                        self.shelf.close(animated: true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            self.shelf.show(byHover: true); self.shelf.keepOpenForTest()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { check("reopened +0.05s") }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { check("reopened +0.8s"); exit(0) }
                        }
                    }
                }
            }
        }
        if let i = args.firstIndex(of: "--record-demo"), i + 1 < args.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.recorder = DemoRecorder(shelf: self.shelf, out: args[i + 1])
                self.recorder?.run()
            }
        }
        if args.contains("--search-probe") {
            // Judge for "the shelf must not resize while searching": type step by step and compare the
            // drawn outline and the window frame with the moment the shelf finished opening.
            let steps: [(String, () -> Void)] = [
                ("d", { self.shelf.typeForTest("d") }), ("de", { self.shelf.typeForTest("e") }), ("dee", { self.shelf.typeForTest("e") }),
                ("deep", { self.shelf.typeForTest("p") }), ("dee (backspace)", { self.shelf.backspaceForTest() }), ("zzz (no match)", { self.shelf.clearSearchForTest(); self.shelf.typeForTest("zzz") }),
                ("cleared", { self.shelf.clearSearchForTest() })]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.shelf.show(byHover: true); self.shelf.keepOpenForTest()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    let base = self.shelf.presentedOutline, baseWin = self.shelf.windowFrame
                    print(String(format: "%-16@ outline %3.0f x %3.0f · window %3.0f x %3.0f", "opened" as NSString, base.width, base.height, baseWin.width, baseWin.height))
                    var bad = 0
                    func step(_ i: Int) {
                        guard i < steps.count else { print(bad == 0 ? "RESULT PASS (size never changed)" : "RESULT FAIL (\(bad) steps changed size)"); exit(bad == 0 ? 0 : 1) }
                        steps[i].1()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            let o = self.shelf.presentedOutline, w = self.shelf.windowFrame
                            let same = abs(o.width - base.width) < 0.5 && abs(o.height - base.height) < 0.5 && w == baseWin
                            if !same { bad += 1 }
                            let m = self.shelf.model
                            print(String(format: "%-16@ outline %3.0f x %3.0f · window %3.0f x %3.0f · %ld match(es), %ld dimmed · %@",
                                         steps[i].0 as NSString, o.width, o.height, w.width, w.height, m.flat.count,
                                         m.items.filter { m.isDimmed($0) }.count, same ? "same" : "CHANGED"))
                            step(i + 1)
                        }
                    }
                    step(0)
                }
            }
        }
        if args.contains("--openprobe") {
            // Samples the outline the render server is actually drawing, every 30 ms, through open and close.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.shelf.show(byHover: true)
                self.shelf.keepOpenForTest()
                let t0 = CACurrentMediaTime()
                var closed = false
                Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { t in
                    let ms = Int((CACurrentMediaTime() - t0) * 1000)
                    let r = self.shelf.presentedOutline
                    print(String(format: "%@ %4d ms  outline %4.0f x %4.0f   content α %.2f", closed ? "close" : "open ", ms, r.width, r.height, self.shelf.presentedContentOpacity))
                    let limit = ProcessInfo.processInfo.environment["AM_PROBE_MS"].flatMap(Int.init) ?? 700
                    if !closed && ms > limit { closed = true; self.shelf.close(animated: true) }
                    if ms > limit + 400 { t.invalidate(); exit(0) }
                }
            }
        }
        if let i = args.firstIndex(of: "--openframes"), i + 1 < args.count {
            // Screenshots of the shelf window at fixed moments of the opening animation.
            let out = args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.shelf.show(byHover: true)
                for ms in [40, 110, 180, 260, 360, 700] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
                        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        p.arguments = ["-x", "-o", "-l", String(self.shelf.windowNumber), "\(out)/open_\(ms).png"]; try? p.run()
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { exit(0) }
            }
        }
        if args.contains("--measure") {
            // Opens the shelf the way a notch hover does (never takes the keyboard), 5 times, and reports timings.
            var samples: [Double] = []
            func once(_ n: Int) {
                guard n > 0 else {
                    samples.sort()
                    FileHandle.standardError.write(String(format: "MEASURE show() median %.1f ms, max %.1f ms (n=%d)\n",
                                                          samples[samples.count / 2], samples.last!, samples.count).data(using: .utf8)!)
                    if !args.contains("--keep") { exit(0) }
                    return
                }
                shelf.show(byHover: true)
                samples.append(shelf.lastShowLatency * 1000)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    // Alternate instant and animated closes, so reopening after an animated close is exercised too.
                    if n > 1 { self.shelf.close(animated: n % 2 == 0) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { once(n - 1) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { once(5) }
        }
    }

    /// Started by the agent because something is about to be shown (or once, when All Menus starts).
    /// Called before the app has finished launching: the shelf doesn't need that, and it takes another 25 ms.
    func startPanel() {
        startMark("controller")
        shelf.onSettings = { SettingsWindow.shared.show() }
        let link = PanelLink.shared
        link.busy = { [shelf] in
            shelf.isBusy || NSApp.modalWindow != nil || MenuBarSwitchState.shared.pending != nil
                || NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.titled) }
        }
        link.handler = { [shelf] what in
            switch what {
            case "w": shelf.getReady()
            case "u": shelf.standDown()
            case "h": shelf.show(byHover: true)
            case "c": shelf.notchClicked()
            case "k": shelf.toggle()
            case "s": SettingsWindow.shared.show()
            case "l":
                if !Settings.shared.onboardingDone || !Permissions.accessibility { OnboardingWindow.shared.show() }
                if !DemoContent.enabled { ItemsCache.shared.prefetch(for: ItemsCache.displayUnderPointer(), maxAge: 5) {
                    IconCache.shared.refresh(ItemsCache.shared.items(for: ItemsCache.displayUnderPointer(), maxAge: 30)) { _ in shelf.rememberSoon() }
                } } else { shelf.rememberSoon() }
                link.tell("p")   // the preferences may just have been moved over from the app's previous name
            case "d": Notches.update()
            default: break
            }
        }
        link.start()
        // What the agent acts on (which triggers are on, the delay, the shortcut) is read by it from the same preferences.
        Settings.shared.objectWillChange.debounce(for: .seconds(0.15), scheduler: DispatchQueue.main).sink {
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
            link.tell("p")
        }.store(in: &subs)
        startMark("commands done")
        DispatchQueue.main.async { Notches.update() }
    }

    /// Asked to quit (⌘Q, or another app's request, which reaches either process): that means All Menus, not just this part.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        PanelLink.shared.tell("q")
        return .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Opening the app again (Finder, Spotlight) shows the settings, since there is no Dock icon or menu bar item.
        SettingsWindow.shared.show()
        return false
    }
}

/// AM_TIMING: how far the start of the process has come, in ms since it was created.
func startMark(_ what: String) {
    guard ProcessInfo.processInfo.environment["AM_TIMING"] != nil else { return }
    var i = proc_bsdinfo(), now = timeval()
    proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &i, Int32(MemoryLayout<proc_bsdinfo>.size)); gettimeofday(&now, nil)
    let ms = (Double(now.tv_sec) - Double(i.pbi_start_tvsec)) * 1000 + (Double(now.tv_usec) - Double(i.pbi_start_tvusec)) / 1000
    FileHandle.standardError.write(String(format: "%.1f start: %@ after %.1f ms\n", CACurrentMediaTime() * 1000, what, ms).data(using: .utf8)!)
}

let args = CommandLine.arguments
if PanelLink.active {
    startMark("main")
    LastLook.preload()
    // AppKit takes about 45 ms to start, on this thread. Meanwhile, on others: what the first layout needs from disk (the
    // system font, the symbols) and the menu bar items.
    DispatchQueue.global(qos: .userInteractive).async {
        for (size, weight) in [(13.0, NSFont.Weight.regular), (12, .regular), (11, .medium), (10.5, .semibold)] {
            _ = ("Aa가" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)])  // ko-data
        }
        _ = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
if let i = args.firstIndex(of: "--render-ui"), i + 1 < args.count {
    // Renders every screen into PNGs without showing anything or taking focus: an off-screen window
    // per view, drawn with cacheDisplay. Language follows -AppleLanguages, e.g. -AppleLanguages "(en)".
    _ = NSApplication.shared
    let out = args[i + 1]
    func render(_ view: some View, _ size: CGSize, _ name: String, dark: Bool = false) {
        let host = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height)))
        host.frame = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                         styleMask: [.borderless], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
    }
    // AM_RENDER_PENDING=<app name>: draws everything as if that app were being hidden from the menu bar.
    if let name = ProcessInfo.processInfo.environment["AM_RENDER_PENDING"], let it = MenuExtras.enumerate().first(where: { $0.appName == name }) {
        _ = MenuBarSwitchState.shared.begin(it, on: false)
        print("second request while one is under way accepted:", MenuBarSwitchState.shared.begin(it, on: true))
    }
    let nav = SettingsNav()
    for pane in SettingsPane.allCases {
        nav.pane = pane
        render(SettingsView(nav: nav), CGSize(width: 720, height: 500), "settings_\(pane.rawValue)")
    }
    for step in 0..<4 {
        setenv("ALLMENUS_ONBOARDING_STEP", String(step), 1)
        render(OnboardingView(done: {}), CGSize(width: 560, height: 480), "onboarding_\(step)", dark: true)
    }
    for layout in ShelfLayout.allCases {
        let m = ShelfModel()
        let saved = Settings.shared.layout
        Settings.shared.layout = layout
        m.items = MenuExtras.enumerate(viewDisplay: NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }).map(MenuExtras.cgBounds))
        m.closedSize = CGSize(width: 185, height: 32); m.topInset = 32; m.open = true
        m.contentSize = NSHostingView(rootView: ShelfContent(model: m, settings: Settings.shared).fixedSize().modifier(DarkIf(on: true))).fittingSize
        let size = CGSize(width: m.contentSize.width + 80, height: m.contentSize.height + 30)
        render(ZStack(alignment: .top) { Color(white: 0.93); ShelfRoot(model: m, settings: Settings.shared) }, size, "shelf_\(layout.rawValue)")
        // AM_RENDER_ACTIONS=<app name>: the same with that item's action card open (tile positions come from the first pass).
        if let name = ProcessInfo.processInfo.environment["AM_RENDER_ACTIONS"], let it = m.items.first(where: { $0.appName == name }) {
            m.actionsFor = it.id
            render(ZStack(alignment: .top) { Color(white: 0.93); ShelfRoot(model: m, settings: Settings.shared) }, size, "shelf_\(layout.rawValue)_actions")
        }
        Settings.shared.layout = saved
    }
    print("rendered to \(out) in", Bundle.main.preferredLocalizations.first ?? "?")
    exit(0)
}
if args.contains("--right-click-test") {
    // Opens the shelf (never touching the pointer) and asks, for each item, which item a right-click at points on its
    // row or tile would hit: the icon, the name, the far side, just above and below. Each must be that item. When the
    // items scroll, it does so at the top, half way and at the end: items fully in view must be hit as above, and
    // points on items scrolled out of view must hit nothing.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let shelf = ShelfController()
    var failed = 0, total = 0
    DispatchQueue.main.async {
        shelf.show(byHover: false)
        var hidden = 0
        func pass(_ fractions: [CGFloat]) {
            guard let fr = fractions.first else {
                print("\(total - failed)/\(total) points hit the right item (\(hidden) points on items out of view hit nothing, as they should)")
                let ok = failed == 0 && total > 0   // nothing checked is no pass
                print(ok ? "RESULT PASS" : "RESULT FAIL")
                shelf.close(animated: false)
                exit(ok ? 0 : 1)
            }
            shelf.scrollForTest(to: shelf.maxScrollOffsetForTest * fr)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let frames = shelf.itemFramesForTest
            let view = frames["#viewport"] ?? .infinite
            print("layout \(Settings.shared.layout.rawValue), \(shelf.flatForTest.count) items, \(frames.count) frames, scrolled \(Int(shelf.scrollOffsetForTest)) of \(Int(shelf.maxScrollOffsetForTest)) pt")
            for it in shelf.flatForTest {
                guard let f = frames[it.id] else { print("no frame:", it.displayName); failed += 1; continue }
                let row = Settings.shared.layout == .list ? CGRect(x: f.minX, y: f.midY - 19, width: f.width, height: 38) : f
                if row.maxY <= view.minY || row.minY >= view.maxY {
                    // Out of view: nothing there may be hit.
                    for p in [CGPoint(x: f.midX, y: f.midY), CGPoint(x: f.maxX + 120, y: f.midY)] where shelf.item(at: p) == it.id {
                        failed += 1; print("FAIL \(it.displayName) is out of view but was hit")
                    }
                    hidden += 2
                    continue
                }
                if row.minY < view.minY || row.maxY > view.maxY { continue }   // partly in view
                let pts: [(String, CGPoint)] = Settings.shared.layout == .list
                    ? [("icon", CGPoint(x: f.midX, y: f.midY)), ("name", CGPoint(x: f.maxX + 120, y: f.midY)), ("far right", CGPoint(x: f.maxX + 330, y: f.midY)),
                       ("above", CGPoint(x: f.maxX + 120, y: f.midY - 14)), ("below", CGPoint(x: f.maxX + 120, y: f.midY + 14))]
                    : [("middle", CGPoint(x: f.midX, y: f.midY)), ("top left corner", CGPoint(x: f.minX + 2, y: f.minY + 2)),
                       ("right edge", CGPoint(x: f.maxX - 1, y: f.midY)), ("bottom edge", CGPoint(x: f.midX, y: f.maxY - 1)), ("gap to the left", CGPoint(x: f.minX - 2, y: f.midY))]
                for (n, p) in pts {
                    total += 1
                    let got = shelf.item(at: p)
                    if got != it.id { failed += 1; print("FAIL \(it.displayName) \(n): got \(got ?? "nothing")") }
                }
            }
            pass(Array(fractions.dropFirst()))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            pass(shelf.maxScrollOffsetForTest > 0 ? [0, 0.5, 1] : [0])
        }
    }
    app.run()
}
if args.contains("--saved-click-test") {
    // With "Tests/fixture clicktypes <log> monitor view" running: opens each item by a real click, which is remembered the way it is
    // between two runs of the panel process (as saved data), then twice more as if it were hidden: by the remembered click alone.
    let app = NSApplication.shared
    let items = MenuExtras.enumerate().filter { $0.appName == "fixture" }
    guard !items.isEmpty else { print("the test fixture isn't running"); exit(1) }
    DispatchQueue.global().async {
        var failed = 0
        for var item in items {
            guard !item.hidden else { print("skip", item.displayName, "is really hidden (no room in the menu bar): run with fewer items"); continue }
            for (n, how) in ["a real click", "the remembered click", "the remembered click again"].enumerated() {
                item.hidden = n > 0
                let before = MenuExtras.popupWindowIDs(of: [item.pid])
                MenuExtras.press(item)
                var opened = false
                let end = Date().addingTimeInterval(3)
                while !opened && Date() < end { usleep(20_000); opened = !MenuExtras.popupWindowIDs(of: [item.pid]).subtracting(before).isEmpty }
                failed += opened ? 0 : 1
                print(opened ? "ok  " : "FAIL", item.displayName, "by", how)
                usleep(700_000)   // the address of a real click is known after 0.4 s
                SelfTest.closePopups()
                // Gone before the next one: a popover may come back as the very same window.
                let gone = Date().addingTimeInterval(1)
                while !MenuExtras.popupWindowIDs(of: [item.pid]).subtracting(before).isEmpty && Date() < gone { usleep(50_000) }
                // One that ignores Escape closes when its item is picked again.
                if !MenuExtras.popupWindowIDs(of: [item.pid]).subtracting(before).isEmpty { MenuExtras.press(item); usleep(700_000) }
                usleep(300_000)
            }
        }
        print(failed == 0 ? "RESULT PASS" : "RESULT FAIL")
        exit(failed == 0 ? 0 : 1)
    }
    app.run()
}
if args.contains("--quit-test") {
    // With the test fixture running: quits it the way the action card does and checks it's gone. Test fixture only.
    let app = NSApplication.shared
    guard let item = MenuExtras.enumerate().first(where: { $0.appName == "fixture" }) else { print("the test fixture isn't running"); exit(1) }
    let pid = item.pid, t0 = Date()
    ShelfController.quitApp(item, display: nil) { quit in
        let gone = !MenuExtras.enumerate().contains { $0.pid == pid }
        print(String(format: "quit: %@ after %.1f s · its items gone from the list: %@", quit ? "yes" : "no", Date().timeIntervalSince(t0), gone ? "yes" : "no"))
        print(quit && gone ? "RESULT PASS" : "RESULT FAIL")
        exit(quit && gone ? 0 : 1)
    }
    app.run()
}
if args.contains("--switch-test") {
    // With the test fixture running ("Tests/fixture icons <dir>"): hides its items through System Settings, checks they're
    // gone from the menu bar and still known, shows them again, and checks that Settings ends as it was. Test app only.
    _ = NSApplication.shared
    func mine() -> [MenuExtra] { MenuExtras.enumerate().filter { $0.appName == "fixture" } }
    func settingsOpen() -> Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").isEmpty }
    guard let item = mine().first else { print("the test fixture isn't running"); exit(1) }
    var failed = false
    func check(_ ok: Bool, _ what: String) { failed = failed || !ok; print(ok ? "ok  " : "FAIL", what) }
    let open0 = settingsOpen()
    print("System Settings open before:", open0)
    if item.notInBar {   // left hidden by an earlier run: show it first
        let r0 = MenuBarSwitch.set(item, on: true)
        check(r0 == .done, "was hidden; shown first: \(r0)")
        sleep(1)
    }
    guard let item = mine().first else { print("lost the test items"); exit(1) }
    check(!item.notInBar, "before: in the menu bar")
    var t = Date(); let r1 = MenuBarSwitch.set(item, on: false)
    check(r1 == .done, String(format: "hide: %@ in %.1f s", "\(r1)", Date().timeIntervalSince(t)))
    sleep(1)
    let off = mine()
    check(!off.isEmpty && off.allSatisfy(\.notInBar), "hidden: \(off.count) items, all not in the menu bar")
    check(settingsOpen() == open0, "System Settings as before: open \(settingsOpen())")
    check(MenuBarSwitch.set(off[0], on: false) == .already, "hiding again: already")
    t = Date(); let r2 = MenuBarSwitch.set(off[0], on: true)
    check(r2 == .done, String(format: "show: %@ in %.1f s", "\(r2)", Date().timeIntervalSince(t)))
    sleep(1)
    let on = mine()
    check(!on.isEmpty && on.allSatisfy { !$0.notInBar }, "shown again: \(on.count) items in the menu bar")
    check(settingsOpen() == open0, "System Settings as before: open \(settingsOpen())")
    print(failed ? "RESULT FAIL" : "RESULT PASS")
    exit(failed ? 1 : 0)
}
if let i = args.firstIndex(of: "--hide-probe"), i + 1 < args.count {
    // For the test app with this bundle identifier: every menu bar item Accessibility knows (also ones switched off in
    // System Settings, which the shelf's list leaves out), and whether a press opens something of that app.
    let id = args[i + 1]
    guard id.hasPrefix("local.allmenus."), let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else { print("test app not running"); exit(1) }
    func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? { var v: CFTypeRef?; AXUIElementCopyAttributeValue(e, a as CFString, &v); return v }
    let el = AXUIElementCreateApplication(app.processIdentifier)
    guard let bar = attr(el, "AXExtrasMenuBar") else { print("no menu bar items at all"); exit(1) }
    func popups() -> Set<CGWindowID> { MenuExtras.popupWindowIDs(of: [app.processIdentifier]) }
    for k in attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        var p = CGPoint.zero, sz = CGSize.zero
        if let v = attr(k, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
        if let v = attr(k, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &sz) }
        let name = attr(k, kAXDescriptionAttribute) as? String ?? attr(k, kAXTitleAttribute) as? String ?? "?"
        let before = popups()
        let t0 = Date()
        // A press blocks while the menu it opened is open: on a thread of its own.
        final class Box: @unchecked Sendable { var r: AXError = .success }
        let box = Box()
        Thread.detachNewThread { box.r = AXUIElementPerformAction(k, kAXPressAction as CFString) }
        var opened = false
        while Date().timeIntervalSince(t0) < 1.2 { if !popups().subtracting(before).isEmpty { opened = true; break }; usleep(30_000) }
        print(String(format: "%@  position (%.0f, %.0f) size %.0fx%.0f enabled %@ · press: %d · opened: %@", name, p.x, p.y, sz.width, sz.height,
                     "\(attr(k, kAXEnabledAttribute) as? Bool ?? false)", box.r.rawValue, opened ? "YES" : "no"))
        if opened {
            for m in attr(k, kAXChildrenAttribute) as? [AXUIElement] ?? [] { AXUIElementPerformAction(m, kAXCancelAction as CFString) }
            for d in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: d)?.postToPid(app.processIdentifier) }
            usleep(500_000)
        }
    }
    exit(0)
}
if let i = args.firstIndex(of: "--spacing-test"), i + 1 < args.count {
    // Narrows the items of the test app with this bundle identifier, reopens it each time, measures its items' windows,
    // and puts everything back. Uses settings of its own, and checks that no other app's value changes.
    let id = args[i + 1], suite = "local.allmenus.spacing-test"
    guard id.hasPrefix("local.allmenus.") else { print("only for the test app"); exit(1) }
    _ = NSApplication.shared
    UserDefaults.standard.removePersistentDomain(forName: suite)
    let m = MenuBarSpacing(UserDefaults(suiteName: suite)!)
    var failed = false
    func check(_ ok: Bool, _ what: String) { failed = failed || !ok; print(ok ? "ok  " : "FAIL", what) }
    func wait(_ s: Double, until ok: () -> Bool) { let e = Date().addingTimeInterval(s); while !ok(), Date() < e { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) } }
    func app() -> MenuBarSpacing.App? { m.apps.first { $0.id == id } }
    func look() { let old = app()?.running?.processIdentifier; m.refresh(); wait(1.5) { false }; _ = old }
    func widths() -> [Int] {
        let windows = MenuExtras.statusWindowsByDisplay().flatMap(\.windows)
        return MenuExtras.enumerate().filter { $0.bundleID == id }.compactMap { e in
            windows.first { $0.frame.minX - 1 <= e.frame.midX && e.frame.midX <= $0.frame.maxX + 1 && abs($0.frame.midY - e.frame.midY) < 20 }.map { Int($0.frame.width) }
        }.sorted()
    }
    func reopen() -> Bool { var r: Bool?; m.reopen(app()!) { r = $0 }; wait(25) { r != nil }; look(); return r ?? false }
    look()
    guard app() != nil else { print("the test app has no items"); exit(1) }
    let others = Dictionary(uniqueKeysWithValues: m.apps.filter { $0.id != id }.map { ($0.id, MenuBarSpacing.read($0.id)) })
    let base = widths()
    check(base.count == 2 && MenuBarSpacing.read(id) == nil && m.state(app()!) == .unchanged, "before: widths \(base), no value")
    m.set(id, true)
    check(MenuBarSpacing.read(id) == nil, "chosen, spacing still standard: nothing written")
    m.level = .narrow
    check(MenuBarSpacing.read(id) == 8 && m.state(app()!) == .waiting && widths() == base, "narrow: written, waiting, still \(widths())")
    check(reopen() && widths() == base.map { $0 - 8 } && m.state(app()!) == .inUse, "reopened: \(widths()), in use")
    m.level = .narrowest
    check(MenuBarSpacing.read(id) == 2 && m.state(app()!) == .waiting, "narrowest: written, waiting")
    check(reopen() && widths() == base.map { $0 - 14 } && m.state(app()!) == .inUse, "reopened: \(widths()), in use, \(m.gain) points gained")
    let again = MenuBarSpacing(UserDefaults(suiteName: suite)!)
    check(again.level == .narrowest && again.chosen == [id], "the choice survives a relaunch of All Menus")
    m.restoreAll()
    check(MenuBarSpacing.read(id) == nil && m.state(app()!) == .waitingForNormal, "restored: value gone, waiting")
    check(reopen() && widths() == base && m.state(app()!) == .unchanged, "reopened: \(widths()), as before")
    _ = MenuBarSpacing.write(id, 12)   // an app with a spacing of its own gets exactly that back
    m.level = .narrow
    m.set(id, true)
    check(MenuBarSpacing.read(id) == 8, "an app with 12: now 8")
    m.level = .narrowest
    m.set(id, false)
    check(MenuBarSpacing.read(id) == 12, "taken out: 12 again")
    _ = MenuBarSpacing.write(id, nil)
    check(MenuBarSpacing.read(id) == nil, "cleaned up")
    check(others.allSatisfy { MenuBarSpacing.read($0.key) == $0.value }, "no other app's value changed (\(others.count) apps)")
    UserDefaults.standard.removePersistentDomain(forName: suite)
    app()?.running?.terminate()
    print(failed ? "RESULT FAIL" : "RESULT PASS")
    exit(failed ? 1 : 0)
}
if let i = args.firstIndex(of: "--language-test"), i + 1 < args.count {
    // Switches the language while the same views stay on (no relaunch), as the Language setting does: checks the text
    // and where the choice is stored, and saves a picture of each view. The stored choice is put back at the end.
    _ = NSApplication.shared
    let s = Settings.shared, before = s.language
    let nav = SettingsNav()
    let views: [(String, NSHostingView<AnyView>)] = [
        ("general", NSHostingView(rootView: AnyView(SettingsView(nav: nav).frame(width: 720, height: 500)))),
        ("guide", NSHostingView(rootView: AnyView(OnboardingRoot(done: {}).frame(width: 560, height: 480))))]
    for (_, v) in views {
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: v.frame.width, height: v.frame.height), styleMask: [.borderless], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: .aqua)
        w.contentView = v
    }
    let domain = Bundle.main.bundleIdentifier ?? ""
    func stored() -> String? { (UserDefaults.standard.persistentDomain(forName: domain)?["AppleLanguages"] as? [String])?.first }
    let macOS = (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String])?.first ?? "en"
    var failed = false
    for lang in [AppLanguage.english, .korean, .system, .english, .system] {
        s.language = lang
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let code = lang == .system ? (macOS.hasPrefix("ko") ? "ko" : "en") : lang.rawValue
        let text = L("General"), english = text == "General"
        let ok = english == (code == "en") && stored() == (lang == .system ? nil : lang.rawValue) && Localization.chosen == lang
        failed = failed || !ok
        print(ok ? "ok  " : "FAIL", lang.rawValue, "→", text, "| stored:", stored() ?? "-")
        for (name, v) in views {
            v.layoutSubtreeIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(args[i + 1])/\(name)_\(lang.rawValue).png"))
        }
    }
    s.language = before
    print(failed ? "RESULT FAIL" : "RESULT PASS")
    exit(failed ? 1 : 0)
}
if let i = args.firstIndex(of: "--render-docs"), i + 1 < args.count {
    // Screenshots for the README/docs, made from demo items (never the machine's own apps) on a
    // drawn backdrop (wallpaper, menu bar, notch), off screen. English UI: -AppleLanguages "(en)".
    _ = NSApplication.shared
    DemoContent.enabled = true
    let out = args[i + 1]
    func render(_ view: some View, _ size: CGSize, _ name: String, dark: Bool = false) {
        let host = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height)))
        host.frame = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                         styleMask: [.borderless], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
    }
    let notch = CGSize(width: 185, height: 32)
    func shelf(_ layout: ShelfLayout, keys: String = "", select: Int? = nil, name: String) {
        let saved = Settings.shared.layout
        Settings.shared.layout = layout
        let m = ShelfModel()
        m.items = DemoContent.items()
        m.iconSnapshot = DemoContent.icons(for: m.items)
        m.closedSize = notch; m.topInset = notch.height; m.open = true
        let natural = NSHostingView(rootView: ShelfContent(model: m, settings: Settings.shared).fixedSize().modifier(DarkIf(on: true))).fittingSize
        m.contentSize = natural; m.lockedSize = natural
        if !keys.isEmpty { m.keys = keys.map(String.init); m.searchFocused = true; m.lastTyped = Date() }
        m.selectedID = select.map { m.flat[$0].id } ?? m.flat.first?.id
        let size = CGSize(width: max(natural.width + 220, 820), height: natural.height + 70)
        render(ZStack(alignment: .top) { DemoBackdrop(notch: notch); ShelfRoot(model: m, settings: Settings.shared) }, size, name)
        Settings.shared.layout = saved
    }
    shelf(.grid, name: "shelf-grid")
    shelf(.list, select: 3, name: "shelf-list")
    shelf(.grid, keys: "vpn", name: "shelf-search-grid")
    render(AppearancePane(), CGSize(width: 560, height: 800), "settings-appearance")
    setenv("ALLMENUS_ONBOARDING_STEP", "0", 1)
    render(OnboardingView(done: {}), CGSize(width: 560, height: 480), "onboarding", dark: true)
    print("docs images written to \(out)")
    exit(0)
}
if args.contains("--route-test") {
    // Route judge on the real notch geometry of this Mac (built-in display), independent of which
    // display is active: for each start tile × destination, does the flying glyph ever overlap the notch?
    _ = NSApplication.shared
    guard let scr = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }), let notch = NotchTrigger.notchRect(on: scr) else { print("no notch"); exit(1) }
    let H = NSScreen.screens[0].frame.maxY
    func item(_ x: CGFloat, _ w: CGFloat, hidden: Bool) -> MenuExtra {
        MenuExtra(pid: 0, appName: "t", bundleID: nil, app: nil, element: AXUIElementCreateApplication(0), index: 0, title: "", detail: "",
                  frame: CGRect(x: x, y: H - scr.frame.maxY + 4.5, width: w, height: 24), hidden: hidden, hiddenHere: hidden,
                  captureRect: nil, captureDimmed: false)
    }
    let dests: [(String, MenuExtra)] = [
        ("visible, right of notch", item(notch.maxX + 56, 38, hidden: false)),
        ("visible, touching notch", item(notch.maxX + 1, 40, hidden: false)),
        ("visible, far right", item(scr.frame.maxX - 170, 167, hidden: false)),
        ("hidden behind notch", item(notch.minX + 70, 92, hidden: true)),
        ("hidden, left of notch", item(notch.minX - 460, 92, hidden: true))]
    let barBottom = scr.frame.maxY - scr.safeAreaInsets.top
    let starts = [CGPoint(x: notch.midX - 220, y: barBottom - 60), CGPoint(x: notch.midX, y: barBottom - 110), CGPoint(x: notch.midX + 220, y: barBottom - 160)]
    let glyph = CGSize(width: 24, height: 20)
    func hits(_ c0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ c3: CGPoint, quad: Bool) -> Int {
        var n = 0
        for i in 0...100 {
            let t = CGFloat(i) / 100, u = 1 - t
            let p = quad ? CGPoint(x: u*u*c0.x + 2*u*t*c1.x + t*t*c3.x, y: u*u*c0.y + 2*u*t*c1.y + t*t*c3.y)
                         : CGPoint(x: u*u*u*c0.x + 3*u*u*t*c1.x + 3*u*t*t*c2.x + t*t*t*c3.x, y: u*u*u*c0.y + 3*u*u*t*c1.y + 3*u*t*t*c2.y + t*t*t*c3.y)
            if notch.intersects(NSRect(x: p.x - glyph.width / 2, y: p.y - glyph.height / 2, width: glyph.width, height: glyph.height)) { n += 1 }
        }
        return n
    }
    var newTotal = 0, fails = 0
    for (name, it) in dests {
        let r = FlyTo.route(to: it, glyph: glyph)
        var newHits = 0, entryOK = true
        for p0 in starts {
            let p1 = CGPoint(x: r.landing.midX, y: r.landing.midY)
            let c = FlyTo.curve(from: p0, to: p1, barBottom: r.barBottom, intoBar: r.intoBar)
            if r.intoNotch {
                // Absorbed items must stay clear of the notch for the whole glide and enter it only
                // in the final vertical rise, from straight below (x within the notch).
                var early = 0
                for i in 0...100 {
                    let t = CGFloat(i) / 100, u = 1 - t
                    let p = CGPoint(x: u*u*u*p0.x + 3*u*u*t*c.0.x + 3*u*t*t*c.1.x + t*t*t*p1.x, y: u*u*u*p0.y + 3*u*u*t*c.0.y + 3*u*t*t*c.1.y + t*t*t*p1.y)
                    let inside = notch.intersects(NSRect(x: p.x - glyph.width / 2, y: p.y - glyph.height / 2, width: glyph.width, height: glyph.height))
                    if inside && t < 0.8 { early += 1 }
                    if inside && !(p.x > notch.minX && p.x < notch.maxX) { entryOK = false }
                }
                newHits += early
                if !notch.contains(p1) { entryOK = false }
            } else {
                newHits += hits(p0, c.0, c.1, p1, quad: false)
            }
        }
        newTotal += newHits
        if !entryOK { fails += 1 }
        let kind = r.intoNotch ? "absorbed into the notch" : (r.intoBar ? "rises into the bar" : "lands under the bar")
        print(String(format: "%-26@ %-24@ notch overlap during the glide: %d/303%@", name as NSString, kind as NSString, newHits,
                     r.intoNotch ? (entryOK ? " · enters from straight below, ends inside" : " · BAD ENTRY") : ""))
    }
    print("TOTAL glide overlap \(newTotal), bad entries \(fails)")
    exit(newTotal == 0 && fails == 0 ? 0 : 1)
}
if let i = args.firstIndex(of: "--render-notch"), i + 1 < args.count {
    // Off-screen render of the shelf as it looks under a 185×32 pt notch (no window, no focus change).
    _ = NSApplication.shared
    let m = ShelfModel()
    m.items = MenuExtras.enumerate(viewDisplay: NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }).map(MenuExtras.cgBounds))
    m.closedSize = CGSize(width: 185, height: 32); m.topInset = 32; m.open = true
    let env = ProcessInfo.processInfo.environment
    // Like the live shelf: size fixed at opening (no search), then the search applies inside it.
    m.lockedSize = NSHostingView(rootView: ShelfContent(model: m, settings: Settings.shared).fixedSize().modifier(DarkIf(on: true))).fittingSize
    if let q = env["AM_RENDER_KEYS"] { m.keys = q.map(String.init) }
    m.searchFocused = env["AM_RENDER_FOCUS"] != nil
    m.lastTyped = Date()
    m.selectedID = m.flat.first?.id
    let measure = NSHostingView(rootView: ShelfContent(model: m, settings: Settings.shared).fixedSize().modifier(DarkIf(on: true)))
    m.contentSize = measure.fittingSize
    let size = CGSize(width: m.contentSize.width + 120, height: m.contentSize.height + 40)
    // A fake menu bar strip behind it, to see that the body starts below the menu bar.
    let view = ZStack(alignment: .top) {
        Color(white: 0.93)
        Rectangle().fill(Color(red: 0.25, green: 0.45, blue: 0.75)).frame(height: 32)
        ShelfRoot(model: m, settings: Settings.shared)
    }.frame(width: size.width, height: size.height)
    MainActor.assumeIsolated {
        let r = ImageRenderer(content: view); r.scale = 2
        if let cg = r.cgImage { try! NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[i + 1])) }
    }
    exit(0)
}
if args.contains("--list") || args.contains("--selftest") || args.contains("--matte-test") || args.contains("--hangul-test") {
    _ = NSApplication.shared
    SelfTest.run(args)
    exit(0)
}
// Read the menu bar while AppKit starts: an opening follows in about a tenth of a second.
if PanelLink.active && !DemoContent.enabled && Notches.current != nil { ItemsCache.shared.prefetch(for: ItemsCache.displayUnderPointer()) }
let app = NSApplication.shared
if PanelLink.active { startMark("AppKit") }
let delegate = AppDelegate()
app.delegate = delegate
// AppKit makes an app that isn't started by LaunchServices, as the panel isn't, the front app when it has finished launching:
// every start of the panel took the keyboard from the app being typed in. An app that can't be in front isn't put there.
app.setActivationPolicy(PanelLink.active ? .prohibited : .accessory)
if PanelLink.active { delegate.startPanel() }
app.run()
