import Cocoa
import ScreenCaptureKit

/// Judge for switching grid ⇄ list while the shelf is open (`--layout-bench`). Opens the shelf on the
/// MacBook display (demo items), switches back and forth four times and, for each switch, reports the
/// frames really drawn (ScreenCaptureKit at up to 120 fps, as in --builtin-suite --fps), main-thread
/// stalls, and afterwards whether the shelf ended exactly as if it had been opened in that layout:
/// size equal to a fresh measurement, live content fully visible, no transition layer left.
/// `AM_LAYOUT_SNAP=1` switches the old way (setting changed, content replaced at once) for comparison;
/// `--layout-bench <folder>` also saves pictures of each switch at a few moments.
final class LayoutBench {
    private let shelf: ShelfController
    private let screen: NSScreen
    private let meter = FrameMeter()
    private let out: String?
    private let snap = ProcessInfo.processInfo.environment["AM_LAYOUT_SNAP"] != nil
    /// AM_LAYOUT_KEYS=1: switch as ⌘1 / ⌘2 would, without the pointer nearing the toggle (ready only if the shelf
    /// got it ready while idle). With AM_NO_IDLE_PREP=1 too: nothing ready at all, the worst case.
    private let keys = ProcessInfo.processInfo.environment["AM_LAYOUT_KEYS"] != nil
    private var failed = false

