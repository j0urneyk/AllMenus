import Cocoa
import Combine
import ScreenCaptureKit
import CoreMedia

/// Outside judge for how the selection highlight follows the pointer (`--hover-bench`).
///
/// Moves the real pointer over the open shelf with synthetic mouse-moved events (no clicks, the
/// pointer stays inside the shelf) and films the rows with ScreenCaptureKit at up to 120 fps. Every
/// frame is reduced to where the highlight is: the centroid of the pixels that turned toward the
/// accent color since a frame without any selection. From the pointer log, the app's own selection
/// log and those centroids it reports, per pointer move:
///   - selection: event → the app's selectedID changes (input delivery + hover tracking)
///   - first: event → the first frame where the highlight moved (what the eye reads as response)
///   - half / settled: event → halfway / within 1 pt of the new row and staying there
///   - dropped frames while the highlight moves, and main-thread stalls
/// A plain AppKit window that moves a highlight layer instantly on mouseEntered is measured the same
/// way first: the floor of pointer → pixels on this machine.
final class HoverBench: NSObject, SCStreamOutput {
    struct Sample { var t: Double; var blue: Int; var b: CGPoint; var gray: Int; var g: CGPoint }
    struct Target {
        let name: String
        let capture: CGRect          // CG global points
        let cursor: [CGPoint]        // where the pointer goes for each item (CG)
        let hit: [CGRect]            // each item's hover area (CG)
        let ids: [String?]
    }
    enum Move { case step(from: Int, to: Int, at: Double), glide(speed: Double, from: Int, to: Int, start: Double, end: Double) }

    private let screen: NSScreen
    private let shelf: ShelfController
    private let lock = NSLock()
    private var samples: [Sample] = []
    private var base: (chroma: [Float], lum: [Float])?
    private var stream: SCStream?
    private var accent: (Float, Float, Float) = (0, 0, 1)
    private var region = CGRect.zero
    private let capQ = DispatchQueue(label: "hoverbench.capture", qos: .userInteractive)
    private let driveQ = DispatchQueue(label: "hoverbench.drive", qos: .userInteractive)
    private var posts: [(t: Double, p: CGPoint)] = []
    private var selections: [(t: Double, id: String?)] = []
    private var stalls: [Double] = []
    private var sub: AnyCancellable?
    private var userMoved = false
    private let src = CGEventSource(stateID: .hidSystemState)
    private var origin = CGPoint.zero
    private let steps: Int
    let only: String?
    private static let timebase: Double = { var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return Double(tb.numer) / Double(tb.denom) / 1e9 }()

