@preconcurrency import Cocoa

/// Judge for a shelf taller than the screen (`--scroll-bench`, with e.g. AM_DEMO_COUNT=33). Opens the list on the
/// MacBook display and checks, in order:
///  1. size: the shelf stops 40 pt above the bottom of the screen and its items scroll;
///  2. keyboard: ↓ through every item keeps the selected one fully in view, ↑ back to the first too;
///  3. search: typing starts at the top of the results;
///  4. trackpad: synthetic two-finger scrolling (phased, continuous events every 8 ms, as a trackpad sends) at the
///     middle of the items reaches the shelf (it never activates the app); frames drawn while it scrolls
///     (ScreenCaptureKit at up to 120 fps) and main-thread stalls; afterwards the selection is the item under the
///     resting pointer;
///  5. the ends: the pointer resting on the bottom end scrolls to the last item without selecting anything on the
///     way, stops when the pointer leaves the end, and the top end scrolls back.
/// Steps 4–5 move the real pointer (no clicks): hands off the mouse while it runs.
final class ScrollBench {
    private let shelf: ShelfController
    private let screen: NSScreen
    private let meter = FrameMeter()
    private let src = CGEventSource(stateID: .hidSystemState)
    private var failed = false
    private var origin = CGPoint.zero
    private var saved: ShelfLayout = .grid