    init?(shelf: ShelfController, out: String?) {
        guard let s = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) else { return nil }
        self.shelf = shelf; self.screen = s; self.out = out
    }

    private func log(_ s: String) { print(s); fflush(stdout) }
    private func after(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }

    /// Below the menu bar around the notch, tall enough for the list.
    private var region: CGRect {
        let cg = MenuExtras.cgBounds(screen)
        let notch = NotchTrigger.notchRect(on: screen) ?? .zero
        let top = cg.minY + screen.safeAreaInsets.top
        return CGRect(x: max(cg.minX, notch.midX - 360), y: top, width: 720, height: min(720, cg.maxY - top)).intersection(cg)
    }

    func run() {
        let st = Settings.shared
        let saved = st.layout
        st.layout = .grid
        log("display: \(screen.localizedName), up to \(screen.maximumFramesPerSecond) Hz · switching \(snap ? "the old way (content replaced at once)" : keys ? "with the flight, by keyboard" : "with the flight") · style \(st.panelStyle.rawValue) · \(DemoContent.enabled ? "\(DemoContent.count) demo items" : "this Mac's items")")
        after(0.3) {
            self.shelf.forcedScreen = self.screen
            self.shelf.show(byHover: true)
            self.shelf.keepOpenForTest()
            self.after(1.8) {
                self.meter.start(region: self.region, screen: self.screen) {
                    self.after(0.6) {
                        self.step([.list, .grid, .list, .grid]) {
                            self.meter.stop()
                            self.shelf.close(animated: false)
                            st.layout = saved
                            self.log(self.failed ? "RESULT FAIL" : "RESULT PASS")
                            self.after(0.3) { exit(self.failed ? 1 : 0) }
                        }
                    }
                }
            }
        }
    }

    /// AM_SCROLL_FRACTION=0.5: before each switch, scroll that far and select the item at the middle of the view,
    /// then check that it keeps its place in view across the switch.
    private let scrollFraction = ProcessInfo.processInfo.environment["AM_SCROLL_FRACTION"].flatMap(Double.init)
    private var anchorBefore: (id: String, y: CGFloat)?

    private func step(_ left: [ShelfLayout], done: @escaping () -> Void) {
        guard let to = left.first else { done(); return }
        anchorBefore = nil
        if let f = scrollFraction, !snap {
            shelf.scrollForTest(to: shelf.maxScrollOffsetForTest * f)
            if let v = shelf.viewportScreenRectForTest, let id = shelf.itemUnderForTest(CGPoint(x: v.midX - 150, y: v.midY)) {
                shelf.model.selectedID = id
            }
            after(0.3) {
                if let a = self.shelf.anchorForTest, let y = self.shelf.viewportYForTest(a) { self.anchorBefore = (a, y) }
                self.log(String(format: "   scrolled %.0f of %.0f pt; anchor %@", self.shelf.scrollOffsetForTest, self.shelf.maxScrollOffsetForTest, self.anchorBefore?.id ?? "none"))
                self.shelf.prepareLayoutSwitchForTest()
                self.after(0.4) { self.switchNow(to, left, done) }
            }
            return
        }
        // A click comes after the pointer has neared the toggle, which measures the other layout ahead.
        if !snap && !keys { shelf.prepareLayoutSwitchForTest(); after(0.25) { self.switchNow(to, left, done) } } else { switchNow(to, left, done) }
    }

    private func switchNow(_ to: ShelfLayout, _ left: [ShelfLayout], _ done: @escaping () -> Void) {
        let from = Settings.shared.layout
        var stalls: [Double] = []
        var last = CACurrentMediaTime()
        let t = CACurrentMediaTime()
        let dog = Timer(timeInterval: 0.002, repeats: true) { _ in
            let now = CACurrentMediaTime()
            if now - last > 0.008 { stalls.append((now - last) * 1000) }
            last = now
        }
        RunLoop.main.add(dog, forMode: .common)
        if snap { Settings.shared.layout = to } else { shelf.switchLayout(to: to) }
        if let out {
            for ms in [0, 40, 90, 150, 250, 450] {
                after(Double(ms) / 1000) { self.capture("\(out)/\(from.rawValue)-to-\(to.rawValue)-\(String(format: "%03d", ms))ms.png") }
            }
        }
        after(0.65) {
            dog.invalidate()
            // The movement itself (the spring has 0.4 % of the way left at 0.4 s; later frames are sub-point settling).
            self.log(self.meter.report("\(from.rawValue) → \(to.rawValue)", from: t, to: t + 0.4))
            self.log(String(format: "      main thread busy >8 ms: %d times (max %.0f ms), >16 ms: %d", stalls.count, stalls.max() ?? 0, stalls.filter { $0 > 16 }.count))
            self.after(0.3) {
                let (laidOut, actual) = self.shelf.sizeCheck
                let mismatch = self.snap ? 0 : (self.shelf.preparedFramesMismatchForTest ?? -1)
                let ok = laidOut == actual && Settings.shared.layout == to && !self.shelf.layoutTransitionActiveForTest
                    && abs(self.shelf.presentedContentOpacity - 1) < 0.01 && mismatch == 0
                if !ok { self.failed = true }
                if let a = self.anchorBefore, let y = self.shelf.viewportYForTest(a.id) {
                    // Kept in place unless the new layout can't scroll that far (then as close as it can).
                    let o = self.shelf.scrollOffsetForTest, m = self.shelf.maxScrollOffsetForTest
                    let kept = abs(y - a.y) <= 1 || o < 0.5 || o > m - 0.5
                    if !kept { self.failed = true }
                    self.log(String(format: "      %@ anchor %@ at %.0f pt in view before, %.0f after (scrolled %.0f of %.0f)", kept ? "ok  " : "FAIL", a.id, a.y, y, o, m))
                }
                self.log("      \(ok ? "ok  " : "FAIL") ended as \(Settings.shared.layout.rawValue), size \(laidOut) (fresh \(actual)), content opacity \(self.shelf.presentedContentOpacity), transition left: \(self.shelf.layoutTransitionActiveForTest), frames prepared ahead that differ from the live layout: \(mismatch)")
                if let out = self.out, let (a, b) = self.shelf.lastLayoutPictures {
                    for (img, n) in [(a, "old"), (b, "new")] {
                        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/picture-\(to.rawValue)-\(n).png"))
                    }
                }
                self.after(0.2) { self.fidelity { self.step(Array(left.dropFirst()), done: done) } }
            }
        }
    }

    // MARK: Do the pictures look like the live content?

    /// The picture a layout change starts from (and, for the other layout, lands on) is made off screen. In the
    /// Liquid Glass style it could look different from the live content (vibrancy, materials), which would show as a
    /// jump at the start and the end of every change. So: picture the current layout as for a change, then film the
    /// live content, the picture in its place, and the live content again (the last pair is the noise floor: the
    /// desktop behind glass can change). Reported as the share of pixels that differ by more than 32 of 255.
    private func fidelity(_ next: @escaping () -> Void) {
        guard !snap else { next(); return }
        shelf.prepareLayoutSwitchForTest()
        func waitReady(_ tries: Int) {
            guard shelf.layoutSwitchReadyForTest || tries > 40 else { after(0.05) { waitReady(tries + 1) }; return }
            shelf.hideHighlightForTest(true)
            let rect = shelf.contentScreenRectForTest
            after(0.2) {
                self.grab(rect) { live in
                    guard self.shelf.showPreparedPictureForTest(true) else { self.log("      picture: not ready"); self.shelf.hideHighlightForTest(false); next(); return }
                    self.after(0.2) {
                        self.grab(rect) { pic in
                            _ = self.shelf.showPreparedPictureForTest(false)
                            self.after(0.2) {
                                self.grab(rect) { live2 in
                                    self.shelf.hideHighlightForTest(false)
                                    let layout = Settings.shared.layout.rawValue
                                    if let live, let pic, let live2 {
                                        let d = Self.diff(live, pic), floor = Self.diff(live, live2)
                                        self.log(String(format: "      picture vs live content (%@): %.2f %% of pixels differ (noise floor %.2f %%), mean difference %.2f / 255",
                                                        layout, d.share * 100, floor.share * 100, d.mean))
                                        if d.share - floor.share > 0.005 { self.failed = true; self.log("      FAIL the picture doesn't look like the live content") }
                                        if let out = self.out {
                                            for (img, n) in [(live, "live"), (pic, "picture"), (d.image, "diff")] {
                                                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/fidelity-\(layout)-\(n).png"))
                                            }
                                        }
                                    } else { self.log("      picture vs live content: capture failed") }
                                    next()
                                }
                            }
                        }
                    }
                }
            }
        }
        waitReady(0)
    }

    private func grab(_ rect: CGRect, _ done: @escaping (CGImage?) -> Void) {
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let d = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(CGPoint(x: rect.midX, y: rect.midY)) }) else {
                await MainActor.run { done(nil) }; return
            }
            let db = CGDisplayBounds(d.displayID)
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = rect.offsetBy(dx: -db.minX, dy: -db.minY)
            cfg.width = Int(rect.width) * 2; cfg.height = Int(rect.height) * 2
            cfg.showsCursor = false
            let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg)
            await MainActor.run { done(img) }
        }
    }

    /// Share of pixels whose largest channel difference is over 32, the mean difference, and a picture of where.
    static func diff(_ a: CGImage, _ b: CGImage) -> (share: Double, mean: Double, image: CGImage) {
        let w = min(a.width, b.width), h = min(a.height, b.height)
        func pixels(_ img: CGImage) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return buf
        }
        let pa = pixels(a), pb = pixels(b)
        var out = [UInt8](repeating: 0, count: w * h * 4)
        var over = 0, sum = 0
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let m = max(abs(Int(pa[i]) - Int(pb[i])), abs(Int(pa[i + 1]) - Int(pb[i + 1])), abs(Int(pa[i + 2]) - Int(pb[i + 2])))
            sum += m
            if m > 32 { over += 1 }
            let v = UInt8(min(255, m * 4))
            out[i] = v; out[i + 1] = 0; out[i + 2] = 0; out[i + 3] = 255
        }
        let ctx = CGContext(data: &out, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return (Double(over) / Double(w * h), Double(sum) / Double(w * h), ctx.makeImage()!)
    }

    private func capture(_ path: String) {
        let rect = region
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let d = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(CGPoint(x: rect.midX, y: rect.midY)) }) else { return }
            let db = CGDisplayBounds(d.displayID)
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = rect.offsetBy(dx: -db.minX, dy: -db.minY)
            cfg.width = Int(rect.width) * 2; cfg.height = Int(rect.height) * 2
            cfg.showsCursor = false
            if let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg) {
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}