    init?(shelf: ShelfController, only: String?, steps: Int = 8) {
        guard let s = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) else { return nil }
        screen = s; self.shelf = shelf; self.only = only; self.steps = steps
        let c = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
        let r = Float(c.redComponent), g = Float(c.greenComponent), b = Float(c.blueComponent), m = (r + g + b) / 3
        let v = (r - m, g - m, b - m), n = max(sqrtf(v.0 * v.0 + v.1 * v.1 + v.2 * v.2), 0.001)
        accent = (v.0 / n, v.1 / n, v.2 / n)
    }

    func log(_ s: String) { print(s); fflush(stdout) }
    private func after(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
    private var primaryH: CGFloat { NSScreen.screens[0].frame.maxY }
    private func cg(_ r: NSRect) -> CGRect { CGRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height) }

    func run() {
        origin = CGEvent(source: nil)?.location ?? .zero
        log("display: \(screen.localizedName), up to \(screen.maximumFramesPerSecond) Hz · accent \(NSColor.controlAccentColor)")
        let plan: [(String, (@escaping () -> Void) -> Void)] = [
            ("floor", { done in self.runFloor(tracking: false, done) }),
            ("floor-tracking", { done in self.runFloor(tracking: true, done) }),
            ("floor-spring", { done in self.runFloor(tracking: false, spring: true, done) }),
            ("list", { done in self.runShelf(.list, done) }),
            ("grid", { done in self.runShelf(.grid, done) }),
        ].filter { only == nil || $0.0 == only }
        func next(_ i: Int) {
            guard i < plan.count, !userMoved else { finish(); return }
            plan[i].1 { self.after(0.6) { next(i + 1) } }
        }
        next(0)
    }

    private func finish() {
        if userMoved { log("RESULT ABORTED: the pointer was moved by hand during the run") }
        CGWarpMouseCursorPosition(origin)
        after(0.3) { exit(self.userMoved ? 2 : 0) }
    }

    // MARK: floor: a layer moved instantly (no animation) when the pointer enters a row

    private final class FloorView: NSView {
        let hl = CALayer()
        var rows: [NSRect] = []
        var entered = 0
        var onEnter: ((Int) -> Void)?
        var monitors: [Any] = []
        override var isFlipped: Bool { true }
        /// tracking: AppKit tracking areas (what SwiftUI's onHover uses); otherwise the raw pointer stream, like the shelf.
        func setup(tracking: Bool) {
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            hl.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.3).cgColor
            hl.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
            hl.borderWidth = 1.5; hl.cornerRadius = 10; hl.isHidden = true
            layer?.addSublayer(hl)
            if tracking {
                for (i, r) in rows.enumerated() {
                    addTrackingArea(NSTrackingArea(rect: r, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: ["row": i]))
                }
            } else {
                var current = -1
                let moved: () -> Void = { [weak self] in
                    guard let self, let w = self.window else { return }
                    let p = self.convert(w.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
                    if let i = self.rows.firstIndex(where: { $0.contains(p) }), i != current { current = i; self.enter(i) }
                }
                monitors = [NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { _ in moved() },
                            NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { e in moved(); return e }].compactMap { $0 }
            }
        }
        func teardown() { monitors.forEach(NSEvent.removeMonitor); monitors = [] }
        override func mouseEntered(with e: NSEvent) {
            guard let i = e.trackingArea?.userInfo?["row"] as? Int else { return }
            enter(i)
        }
        /// Glide with a Core Animation spring (run by the render server) instead of jumping.
        var spring = false
        func enter(_ i: Int) {
            entered += 1
            onEnter?(i)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            if spring && !hl.isHidden {
                let from = hl.presentation()?.position ?? hl.position
                let a = CASpringAnimation(perceptualDuration: 0.14, bounce: 0)
                a.keyPath = "position"
                a.fromValue = NSValue(point: from)
                a.toValue = NSValue(point: CGPoint(x: rows[i].midX, y: rows[i].midY))
                a.duration = a.settlingDuration
                hl.add(a, forKey: "glide")
            }
            hl.isHidden = false; hl.frame = rows[i]
            CATransaction.commit()
        }
    }

    private final class FloorPanel: NSPanel { override var canBecomeKey: Bool { true } }

    private func runFloor(tracking: Bool, spring: Bool = false, _ done: @escaping () -> Void) {
        let n = steps, w: CGFloat = 440, h = CGFloat(n) * 40 + 20
        let f = screen.frame
        let win = FloorPanel(contentRect: NSRect(x: f.midX - w / 2, y: f.maxY - 80 - h, width: w, height: h),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        win.level = .popUpMenu
        let v = FloorView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        v.rows = (0..<n).map { NSRect(x: 10, y: 10 + CGFloat($0) * 40, width: 420, height: 38) }
        win.contentView = v
        v.spring = spring
        v.setup(tracking: tracking)
        win.orderFrontRegardless()
        let wf = cg(win.frame)
        let t = Target(name: "floor: layer \(spring ? "glides (Core Animation spring 0.14 s)" : "moved at once"), rows found by \(tracking ? "AppKit tracking areas" : "the pointer stream")", capture: wf.insetBy(dx: 4, dy: 4),
                       cursor: v.rows.map { CGPoint(x: wf.minX + $0.minX + 120, y: wf.minY + $0.midY) },
                       hit: v.rows.map { CGRect(x: wf.minX + $0.minX, y: wf.minY + $0.minY, width: $0.width, height: $0.height) },
                       ids: (0..<n).map { String($0) })
        v.onEnter = { [weak self] i in self?.selections.append((CACurrentMediaTime(), String(i))) }
        measure(t, glides: spring) { v.teardown(); win.orderOut(nil); done() }
    }

    // MARK: the shelf

    private func runShelf(_ layout: ShelfLayout, _ done: @escaping () -> Void) {
        let st = Settings.shared
        let saved = st.layout
        st.layout = layout
        park()
        after(0.3) {
            self.shelf.forcedScreen = self.screen
            self.shelf.show(byHover: true)
            self.shelf.keepOpenForTest()
            self.after(1.8) {
                self.log("   \(self.shelf.geometryForTest)")
                let items = Array(self.shelf.flatForTest.prefix(self.steps))
                var cursor: [CGPoint] = [], hit: [CGRect] = []
                for it in items {
                    guard let r = self.shelf.tileScreenRectForTest(it.id) else { continue }
                    let c = self.cg(r)
                    if layout == .list {
                        // List frames hold the icon column; the row is 420 × 38 starting 10 pt left of it.
                        let row = CGRect(x: c.minX - 10, y: c.midY - 19, width: 420, height: 38)
                        hit.append(row); cursor.append(CGPoint(x: c.maxX + 90, y: c.midY))
                    } else {
                        hit.append(c); cursor.append(CGPoint(x: c.midX, y: c.midY))
                    }
                }
                guard hit.count == items.count, hit.count >= 3 else {
                    self.log("RESULT FAIL: no item frames (\(hit.count))"); self.shelf.close(animated: false); st.layout = saved; done(); return
                }
                let cap = hit.reduce(hit[0]) { $0.union($1) }.insetBy(dx: -6, dy: -6)
                let t = Target(name: "shelf · \(layout.rawValue) · animation \(st.effectiveAnimation.rawValue)", capture: cap,
                               cursor: cursor, hit: hit, ids: items.map(\.id))
                self.sub = self.shelf.model.selection.$id.dropFirst().sink { [weak self] id in self?.selections.append((CACurrentMediaTime(), id)) }
                self.measure(t, glides: true) {
                    self.log("   shelf window was key at the end: \(NSApp.keyWindow?.windowNumber == self.shelf.windowNumber) · app active: \(NSApp.isActive)")
                    self.sub = nil
                    self.shelf.close(animated: false)
                    st.layout = saved
                    self.after(0.4, done)
                }
            }
        }
    }

    /// Pointer below the shelf area, where nothing is hovered.
    private func park() {
        let f = cg(screen.frame)
        post(CGPoint(x: f.midX, y: f.maxY - 60))
    }

    private func post(_ p: CGPoint) {
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        posts.append((CACurrentMediaTime(), p))
    }

    // MARK: one target: film, drive, analyse

    private func measure(_ t: Target, glides: Bool, done: @escaping () -> Void) {
        lock.lock(); samples = []; base = nil; lock.unlock()
        posts = []; selections = []; stalls = []
        region = t.capture
        park()
        startStream(t.capture) {
            // Main-thread watchdog: a 2 ms timer; a late tick = the main thread was busy that long.
            var last = CACurrentMediaTime()
            let dog = Timer(timeInterval: 0.002, repeats: true) { _ in
                let now = CACurrentMediaTime()
                if now - last > 0.008 { self.stalls.append((now - last) * 1000) }
                last = now
            }
            RunLoop.main.add(dog, forMode: .common)
            // The script: step down through every item and back up, then glides at three speeds.
            let n = t.cursor.count, hold = 0.42
            var moves: [Move] = []
            var time = 0.3
            moves.append(.step(from: -1, to: 0, at: time)); time += hold + 0.25
            for i in 1..<n { moves.append(.step(from: i - 1, to: i, at: time)); time += hold }
            for i in stride(from: n - 2, through: 0, by: -1) { moves.append(.step(from: i + 1, to: i, at: time)); time += hold }
            moves.append(.step(from: 0, to: min(n - 1, 4), at: time)); time += hold        // a jump over several rows
            moves.append(.step(from: min(n - 1, 4), to: 0, at: time)); time += hold
            if glides {
                for speed in [150.0, 500.0, 1500.0] {
                    for (a, b) in [(0, n - 1), (n - 1, 0)] {
                        let len = self.pathLength(t, a, b)
                        moves.append(.glide(speed: speed, from: a, to: b, start: time, end: time + len / speed))
                        time += len / speed + 0.6
                    }
                }
            }
            self.drive(t, moves, total: time + 0.2) {
                dog.invalidate()
                self.after(0.3) {
                    self.stream?.stopCapture { _ in }
                    self.stream = nil
                    self.analyse(t, moves)
                    done()
                }
            }
        }
    }

    private func pathLength(_ t: Target, _ a: Int, _ b: Int) -> Double {
        let idx = a <= b ? Array(a...b) : Array((b...a).reversed())
        var len = 0.0
        for k in 1..<idx.count { len += hypot(t.cursor[idx[k]].x - t.cursor[idx[k - 1]].x, t.cursor[idx[k]].y - t.cursor[idx[k - 1]].y) }
        return len
    }

    private func pointOnPath(_ t: Target, _ a: Int, _ b: Int, _ s: Double) -> CGPoint {
        let idx = a <= b ? Array(a...b) : Array((b...a).reversed())
        var left = s
        for k in 1..<idx.count {
            let p = t.cursor[idx[k - 1]], q = t.cursor[idx[k]]
            let d = hypot(q.x - p.x, q.y - p.y)
            if left <= d { let f = d > 0 ? left / d : 1; return CGPoint(x: p.x + (q.x - p.x) * f, y: p.y + (q.y - p.y) * f) }
            left -= d
        }
        return t.cursor[idx.last!]
    }

    /// Posts pointer moves from a background queue at 120 Hz (like a trackpad), only when the point changes.
    private func drive(_ t: Target, _ moves: [Move], total: Double, done: @escaping () -> Void) {
        let t0 = CACurrentMediaTime() + 0.05
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: driveQ)
        var lastPosted: CGPoint?, prevPosted: CGPoint?
        var strikes = 0
        timer.schedule(deadline: .now() + 0.05, repeating: 1.0 / 120, leeway: .microseconds(200))
        timer.setEventHandler { [self] in
            let now = CACurrentMediaTime() - t0
            // Moved by hand: the pointer is somewhere else than where we put it, twice in a row.
            // The window server may not have applied the newest event or two yet: allow a few moves of slack.
            if let lp = lastPosted, let cur = CGEvent(source: nil)?.location,
               hypot(cur.x - lp.x, cur.y - lp.y) > max(4, 3 * hypot(lp.x - (prevPosted ?? lp).x, lp.y - (prevPosted ?? lp).y)) {
                strikes += 1
                if strikes >= 3 { userMoved = true; DispatchQueue.main.async { self.log("   pointer at \(cur), expected \(lp)") } }
            } else { strikes = 0 }
            if now > total || userMoved { timer.cancel(); DispatchQueue.main.async(execute: done); return }
            var p: CGPoint?
            for m in moves {
                switch m {
                case let .step(_, to, at) where now >= at: p = t.cursor[to]
                case let .glide(speed, a, b, start, end) where now >= start:
                    p = now >= end ? t.cursor[b] : pointOnPath(t, a, b, (now - start) * speed)
                default: break
                }
            }
            guard let p, p != lastPosted else { return }
            let e = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
            // Like a real device: the event carries how far the pointer moved.
            if let lp = lastPosted {
                e?.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - lp.x).rounded()))
                e?.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - lp.y).rounded()))
            }
            e?.post(tap: .cghidEventTap)
            let stamp = CACurrentMediaTime()
            let jump = lastPosted.map { hypot(p.x - $0.x, p.y - $0.y) > 20 } ?? true
            DispatchQueue.main.async {
                self.posts.append((stamp, p))
                // AM_BENCH_POLL: a window hit-test after each jump, which makes the window server deliver tracking-area
                // events more reliably (for comparing with the tracking-area path; costs the main thread a few ms).
                if jump && self.poll { _ = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) }
            }
            prevPosted = lastPosted
            lastPosted = p
        }
        // Script times are relative to t0; keep them absolute for the analysis.
        scriptStart = t0
        timer.resume()
    }
    private var scriptStart: Double = 0
    let poll = ProcessInfo.processInfo.environment["AM_BENCH_POLL"] != nil

    // MARK: capture

    private func startStream(_ rect: CGRect, ready: @escaping () -> Void) {
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let d = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(CGPoint(x: rect.midX, y: rect.midY)) }) else {
                await MainActor.run { self.log("RESULT FAIL: no display to capture (Screen Recording permission?)"); exit(1) }
                return
            }
            let db = CGDisplayBounds(d.displayID)
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = rect.offsetBy(dx: -db.minX, dy: -db.minY)
            cfg.width = Int(rect.width); cfg.height = Int(rect.height)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 120)
            cfg.queueDepth = 8
            cfg.showsCursor = false
            let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg, delegate: nil)
            try? s.addStreamOutput(self, type: .screen, sampleHandlerQueue: capQ)
            try? await s.startCapture()
            await MainActor.run {
                self.stream = s
                self.after(0.5, ready)
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = atts.first, let raw = info[.status] as? Int, raw == SCFrameStatus.complete.rawValue,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let t = (info[.displayTime] as? UInt64).map { Double($0) * Self.timebase } ?? CACurrentMediaTime()
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let baseAddr = CVPixelBufferGetBaseAddress(pb) else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        let px = baseAddr.assumingMemoryBound(to: UInt8.self)
        let step = 2
        let sx = Double(region.width) / Double(w), sy = Double(region.height) / Double(h)
        let (ar, ag, ab) = accent
        lock.lock(); let b0 = base; lock.unlock()
        if b0 == nil {
            var ch: [Float] = [], lu: [Float] = []
            for y in stride(from: 0, to: h, by: step) {
                let row = px + y * bpr
                for x in stride(from: 0, to: w, by: step) {
                    let B = Float(row[x * 4]), G = Float(row[x * 4 + 1]), R = Float(row[x * 4 + 2]), m = (R + G + B) / 3
                    ch.append((R - m) * ar + (G - m) * ag + (B - m) * ab); lu.append(m)
                }
            }
            lock.lock(); base = (ch, lu); lock.unlock()
            return
        }
        let (bch, blu) = b0!
        var nb = 0, bx = 0.0, by = 0.0, ng = 0, gx = 0.0, gy = 0.0, i = 0
        for y in stride(from: 0, to: h, by: step) {
            let row = px + y * bpr
            for x in stride(from: 0, to: w, by: step) {
                let B = Float(row[x * 4]), G = Float(row[x * 4 + 1]), R = Float(row[x * 4 + 2]), m = (R + G + B) / 3
                let c = (R - m) * ar + (G - m) * ag + (B - m) * ab
                if c - bch[i] > 14 { nb += 1; bx += Double(x); by += Double(y) }
                else if m - blu[i] > 8 { ng += 1; gx += Double(x); gy += Double(y) }
                i += 1
            }
        }
        func pt(_ x: Double, _ y: Double, _ n: Int) -> CGPoint {
            n == 0 ? .zero : CGPoint(x: region.minX + x / Double(n) * sx, y: region.minY + y / Double(n) * sy)
        }
        let s = Sample(t: t, blue: nb, b: pt(bx, by, nb), gray: ng, g: pt(gx, gy, ng))
        lock.lock(); samples.append(s); lock.unlock()
    }

    // MARK: analysis

    private func median(_ a: [Double]) -> Double { a.isEmpty ? .nan : a.sorted()[a.count / 2] }
    private func p90(_ a: [Double]) -> Double { a.isEmpty ? .nan : a.sorted()[min(a.count - 1, Int(Double(a.count) * 0.9))] }
    private func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    private func analyse(_ t: Target, _ moves: [Move]) {
        lock.lock(); let ss = samples.filter { $0.blue > 30 }; let all = samples; lock.unlock()
        let period = 1.0 / Double(max(screen.maximumFramesPerSecond, 60))
        log("")
        log("== \(t.name): \(all.count) frames filmed, \(posts.count) pointer events, \(selections.count) selection changes")
        guard ss.count > 5 else { log("   too few frames with a highlight — nothing to analyse"); return }
        /// What was on screen at time x: the last frame at or before it.
        func shown(at x: Double) -> Sample? { ss.last { $0.t <= x } }
        func absT(_ rel: Double) -> Double { scriptStart + rel }
        // The real event time of a step: the first posted event at or after the scripted time.
        func eventTime(_ rel: Double) -> Double { posts.first { $0.t >= absT(rel) - 0.002 }?.t ?? absT(rel) }

        /// Which item the app had selected at time x.
        func selected(at x: Double) -> String? { selections.last { $0.t <= x }?.id }
        // Where the highlight rests on each item: the frame on screen just before the pointer moves on,
        // if the app had that item selected then (a hover the app never saw tells nothing about rest positions).
        var rest: [Int: CGPoint] = [:]
        let stepList = moves.compactMap { m -> (Int, Int, Double)? in if case let .step(a, b, at) = m { return (a, b, at) }; return nil }
        for (k, s) in stepList.enumerated() {
            let end = k + 1 < stepList.count ? eventTime(stepList[k + 1].2) : eventTime(s.2) + 0.42
            if selected(at: end) == t.ids[s.1], let f = shown(at: end - 0.001) { rest[s.1] = f.b }
        }
        var missed = 0, render: [Double] = []

        var sel: [Double] = [], first: [Double] = [], half: [Double] = [], settle: [Double] = [], over: [Double] = [], drops = 0, moving = 0
        var grayLead: [Double] = []
        var rows: [String] = []
        for (k, s) in stepList.enumerated() where s.0 >= 0 {
            let te = eventTime(s.2)
            let end = k + 1 < stepList.count ? eventTime(stepList[k + 1].2) : te + 0.42
            // The app must have seen both the previous hover and this one.
            guard let tSel = selections.first(where: { $0.t >= te - 0.001 && $0.t <= te + 0.3 && $0.id == t.ids[s.1] })?.t else { missed += 1; continue }
            guard selected(at: te - 0.001) == t.ids[s.0], let A = rest[s.0], let B = rest[s.1] else { continue }
            let win = ss.filter { $0.t > te && $0.t < end }
            let ab = CGPoint(x: B.x - A.x, y: B.y - A.y), L2 = Double(ab.x * ab.x + ab.y * ab.y)
            guard L2 > 4 else { continue }
            func prog(_ p: CGPoint) -> Double { Double((p.x - A.x) * ab.x + (p.y - A.y) * ab.y) / L2 }
            let tFirst = win.first { prog($0.b) > 0.03 }?.t
            let tHalf = win.first { prog($0.b) >= 0.5 }?.t
            var tSettle: Double?
            for f in win.reversed() { if dist(f.b, B) <= 1.0 { tSettle = f.t } else { break } }
            let maxP = win.map { prog($0.b) }.max() ?? 0
            sel.append((tSel - te) * 1000)
            if let x = tFirst { render.append((x - tSel) * 1000) }
            if let x = tFirst { first.append((x - te) * 1000) }
            if let x = tHalf { half.append((x - te) * 1000) }
            if let x = tSettle { settle.append((x - te) * 1000) }
            over.append(max(0, maxP - 1) * sqrt(L2))
            if let a = tFirst, let b = tSettle, b > a {
                let mv = all.filter { $0.t >= a && $0.t <= b }
                moving += mv.count
                for i in 1..<max(mv.count, 1) where mv[i].t - mv[i - 1].t > period * 1.5 { drops += 1 }
            }
            // The hover tint (gray) reaching the new row before the highlight is halfway: two highlights at once.
            let tGray = all.first { $0.t > te && $0.t < end && $0.gray > 30 && abs($0.g.y - B.y) < 12 }?.t
            if let g = tGray, let h = tHalf, h > g { grayLead.append((h - g) * 1000) }
            rows.append(String(format: "   step %d→%d (%3.0f pt): selection %@ · first %@ · half %@ · settled %@ · overshoot %.1f pt",
                               s.0, s.1, sqrt(L2), ms(Optional(tSel), te), ms(tFirst, te), ms(tHalf, te), ms(tSettle, te), max(0, maxP - 1) * sqrt(L2)))
        }
        rows.forEach(log)
        log(String(format: "   STEPS (%d measured, %d hovers the app never saw) median / p90 ms from the pointer event: selection %.0f / %.0f · first move %.0f / %.0f · halfway %.0f / %.0f · settled %.0f / %.0f",
                   first.count, missed, median(sel), p90(sel), median(first), p90(first), median(half), p90(half), median(settle), p90(settle)))
        log(String(format: "   RENDER selection change → first pixel moved: median %.0f ms, p90 %.0f ms", median(render), p90(render)))
        log(String(format: "   STEPS overshoot median %.1f pt, max %.1f pt · frames while moving %d, late (>1.5 frames) %d · hover tint ahead of highlight: %d of %d steps, median %.0f ms",
                   median(over), over.max() ?? 0, moving, drops, grayLead.count, first.count, median(grayLead)))

        // Glides: how far behind the pointer the highlight runs, as a time lag, and how long it takes to settle after the pointer stops.
        for m in moves {
            guard case let .glide(speed, a, b, start, end) = m else { continue }
            let t0 = absT(start), t1 = absT(end)
            let win = ss.filter { $0.t >= t0 && $0.t <= t1 + 0.6 }
            // Which item the pointer was over at time x (the last one it was inside), from the posted events.
            func target(_ x: Double) -> CGPoint? {
                guard let p = posts.last(where: { $0.t <= x })?.p else { return nil }
                if let i = t.hit.firstIndex(where: { $0.insetBy(dx: 0, dy: -1).contains(p) }) { return rest[i] }
                return nil
            }
            var best = (lag: 0.0, err: Double.infinity)
            for lagMs in stride(from: 0.0, through: 400.0, by: 4.0) {
                var e = 0.0, n = 0
                for f in win where f.t <= t1 + 0.3 { if let c = target(f.t - lagMs / 1000) { e += dist(f.b, c); n += 1 } }
                if n > 0, e / Double(n) < best.err { best = (lagMs, e / Double(n)) }
            }
            var gapToPointer: [Double] = []
            for f in win where f.t <= t1 { if let p = posts.last(where: { $0.t <= f.t })?.p { gapToPointer.append(abs(Double(f.b.y - p.y))) } }
            var tSettle: Double?
            if let B = rest[b] { for f in win.reversed() { if dist(f.b, B) <= 1.0 { tSettle = f.t } else { break } } }
            let mv = all.filter { $0.t >= t0 && $0.t <= (tSettle ?? t1) }
            var late = 0
            for i in 1..<max(mv.count, 1) where mv[i].t - mv[i - 1].t > period * 1.5 { late += 1 }
            log(String(format: "   GLIDE %4.0f pt/s %d→%d: highlight lags the pointer by %3.0f ms (residual %.1f pt) · mean distance to pointer %.0f pt · settled %@ after the pointer stopped · %d frames, %d late",
                       speed, a, b, best.lag, best.err, gapToPointer.isEmpty ? .nan : gapToPointer.reduce(0, +) / Double(gapToPointer.count),
                       ms(tSettle, t1), mv.count, late))
        }
        let big = stalls.filter { $0 > 16 }
        log(String(format: "   main thread busy >8 ms: %d times (max %.0f ms), >16 ms: %d", stalls.count, stalls.max() ?? 0, big.count))
    }

    private func ms(_ x: Double?, _ ref: Double) -> String { x.map { String(format: "%3.0f ms", ($0 - ref) * 1000) } ?? "  —   " }
}