    init?(shelf: ShelfController) {
        guard let s = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) else { return nil }
        self.shelf = shelf; self.screen = s
    }

    private func log(_ s: String) { print(s); fflush(stdout) }
    private func after(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
    private func check(_ ok: Bool, _ what: String) { if !ok { failed = true }; log("   \(ok ? "ok  " : "FAIL") \(what)") }
    private var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }
    private func move(_ p: CGPoint) {
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    func run() {
        origin = pointer
        let st = Settings.shared
        saved = st.layout
        st.layout = .list
        log("display: \(screen.localizedName) · \(DemoContent.enabled ? "\(DemoContent.count) demo items" : "this Mac's items") · style \(st.panelStyle.rawValue)")
        // Park the pointer below the shelf, where it selects nothing.
        let cg = MenuExtras.cgBounds(screen)
        move(CGPoint(x: cg.midX + 300, y: cg.maxY - 20))
        after(0.3) {
            self.shelf.forcedScreen = self.screen
            self.shelf.show(byHover: true)
            self.shelf.keepOpenForTest()
            self.after(1.8) { self.size() }
        }
    }

    private func finish() {
        CGWarpMouseCursorPosition(origin)
        shelf.close(animated: false)
        Settings.shared.layout = saved
        log(failed ? "RESULT FAIL" : "RESULT PASS")
        after(0.3) { exit(self.failed ? 1 : 0) }
    }

    // 1.
    private func size() {
        log("1. size")
        let c = shelf.contentScreenRectForTest, cg = MenuExtras.cgBounds(screen)
        log(String(format: "   content %.0f pt tall (most allowed %.0f), ends %.0f pt above the bottom of the screen; items scroll %.0f pt",
                   c.height, shelf.maxContentHeightForTest, cg.maxY - c.maxY, shelf.maxScrollOffsetForTest))
        check(c.maxY <= cg.maxY - 39.5, "the shelf ends at least 40 pt above the bottom of the screen")
        check(shelf.maxScrollOffsetForTest > 0, "the items scroll")
        keyboard()
    }

    // 2.
    private func keyboard() {
        log("2. keyboard")
        let n = shelf.flatForTest.count
        var outOfView = 0
        shelf.scrollForTest(to: 0)
        shelf.model.selectedID = shelf.flatForTest.first?.id
        var trail: [String] = []
        func step(_ k: Int, _ delta: Int, then: @escaping () -> Void) {
            guard k < n - 1 else { if ProcessInfo.processInfo.environment["AM_SCROLL_TRAIL"] != nil { self.log("      " + trail.joined(separator: " ")) }; trail = []; then(); return }
            shelf.moveSelectionForTest(delta)
            trail.append(shelf.model.selectedID ?? "-")
            after(0.24) {
                if let (a, v) = self.shelf.selectedAreaForTest, a.minY < v.minY - 0.5 || a.maxY > v.maxY + 0.5 {
                    outOfView += 1
                    self.log(String(format: "      %@ at %.0f–%.0f, view %.0f–%.0f", self.shelf.model.selectedID ?? "?", a.minY, a.maxY, v.minY, v.maxY))
                }
                step(k + 1, delta, then: then)
            }
        }
        step(0, 1) {
            self.check(outOfView == 0 && self.shelf.model.selectedID == self.shelf.flatForTest.last?.id,
                       "↓ to the last of \(n) items (at \(self.shelf.model.selectedID ?? "none"), last \(self.shelf.flatForTest.last?.id ?? "?")): each fully in view (\(outOfView) not), scrolled \(Int(self.shelf.scrollOffsetForTest)) of \(Int(self.shelf.maxScrollOffsetForTest)) pt")
            outOfView = 0
            step(0, -1) {
                self.check(outOfView == 0 && self.shelf.model.selectedID == self.shelf.flatForTest.first?.id && self.shelf.scrollOffsetForTest < 0.5,
                           "↑ back to the first: each fully in view (\(outOfView) not), back at the top")
                self.search()
            }
        }
    }

    // 3.
    private func search() {
        log("3. search")
        shelf.scrollForTest(to: shelf.maxScrollOffsetForTest / 2)
        after(0.1) {
            self.shelf.typeForTest("c")
            self.after(0.3) {
                self.check(self.shelf.scrollOffsetForTest < 0.5, "typing starts at the top of the results (scrolled \(Int(self.shelf.scrollOffsetForTest)) pt)")
                self.shelf.clearSearchForTest()
                // AM_SCROLL_NOPOINTER: stop before the steps that move the pointer.
                self.after(0.4) { if ProcessInfo.processInfo.environment["AM_SCROLL_NOPOINTER"] != nil { self.finish() } else { self.trackpad() } }
            }
        }
    }

    // 4.
    private func trackpad() {
        log("4. trackpad")
        guard let v = shelf.viewportScreenRectForTest else { check(false, "no scrolling area"); finish(); return }
        shelf.scrollForTest(to: 0)
        let p = CGPoint(x: v.midX + 60, y: v.midY)
        move(p)
        after(0.4) {
            self.meter.start(region: v, screen: self.screen) {
                self.after(0.4) {
                    let before = self.shelf.scrollOffsetForTest
                    var stalls: [Double] = []
                    var last = CACurrentMediaTime()
                    let dog = Timer(timeInterval: 0.002, repeats: true) { _ in
                        let now = CACurrentMediaTime()
                        if now - last > 0.008 { stalls.append((now - last) * 1000) }
                        last = now
                    }
                    RunLoop.main.add(dog, forMode: .common)
                    let t0 = CACurrentMediaTime()
                    FileHandle.standardError.write(String(format: "scrolling starts at %.3f\n", t0).data(using: .utf8)!)
                    // 1 s of two-finger scrolling down at 600 pt/s: began, changed every 8 ms, ended.
                    let q = DispatchQueue(label: "scrollbench")
                    let count = 120
                    for i in 0...count + 1 {
                        q.asyncAfter(deadline: .now() + Double(i) / 120) {
                            let phase: UInt32 = i == 0 ? 1 : i <= count ? 2 : 4   // began, changed, ended
                            let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: i > count ? 0 : -5, wheel2: 0, wheel3: 0)
                            e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                            e?.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
                            e?.location = p
                            e?.post(tap: .cghidEventTap)
                        }
                    }
                    self.after(1.3) {
                        dog.invalidate()
                        let moved = self.shelf.scrollOffsetForTest - before
                        self.check(abs(moved) > 100, String(format: "two-finger scrolling reaches the shelf: the items moved %.0f pt", moved))
                        self.check(moved > 0, "scrolling down shows the items further down")
                        self.log(self.meter.report("   scrolling", from: t0 + 0.05, to: t0 + 1.0))
                        self.log(String(format: "      main thread busy >8 ms: %d times (max %.0f ms), >16 ms: %d", stalls.count, stalls.max() ?? 0, stalls.filter { $0 > 16 }.count))
                        let under = self.shelf.itemUnderForTest(p)
                        // (Nothing under it, e.g. a section title: the selection stays.)
                        self.check(under == nil || self.shelf.model.selectedID == under,
                                   "after scrolling, the item under the resting pointer is selected (\(self.shelf.model.selectedID ?? "none"), under: \(under ?? "none"))")
                        self.meter.stop()
                        self.ends(v)
                    }
                }
            }
        }
    }

    // 5.
    private func ends(_ v: CGRect) {
        log("5. the ends")
        shelf.scrollForTest(to: 0)
        after(0.3) {
            let before = self.shelf.model.selectedID
            var changed = 0
            let sub = self.shelf.model.selection.$id.dropFirst().sink { _ in changed += 1 }
            let t0 = CACurrentMediaTime()
            self.move(CGPoint(x: v.midX, y: v.maxY - 6))
            func waitEnd(_ tries: Int) {
                let o = self.shelf.scrollOffsetForTest, m = self.shelf.maxScrollOffsetForTest
                if o < m - 0.5 && tries < 120 { self.after(0.05) { waitEnd(tries + 1) }; return }
                let dt = CACurrentMediaTime() - t0
                sub.cancel()
                self.check(o >= m - 0.5, String(format: "resting on the bottom end scrolls to the end: %.0f pt in %.1f s", m, dt))
                self.check(changed == 0, "nothing selected on the way (selection was \(before ?? "none"), \(changed) changes)")
                // Off the end: the scrolling stops, the item under the pointer is selected.
                let mid = CGPoint(x: v.midX + 60, y: v.midY)
                self.move(mid)
                self.after(0.1) {
                    let o1 = self.shelf.scrollOffsetForTest
                    self.after(0.4) {
                        let o2 = self.shelf.scrollOffsetForTest
                        self.check(abs(o2 - o1) < 0.5, "leaving the end stops the scrolling")
                        let under = self.shelf.itemUnderForTest(mid)
                        self.check(under == nil || self.shelf.model.selectedID == under, "the item under the pointer is selected again (\(under ?? "nothing under it"))")
                        self.move(CGPoint(x: v.midX, y: v.minY + 6))
                        func waitTop(_ tries: Int) {
                            if self.shelf.scrollOffsetForTest > 0.5 && tries < 120 { self.after(0.05) { waitTop(tries + 1) }; return }
                            self.check(self.shelf.scrollOffsetForTest <= 0.5, "resting on the top end scrolls back to the top")
                            self.finish()
                        }
                        waitTop(0)
                    }
                }
            }
            waitEnd(0)
        }
    }
}
