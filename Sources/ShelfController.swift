import Cocoa
import SwiftUI
import Combine
import QuartzCore

extension Notification.Name {
    /// An app was shown or hidden in the menu bar: lists of items are out of date.
    static let menuBarSwitched = Notification.Name("allmenus.menuBarSwitched")
}

final class ShelfWindow: NSPanel {
    var keyHandler: ((NSEvent) -> Bool)?
    var onKeyChange: ((Bool) -> Void)?
    override func becomeKey() { super.becomeKey(); onKeyChange?(true) }
    override func resignKey() { super.resignKey(); onKeyChange?(false) }
    /// Off until there is a reason to take the keyboard: opened by the shortcut or a click, clicked, or the pointer is over
    /// the shelf. (AppKit gives the keyboard to any window that can have it when it sees fit.)
    var mayTakeKeyboard = false
    override var canBecomeKey: Bool { mayTakeKeyboard }
    /// While the app is launching it can't have the keyboard (see main.swift): it takes it when that is done.
    var launching = PanelLink.active
    func takeKeyboard() { mayTakeKeyboard = true; if !launching { makeKey() } }
    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown || e.type == .rightMouseDown { mayTakeKeyboard = true }
        super.sendEvent(e)
    }
    // Allowed to sit over the menu bar, so the panel can grow out of the notch.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func keyDown(with e: NSEvent) { if keyHandler?(e) != true { super.keyDown(with: e) } }
    /// ⌘ pressed: ⌘1 / ⌘2 may follow (used to get a layout change ready while the second key comes).
    var onCommandDown: (() -> Void)?
    override func flagsChanged(with e: NSEvent) {
        if e.modifierFlags.contains(.command) { onCommandDown?() }
        super.flagsChanged(with: e)
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Owns the shelf window: where it appears, the open/close morph, keyboard, and auto-dismiss.
///
/// The morph runs entirely in Core Animation: the outline is one CGPath (ShelfPath) whose
/// closed and open forms have identical structure, so the render server interpolates it at the
/// display's refresh rate (up to 120 Hz) without touching the main thread or SwiftUI layout.
final class ShelfController: NSObject {
    let model = ShelfModel()
    private let window: ShelfWindow
    private let root = FlippedView()
    private let fill = CAShapeLayer()                 // notch style: black body + shadow
    private let glass = NSVisualEffectView()          // glass style: blurred body…
    private let glassMask = CAShapeLayer()            // …cut to the same outline
    private let glassRim = CAShapeLayer()
    /// The content (SwiftUI). Made when first needed: a panel just started for an opening shows a picture first.
    private var hostView: NSHostingView<AnyView>?
    private var host: NSHostingView<AnyView> {
        if let h = hostView { return h }
        let h = NSHostingView(rootView: AnyView(EmptyView()))
        h.sizingOptions = []
        h.wantsLayer = true
        clip.addSubview(h, positioned: .below, relativeTo: nil)
        hostView = h
        return h
    }
    /// The picture of the last shelf, over the content until that is there (see goLive).
    private var cover: CALayer?
    /// Holds the content and is masked by the same outline as the body, so while the shelf morphs out
    /// of the notch the content shows only inside it (otherwise the fading-in content, already laid
    /// out at full size, shows over the desktop outside the still-small body).
    private let clip = FlippedView()
    private let contentMask = CAShapeLayer()
    private lazy var measurer = NSHostingView(rootView: AnyView(EmptyView()))

    private var outsideMonitor: Any?
    private var rightMonitor: Any?
    private var hoverMonitors: [Any] = []
    private var exitTimer: Timer?
    private var outsideSince: Date?
    private var openedByHover = false
    private var screen: NSScreen?
    private var anchorX: CGFloat = 0
    private var subs = Set<AnyCancellable>()
    private var closing = false
    var onSettings: (() -> Void)?
    /// Tests: open on this screen regardless of where the pointer is.
    var forcedScreen: NSScreen?
    /// Recording: show() stops after putting the closed shelf on screen and leaves the opening
    /// morph here, so a capture can be running before anything moves.
    var holdMorphForRecording = false
    private(set) var pendingMorph: (() -> Void)?
    /// Time from trigger to the window being on screen, for --measure.
    private(set) var lastShowLatency: TimeInterval = 0

    private let margin: CGFloat = 44
    // Experiment switches for the frame-rate investigation (environment variables, tests only).
    private let exp = ProcessInfo.processInfo.environment
    /// Tests/film: the shelf is drawn where nobody sees it (all but one transparent point past the edge of the display), and
    /// neither the pointer, clicks nor the keyboard have to do with it.
    private var offstage: Bool { exp["AM_OFFSTAGE"] != nil }
    private var expNoShadow: Bool { exp["AM_NOSHADOW"] != nil }
    private var expNoContent: Bool { exp["AM_NOCONTENT"] != nil }
    private var expKeepOrdered: Bool { exp["AM_KEEPORDERED"] != nil }
    // Geometry of the current session (y-down, window coordinates).
    private var neckW: CGFloat = 0, neckH: CGFloat = 0, bodyTop: CGFloat = 0
    private var closedBodyW: CGFloat = 0
    private var bodyW: CGFloat = 0, bodyBottom: CGFloat = 0
    private var cx: CGFloat { root.bounds.width / 2 }

    override init() {
        window = ShelfWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                             styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        super.init()
        window.level = .popUpMenu
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        window.keyHandler = { [weak self] in self?.handleKey($0) ?? false }
        window.acceptsMouseMovedEvents = true

        root.wantsLayer = true
        root.layer?.masksToBounds = false
        window.contentView = root

        fill.fillColor = NSColor.black.cgColor
        fill.shadowColor = NSColor.black.cgColor
        fill.shadowOpacity = 0.45
        fill.shadowRadius = 22
        fill.shadowOffset = CGSize(width: 0, height: 10)
        root.layer?.addSublayer(fill)

        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.mask = glassMask
        glass.isHidden = true
        root.addSubview(glass)
        glassRim.fillColor = nil
        glassRim.strokeColor = NSColor.white.withAlphaComponent(0.22).cgColor
        glassRim.lineWidth = 1
        root.layer?.addSublayer(glassRim)

        clip.wantsLayer = true
        contentMask.fillColor = NSColor.black.cgColor
        clip.layer?.mask = contentMask
        root.addSubview(clip)

        model.onPick = { [weak self] in self?.pick($0) }
        window.onKeyChange = { [weak self] key in
            guard let self else { return }
            if key {
                // Shown as focused only once macOS lets the shelf keep the keyboard (see checkMouseExit).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.window.isKeyWindow else { return }
                    self.model.lastTyped = Date()
                    self.model.searchFocused = true
                }
            } else {
                self.model.searchFocused = false
                // Taken back right after the shelf asked for it: macOS doesn't let an app take the keyboard on a mere
                // pointer move. Don't ask again during this opening (a click in the shelf still gives it the keyboard).
                if let t = self.keyAskedAt, Date().timeIntervalSince(t) < 0.6 { self.keyRefused = true }
            }
        }
        // Clicking the search box gives the shelf the keyboard (e.g. after opening it by hovering the notch).
        model.onFocusSearch = { [weak self] in
            guard let self else { return }
            self.openedByHover = false
            self.window.takeKeyboard()
        }
        model.onAction = { [weak self] item, action in
            guard let self else { return }
            withAnimation(.easeOut(duration: 0.12)) { self.model.actionsFor = nil }
            switch action {
            case .open: self.pick(item)
            case .pin: Settings.shared.togglePinned(item.cacheKey)
            // The shelf stays open: the item shows its progress there, and the list is read again when done.
            case .hide, .show: Self.switchApp(item, on: action == .show, display: self.screen.map(MenuExtras.cgBounds))
            case .quit: Self.quitApp(item, display: self.screen.map(MenuExtras.cgBounds))
            }
        }
        NotificationCenter.default.addObserver(forName: .menuBarSwitched, object: nil, queue: .main) { [weak self] n in
            guard let self, self.model.open, let items = n.object as? [MenuExtra], !DemoContent.enabled else { return }
            self.model.items = items
            self.prepared = nil
            self.model.iconSnapshot.merge(Dictionary(items.compactMap { i in (IconCache.shared.cached(i) ?? IconCache.fallback(i)).map { (i.id, $0) } },
                                                     uniquingKeysWith: { a, _ in a })) { old, _ in old }
            self.relayout(animated: true)
        }
        model.onSettings = { [weak self] in
            self?.close(animated: false)
            self?.onSettings?()
        }
        // Settings changed while open (layout, labels, grouping…): re-measure. Searching never
        // re-measures: results change inside the size the shelf opened with.
        Settings.shared.objectWillChange.sink { [weak self] in
            self?.settingsGeneration += 1
            DispatchQueue.main.async {
                guard let self else { return }
                if self.skipSettingsRelayout { self.skipSettingsRelayout = false; return }   // switchLayout did it
                self.prepared = nil
                self.model.objectWillChange.send()
                self.relayout(animated: true)
            }
        }.store(in: &subs)
        model.onLayout = { [weak self] in self?.switchLayout(to: $0) }
        model.selection.$id.sink { [weak self] _ in self?.lastSelectionChange = CACurrentMediaTime() }.store(in: &subs)
        // A new search starts at the top of its results.
        model.$query.removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.scroll(to: 0, animated: false) }
        }.store(in: &subs)
        // ⌘1 / ⌘2: get the layout change ready as soon as ⌘ goes down (the digit comes 100 ms or more later).
        window.onCommandDown = { [weak self] in
            guard let self, Settings.shared.effectiveAnimation == .full else { return }
            self.prepareLayoutSwitch()
        }
    }

    /// Pays the one-time costs (SwiftUI layout of the shelf, the window's first appearance) at launch,
    /// invisibly, so the first real opening is as smooth as every later one.
    func prewarm() {
        guard !model.open else { return }
        let display = NSScreen.main.map(MenuExtras.cgBounds)
        model.items = DemoContent.enabled ? DemoContent.items() : ItemsCache.shared.items(for: display)
        host.rootView = content()
        _ = measure()
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.setFrame(NSRect(x: -4000, y: -4000, width: 600, height: 300), display: true)
        window.orderFrontRegardless()
        CATransaction.flush()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, !self.model.open else { return }
            self.window.orderOut(nil)
            self.window.alphaValue = 1
            self.window.ignoresMouseEvents = false
        }
    }

    /// The app has finished launching, and can have the keyboard.
    func launched() {
        window.launching = false
        if model.open, window.mayTakeKeyboard { window.takeKeyboard() }
    }

    var isOpen: Bool { model.open }
    var isBusy: Bool { model.open || closing || staged }
    var windowNumber: Int { window.windowNumber }

    /// Opens the shelf, or closes one that is open. One that just opened by resting on the notch is meant by the click: it stays.
    func notchClicked() {
        guard model.open else { return show(byHover: false) }
        if Date().timeIntervalSince(openedAt) > 0.5 { close(animated: true) } else { openedByHover = false; window.takeKeyboard() }
    }

    func toggle() { model.open ? close(animated: true) : show(byHover: false) }

    private func content(layout: ShelfLayout? = nil) -> AnyView {
        content(layout: layout, size: nil)
    }
    private func content(layout: ShelfLayout?, size: CGSize?) -> AnyView {
        AnyView(ShelfContent(model: model, settings: Settings.shared, layoutOverride: layout, sizeOverride: size).id(Settings.shared.language).fixedSize().modifier(DarkIf(on: !model.glass)))
    }

    /// Measures the content for the model as it is *now*. A fresh view identity each time: reusing
    /// the old one let SwiftUI answer with the size from before the latest model change (e.g. the
    /// filtered "rex" results right after the search was cleared on reopening — the panel came out
    /// sized for one item while showing all of them).
    /// The tallest the content may be: the panel reaches down to 40 pt above the bottom of the screen. Taller
    /// content scrolls (the items between header and footer).
    private var maxContentHeight: CGFloat {
        guard let scr = screen ?? forcedScreen ?? NSScreen.main else { return .greatestFiniteMagnitude }
        return scr.frame.height - 40 - (model.glass ? neckH : 0)
    }
    private func fit(_ s: CGSize) -> CGSize { CGSize(width: s.width, height: min(s.height, maxContentHeight)) }

    private var measureGeneration = 0
    private func measure(_ layout: ShelfLayout? = nil) -> CGSize {
        measureGeneration += 1
        measurer.rootView = AnyView(content(layout: layout).environment(\.recordsFrames, false).id(measureGeneration))
        measurer.layoutSubtreeIfNeeded()
        return fit(measurer.fittingSize)
    }

    /// A layout change, made ready ahead when the pointer heads for the toggle: pictures of the current and the
    /// other layout (without the selection highlight) and where everything is in each, from copies of the content
    /// laid out off screen, plus the other layout's size. Laying out and drawing takes 30–80 ms of the main thread;
    /// done ahead, the click only has to start the animation. Valid while the items, the search and the settings
    /// stay as they are.
    private struct PreparedLayout {
        let layout: ShelfLayout, query: String, size: CGSize
        /// The scroll position the pictures were made for: the current one, and where the other layout will be
        /// scrolled so that the anchor item (the selected one, or the first in view) stays where it is in view.
        var oldOffset: CGFloat = 0, newOffset: CGFloat = 0
        var anchor: String?
        /// Whether the other layout scrolls (only then does the anchor, and so the selection, matter).
        var anchorMatters = false
        var old: Picture?
        var new: Picture?
    }

    /// A picture of the content (as drawn by cacheDisplay, in its own color space: drawn again into another, such as an
    /// IOSurface in sRGB, the orange and red dots came out visibly different) and where everything is in it.
    struct Picture {
        let image: CGImage
        let frames: [String: CGRect]
        var contents: Any { image }
    }
    private var prepared: PreparedLayout?

    /// A copy of the shelf content in an off-screen window, to be pictured.
    private final class OffscreenCopy {
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: false)
        var frames: [String: CGRect] = [:]
        init() { window.contentView = host }
        func load(_ view: some View, size: CGSize, appearance: NSAppearance) {
            frames = [:]
            window.appearance = appearance
            window.setContentSize(size)
            host.frame = NSRect(origin: .zero, size: size)
            host.rootView = AnyView(view
                .environment(\.edgeSource, edges)
                .environment(\.frameSink, { [weak self] id, f in self?.frames[id] = f })
                .environment(\.showsSelection, false))
            host.layoutSubtreeIfNeeded()
        }
        var scroller: NSScrollView? { ShelfController.findScrollView(host) }
        /// How far the copy's items can scroll.
        var maxOffset: CGFloat {
            guard let sv = scroller, let doc = sv.documentView else { return 0 }
            return max(0, doc.frame.height - sv.contentView.bounds.height)
        }
        /// The copy's own "more above / below" (its chevrons), set for the offset it is pictured at.
        let edges = ShelfSelection()
        func picture(offset: CGFloat) -> Picture? {
            host.layoutSubtreeIfNeeded()
            if let sv = scroller {
                sv.contentView.scroll(to: NSPoint(x: 0, y: offset))
                sv.reflectScrolledClipView(sv.contentView)
            }
            let above = offset > 0.5, below = offset < maxOffset - 0.5
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { edges.moreAbove = above; edges.moreBelow = below }
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard var img = rep.cgImage else { return nil }
            // The live scroll view fades its ends with a Core Animation mask, which cacheDisplay doesn't draw.
            if (above || below), let v = frames["#viewport"], let faded = Self.fade(img, viewport: v, size: host.bounds.size, above: above, below: below) { img = faded }
            return Picture(image: img, frames: frames)
        }

        /// The same fade as ShelfController.fadeEnds, drawn into a picture.
        static func fade(_ img: CGImage, viewport v: CGRect, size: CGSize, above: Bool, below: Bool) -> CGImage? {
            let s = CGFloat(img.width) / max(size.width, 1), w = img.width, h = img.height
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setBlendMode(.destinationOut)
            let band = ScrollEdges.band * s
            // CG's y goes up: the top of the content is at the height of the image.
            let top = CGFloat(h) - v.minY * s, bottom = CGFloat(h) - v.maxY * s
            let x0 = v.minX * s, x1 = v.maxX * s
            guard let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1]) else { return nil }
            if above {
                ctx.saveGState(); ctx.clip(to: CGRect(x: x0, y: top - band, width: x1 - x0, height: band))
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: top - band), options: [])
                ctx.restoreGState()
            }
            if below {
                ctx.saveGState(); ctx.clip(to: CGRect(x: x0, y: bottom, width: x1 - x0, height: band))
                ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: bottom), end: CGPoint(x: 0, y: bottom + band), options: [])
                ctx.restoreGState()
            }
            return ctx.makeImage()
        }
    }
    private lazy var copies = (old: OffscreenCopy(), new: OffscreenCopy())

    private var prepGeneration = 0
    private var prepWaiters: [() -> Void] = []

    /// Gets the other layout ready in five short steps, one per run-loop turn (measure, lay out each copy, picture
    /// each copy: 5–50 ms each instead of 60–100 ms at once), then runs whatever waits for it.
    private func prepareLayoutSwitch(then: (() -> Void)? = nil) {
        let current = Settings.shared.layout
        let other: ShelfLayout = current == .grid ? .list : .grid
        guard model.open, !closing else { return }
        if let p = prepared, preparedValid(p, for: other) {
            if p.new != nil { then?() } else if let then { prepWaiters.append(then) }
            return
        }
        if let then { prepWaiters.append(then) }
        prepGeneration += 1
        let generation = prepGeneration, query = model.query, offset = model.scrollOffset, selected = model.selectedID
        let look = window.effectiveAppearance
        var size = CGSize.zero
        let steps: [() -> Void] = [
            { size = self.measure(other); self.prepared = PreparedLayout(layout: other, query: query, size: size, oldOffset: offset) },
            { self.copies.old.load(self.content(layout: current, size: self.model.contentSize).id(generation), size: self.model.contentSize, appearance: look) },
            { self.copies.new.load(self.content(layout: other, size: size).id(generation), size: size, appearance: look) },
            // Frames arrive once SwiftUI has run the copies' onAppear handlers: by now, a turn later.
            { self.prepared?.old = self.copies.old.picture(offset: offset) },
            {
                // Keep the anchor item where it is in view: the selected one if in view, else the first in view.
                let oldRaw = self.copies.old.frames, newRaw = self.copies.new.frames
                let anchor = self.anchorItem(raw: oldRaw, offset: offset, selected: selected)
                var newOffset: CGFloat = 0
                if let a = anchor, let fo = oldRaw[a], let fn = newRaw[a] {
                    newOffset = min(max(0, fn.minY - (fo.minY - offset)), self.copies.new.maxOffset)
                }
                self.prepared?.anchor = anchor
                self.prepared?.anchorMatters = self.copies.new.maxOffset > 0.5
                self.prepared?.newOffset = newOffset
                self.prepared?.new = self.copies.new.picture(offset: newOffset)
            },
        ]
        func run(_ k: Int) {
            guard generation == prepGeneration, model.open, !closing, Settings.shared.layout == current, model.query == query,
                  abs(model.scrollOffset - offset) < 0.5 else { return }
            let t = CACurrentMediaTime()
            steps[k]()
            if exp["AM_TIMING"] != nil { FileHandle.standardError.write(String(format: "prepare step %d: %.1f ms at %.3f\n", k, (CACurrentMediaTime() - t) * 1000, t).data(using: .utf8)!) }
            // The next step after a frame's worth of time: queued at once, the steps ran back to back as one block
            // (the run loop commits drawing only when it is about to wait).
            if k + 1 < steps.count { DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { run(k + 1) } } else {
                let waiters = prepWaiters; prepWaiters = []
                waiters.forEach { $0() }
            }
        }
        run(0)
    }

    /// A prepared change still fits what is on screen: same search, same scroll position, same anchor.
    private func preparedValid(_ p: PreparedLayout, for layout: ShelfLayout) -> Bool {
        p.layout == layout && p.query == model.query && abs(p.oldOffset - model.scrollOffset) < 0.5
            && (p.new == nil || !p.anchorMatters || p.anchor == anchorItem(raw: model.selection.frames, offset: model.scrollOffset, selected: model.selectedID))
    }

    /// The item a layout change keeps in place: the selected one if it is in view, else the first one in view.
    private func anchorItem(raw: [String: CGRect], offset: CGFloat, selected: String?) -> String? {
        guard let v = raw["#viewport"] else { return selected }
        let inView: (CGRect) -> Bool = { f in f.maxY - offset > 0 && f.minY - offset < v.height }
        if let s = selected, let f = raw[s], inView(f) { return s }
        return raw.filter { !$0.key.hasPrefix("#") && !$0.key.hasPrefix("~") && inView($0.value) }.min { $0.value.minY < $1.value.minY || ($0.value.minY == $1.value.minY && $0.value.minX < $1.value.minX) }?.key
    }

    /// Gets the other layout ready while nothing happens (pointer resting, no typing, nothing animating), so a
    /// switch by ⌘1 / ⌘2, or a click from a pointer that didn't pass near the toggle, starts at once too.
    private var lastPointerMove: CFTimeInterval = 0
    /// Arrow keys moving the selection count as activity too.
    private var lastSelectionChange: CFTimeInterval = 0
    private func prepareWhenIdle() {
        guard exp["AM_NO_IDLE_PREP"] == nil, model.open, !closing, transitionLayer == nil, Settings.shared.effectiveAnimation == .full,
              Date().timeIntervalSince(openedAt) > 2.5, Date().timeIntervalSince(model.lastTyped) > 0.4,
              CACurrentMediaTime() - lastPointerMove > 0.2, CACurrentMediaTime() - lastScroll > 0.2,
              CACurrentMediaTime() - lastSelectionChange > 0.4, prepWaiters.isEmpty else { return }
        let other: ShelfLayout = Settings.shared.layout == .grid ? .list : .grid
        if let p = prepared, preparedValid(p, for: other) { return }
        prepareLayoutSwitch()
    }

    // MARK: Getting ready and showing

    /// What the content and the window are laid out for. While it stays the same, nothing has to be laid out again.
    private struct Look: Equatable {
        struct Item: Equatable { let id, key, label, name: String; let hidden, off, mono: Bool; let picture: CGSize }
        var screen = CGRect.zero, notch: CGRect?, bar: CGFloat = 0, neck = false, settings = 0
        var items: [Item] = []
    }
    private var ready: Look?
    private var settingsGeneration = 0
    /// The window is on screen already, laid out, closed to the size of the notch and fully transparent.
    private var staged = false
    private var stagedAt: CFTimeInterval = 0
    private var stagedSettings = 0

    /// An opening may follow (the pointer is on the notch, the shortcut's modifiers are down): reads the menu bar, lays the
    /// shelf out and puts its window up, invisible. Opening then only has to start the animation.
    func getReady() {
        guard !model.open, !closing else { return }
        guard !DemoContent.enabled else { stage(); return }
        let display = ItemsCache.displayUnderPointer()
        // Started just for this: the items were asked for first thing (see main.swift) and are about there.
        let starting = !NSApp.isRunning
        if starting { stage() }
        ItemsCache.shared.prefetch(for: display, maxAge: 1) { [weak self] in
            guard let self else { return }
            if !starting { self.stage() }
            // Pictures as they are now. Arriving after the opening, they replace the old ones in place.
            IconCache.shared.refresh(ItemsCache.shared.items(for: display, maxAge: 30), maxAge: 5) { [weak self] changed in
                if changed { self?.takeNewPictures() }
            }
        }
    }

    private func stage() {
        guard !model.open, !closing else { return }
        let scr = targetScreen()
        if !coverUp(on: scr) { prepareShow(on: scr) }
        stagedSettings = settingsGeneration
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.mayTakeKeyboard = false
        window.orderFrontRegardless()
        CATransaction.flush()
        staged = true
        stagedAt = CACurrentMediaTime()
        startMark("staged")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if let self, CACurrentMediaTime() - self.stagedAt > 4.9 { self.standDown() }
        }
        // No opening right away (a long hover delay): time to make the real thing.
        if cover != nil, exp["AM_KEEP_COVER"] == nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in if self?.model.open == false { self?.goLiveOnceRead() } } }
    }

    /// No opening followed.
    func standDown() {
        guard staged, !model.open else { return }
        staged = false
        window.orderOut(nil)
        dropCover()
    }

    private func targetScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        if offstage { return NSScreen.screens.first { $0.safeAreaInsets.top > 0 }! }
        return forcedScreen ?? NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func currentPictures(_ items: [MenuExtra]) -> [String: IconImage] {
        DemoContent.enabled ? DemoContent.icons(for: items) : Dictionary(items.compactMap { i in
            (IconCache.shared.cached(i) ?? IconCache.fallback(i)).map { (i.id, $0) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Where the shelf grows from on this screen. Returns what of that the layout depends on.
    private func takePlace(on scr: NSScreen) -> Look {
        screen = scr
        let st = Settings.shared
        let notch = NotchTrigger.notchRect(on: scr)
        let barH = max(scr.frame.maxY - scr.visibleFrame.maxY, scr.safeAreaInsets.top, NSStatusBar.system.thickness)
        byNotch = st.placement == .notch && notch != nil
        anchorX = byNotch ? notch!.midX : NSEvent.mouseLocation.x
        let glassy = st.panelStyle == .glass, closed = byNotch ? notch!.size : .zero, inset = notch?.height ?? barH
        if model.glass != glassy { model.glass = glassy }
        if model.topInset != inset { model.topInset = inset }
        if model.closedSize != closed { model.closedSize = closed }
        // Geometry: a neck as wide as the notch (none in glass style or without a notch).
        neckW = (!glassy && byNotch) ? notch!.width : 0
        neckH = glassy ? barH + 6 : inset
        bodyTop = neckH
        fill.isHidden = glassy
        glass.isHidden = !glassy
        glassRim.isHidden = !glassy
        if expNoShadow { fill.shadowOpacity = 0 }
        return Look(screen: scr.frame, notch: notch, bar: barH, neck: byNotch, settings: settingsGeneration)
    }
    private var byNotch = true

    private func takeSize(_ cs: CGSize) {
        bodyW = cs.width
        bodyBottom = model.glass ? neckH + cs.height : cs.height
        closedBodyW = neckW > 0 ? neckW : min(cs.width, 140)
    }

    /// Lays the content out for the menu bar as it is now. Next to nothing to do when it already is.
    private func layOut(_ place: Look, _ marks: inout [(String, CFTimeInterval)]) -> CGSize {
        let items = DemoContent.enabled ? DemoContent.items() : ItemsCache.shared.items(for: screen.map(MenuExtras.cgBounds))
        marks.append(("items", CACurrentMediaTime()))
        let pictures = currentPictures(items)
        var look = place
        look.items = items.map { i in
            Look.Item(id: i.id, key: i.cacheKey, label: i.shortName, name: i.displayName, hidden: i.hiddenHere, off: i.notInBar,
                      mono: pictures[i.id]?.mono ?? false, picture: pictures[i.id]?.image.size ?? .zero)
        }
        marks.append(("pictures", CACurrentMediaTime()))
        if !model.keys.isEmpty { model.keys = [] }
        model.selectedID = nil
        prepared = nil
        if look == ready {
            // Same layout: only what isn't seen (positions in the menu bar) and the pictures may be newer.
            model.renewItems(items)
            if pictures.contains(where: { model.iconSnapshot[$0.key]?.image !== $0.value.image }) {
                model.iconSnapshot = pictures
                model.objectWillChange.send()
            }
            scroll(to: 0, animated: false)
            return model.contentSize
        }
        model.items = items
        model.iconSnapshot = pictures
        model.lockedSize = nil
        // Measured in the very view that is shown, laid out once instead of twice. A new identity each time: it starts
        // from nothing, with a new scroll view, at the top.
        measureGeneration += 1
        host.rootView = AnyView(content().id(measureGeneration))
        scroller = nil
        model.scrollOffset = 0
        host.sizingOptions = [.intrinsicContentSize]   // (without it the view gives no size)
        host.layoutSubtreeIfNeeded()
        let cs = fit(host.fittingSize)
        host.sizingOptions = []
        host.isHidden = expNoContent
        model.contentSize = cs
        model.lockedSize = cs
        ready = look
        marks.append(("measure", CACurrentMediaTime()))
        return cs
    }

    /// The closed shelf, laid out and in place.
    private func prepareShow(on scr: NSScreen) {
        var marks: [(String, CFTimeInterval)] = [("start", CACurrentMediaTime())]
        dropCover()
        takeSize(layOut(takePlace(on: scr), &marks))
        place(on: scr)
        setShape(Settings.shared.effectiveAnimation == .full ? closedPath() : openPath())
        marks.append(("place", CACurrentMediaTime()))
        log("ready \(Int(bodyW))x\(Int(bodyBottom))", marks)
    }

    // MARK: The last look, while the real one is being made

    private func lookKey(_ p: Look) -> String {
        let st = Settings.shared
        return ["\(p.screen) \(p.notch ?? .zero) \(p.bar) \(p.neck) \(screen?.backingScaleFactor ?? 2)", "\(st.panelStyle) \(st.layout) \(st.iconStyle) \(st.showLabels) \(st.groupHidden)",
                (Localization.bundle.bundlePath as NSString).lastPathComponent, st.panelStyle == .glass ? NSApp.effectiveAppearance.name.rawValue : "",
                st.hiddenKeys.joined(separator: ","), st.pinnedKeys.joined(separator: ","), st.order.joined(separator: ","),
                DemoContent.enabled ? "demo \(DemoContent.count)" : "", Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""].joined(separator: "|")
    }
    private func lookDigest() -> String {
        LastLook.digest((ready?.items ?? []).map { "\($0.label)|\($0.name)|\($0.key)|\($0.hidden)|\($0.off)|\($0.mono)|\($0.picture)" },
                        model.items.compactMap { model.iconSnapshot[$0.id]?.image })
    }

    /// In a process that has shown nothing yet: puts the last look in place instead of laying the shelf out.
    private func coverUp(on scr: NSScreen) -> Bool {
        guard hostView == nil, let last = LastLook.load() else { return cover != nil }
        let p = takePlace(on: scr)
        guard last.key == lookKey(p) else { return false }
        takeSize(last.size)
        model.contentSize = last.size
        place(on: scr)
        dropCover()
        let c = CALayer()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        c.contents = last.image
        c.contentsGravity = .resize
        c.frame = contentFrame(last.size)
        clip.layer?.addSublayer(c)
        cover = c
        coverDigest = last.digest
        setShape(Settings.shared.effectiveAnimation == .full ? closedPath() : openPath())
        CATransaction.commit()
        return true
    }
    private var coverDigest = ""

    private func dropCover() {
        guard let c = cover else { return }
        cover = nil
        CATransaction.begin(); CATransaction.setDisableActions(true)
        c.removeFromSuperlayer()
        hostView?.layer?.opacity = 1
        CATransaction.commit()
    }

    /// Goes live as soon as the menu bar has been read; until then the main thread stays free.
    private func goLiveOnceRead() {
        guard !DemoContent.enabled else { return goLive() }
        ItemsCache.shared.prefetch(for: screen.map(MenuExtras.cgBounds), maxAge: 6) { [weak self] in self?.goLive() }
    }

    /// Lays the real shelf out under the picture (which goes on opening meanwhile: the window server moves it) and lets it
    /// take over. If the menu bar has changed since, the shelf glides to its new size and the picture fades.
    private func goLive(at once: Bool = false) {
        guard let c = cover, let scr = screen, !closing else { return }
        if ready == nil || hostView == nil {
            var marks: [(String, CFTimeInterval)] = [("start", CACurrentMediaTime())]
            let was = CGSize(width: bodyW, height: model.contentSize.height)
            let cs = layOut(takePlace(on: scr), &marks)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            host.layer?.opacity = 0
            if cs == was { host.frame = contentFrame(cs) }
            else if model.open { let dx = reshape(to: cs); c.frame.origin.x += dx }
            else { takeSize(cs); place(on: scr); setShape(closedPath()); c.frame = contentFrame(was) }
            CATransaction.commit()
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            attachScroller()
            log("live", marks)
        }
        let same = lookDigest() == coverDigest
        let swap = { [weak self] in
            guard let self, self.cover === c, !self.closing else { return }
            self.cover = nil
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.host.layer?.opacity = 1
            if same || once { c.removeFromSuperlayer() }
            else {
                // Only the picture fades, over the real thing: what is the same in both (nearly all of it, when a clock has
                // moved on) doesn't get fainter on the way.
                CATransaction.setCompletionBlock { c.removeFromSuperlayer() }
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 1; a.toValue = 0; a.duration = 0.1
                c.opacity = 0; c.add(a, forKey: "swap")
            }
            CATransaction.commit()
            startMark(same ? "live, the same" : "live, changed")
        }
        // Drawn first: a view's layers get their contents in the next turns of the run loop.
        if once { swap() } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.035, execute: swap) }
    }

    /// Keeps a picture of the shelf as it is now for the next start, if it isn't the one that is kept already.
    private func remember() {
        guard PanelLink.active, !model.open, !closing, let scr = targetScreenForMemory, cover == nil else { return }
        if !staged { prepareShow(on: scr) }
        guard let p = ready else { return }
        let key = lookKey(p), digest = lookDigest(), size = model.contentSize
        if let last = LastLook.load(), last.key == key, last.digest == digest { return }
        prepGeneration += 1
        let generation = prepGeneration
        copies.old.load(content(layout: Settings.shared.layout, size: size).id(generation), size: size, appearance: window.effectiveAppearance)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, generation == self.prepGeneration, let pic = self.copies.old.picture(offset: 0) else { return }
            LastLook.save(LastLook.Shelf(image: pic.image, size: size, key: key, digest: digest))
            startMark("remembered")
        }
    }
    /// The display with the notch: where openings start.
    private var targetScreenForMemory: NSScreen? { NSScreen.screens.first { $0.safeAreaInsets.top > 0 } }

    /// Once at the start of All Menus: nothing has been shown yet, but the first opening should be as quick as any.
    func rememberSoon() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.remember() } }

    private func contentFrame(_ s: CGSize) -> CGRect { CGRect(x: cx - s.width / 2, y: model.glass ? neckH : 0, width: s.width, height: s.height) }

    /// The window's place for the current geometry.
    private func place(on scr: NSScreen) {
        if !byNotch { anchorX = NSEvent.mouseLocation.x }
        let w = max(bodyW, neckW) + 2 * margin, h = bodyBottom + margin
        var x = anchorX - w / 2
        x = min(max(x, scr.frame.minX - margin + 6), scr.frame.maxX - w + margin - 6)
        if offstage { x = NSScreen.screens.first { $0.safeAreaInsets.top > 0 }!.frame.maxX - 1 }
        window.setFrame(NSRect(x: x, y: scr.frame.maxY - h, width: w, height: h), display: false)
        root.frame = NSRect(origin: .zero, size: NSSize(width: w, height: h))
        glass.frame = root.bounds
        clip.frame = root.bounds; contentMask.frame = clip.bounds
        hostView?.frame = contentFrame(model.contentSize)
    }

    /// Pictures captured while the shelf is open replace the ones it opened with, except where the size differs: that
    /// would move the other items under the pointer (they come with the next opening).
    private func takeNewPictures() {
        guard model.open, !DemoContent.enabled else {
            if staged { stage() }
            return
        }
        var changed = false
        for (id, new) in currentPictures(model.items) {
            guard let old = model.iconSnapshot[id], old.image !== new.image, old.mono == new.mono,
                  abs(old.image.size.width - new.image.size.width) < 0.6, abs(old.image.size.height - new.image.size.height) < 0.6 else { continue }
            model.iconSnapshot[id] = new; changed = true
        }
        if changed { prepared = nil; model.objectWillChange.send() }
    }

    private func log(_ what: String, _ marks: [(String, CFTimeInterval)]) {
        guard exp["AM_TIMING"] != nil else { return }
        var line = String(format: "%.1f \(what):", marks[0].1 * 1000)
        for i in 1..<marks.count { line += String(format: " %@ %.1f ms ·", marks[i].0, (marks[i].1 - marks[i - 1].1) * 1000) }
        FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
    }

    func show(byHover: Bool) {
        guard !model.open else { return }
        let t0 = CACurrentMediaTime()
        var marks: [(String, CFTimeInterval)] = [("start", t0)]
        let scr = targetScreen()
        // Reopened while still closing: the window is up, but not at rest.
        let wasStaged = staged && !closing && screen === scr && stagedSettings == settingsGeneration && t0 - stagedAt < 5
        closing = false
        if wasStaged { if !byNotch { place(on: scr); setShape(Settings.shared.effectiveAnimation == .full ? closedPath() : openPath()) } }
        else { prepareShow(on: scr) }
        staged = false
        marks.append(("prepare", CACurrentMediaTime()))
        openedByHover = byHover
        window.mayTakeKeyboard = false
        keyRefused = false
        keyAskedAt = nil
        model.open = true
        openedAt = Date()

        let start = { [weak self] in
            guard let self, self.model.open, !self.closing else { return }
            self.unfold()
        }
        let mode = Settings.shared.effectiveAnimation
        window.ignoresMouseEvents = offstage
        if offstage { keepOpenForTest(); forcedScreen = scr }
        window.alphaValue = 1
        if !wasStaged { window.orderFrontRegardless() }
        switch mode {
        case .full:
            // The window has to be on screen at its closed, notch-sized state (invisible under the notch) before the morph
            // starts, so the first-frame cost of a newly shown window is paid before anything moves. Staged, it is.
            if holdMorphForRecording { CATransaction.flush(); pendingMorph = start }
            else if wasStaged { start() }
            else { CATransaction.flush(); DispatchQueue.main.async(execute: start) }
        case .reduced: fadeWindow(in: true)
        case .off: break
        }
        CATransaction.flush()
        marks.append(("shown", CACurrentMediaTime()))
        lastShowLatency = CACurrentMediaTime() - t0
        // Opened on purpose (hotkey, click) → take the keyboard for search and arrows right away.
        // Opened by the pointer brushing the notch → don't steal typing; take the keyboard only
        // once the pointer is actually over the shelf (see checkMouseExit).
        if !byHover { window.takeKeyboard() }
        marks.append(("key", CACurrentMediaTime()))
        installMonitors()
        marks.append(("monitors", CACurrentMediaTime()))
        log(wasStaged ? "show (staged)" : "show", marks)
        DispatchQueue.main.async { [weak self] in
            if self?.cover != nil { self?.goLiveOnceRead() } else { self?.attachScroller() }
            Settings.shared.tap(.levelChange)
            NotificationCenter.default.post(name: .shelfDidOpen, object: nil)
        }
    }

    private func openPath() -> CGPath {
        ShelfPath.make(cx: cx, neckWidth: neckW, neckHeight: neckH, bodyWidth: bodyW, bodyBottom: bodyBottom)
    }

    private func closedPath() -> CGPath {
        ShelfPath.make(cx: cx, neckWidth: neckW, neckHeight: neckH, bodyWidth: closedBodyW, bodyBottom: bodyTop)
    }

    /// The notch dropped a little, still narrow: a pose the outline passes through, the way the Dynamic Island grows.
    private func dropPath(_ most: CGFloat = 58) -> CGPath {
        let drop = min(most, (bodyBottom - bodyTop) * 0.4)
        return ShelfPath.make(cx: cx, neckWidth: neckW, neckHeight: neckH,
                              bodyWidth: max(neckW, closedBodyW) + 26, bodyBottom: bodyTop + drop)
    }

    /// The open outline, `by` points too big on every side: where the opening overshoots to.
    private func overPath(_ by: CGFloat) -> CGPath {
        ShelfPath.make(cx: cx, neckWidth: neckW, neckHeight: neckH, bodyWidth: bodyW + 2 * by, bodyBottom: bodyBottom + by)
    }

    private var shapeLayers: [CAShapeLayer] { (model.glass ? [glassMask, glassRim] : [fill]) + [contentMask] }

    /// Puts the outline in place with no motion, content fully visible.
    private func setShape(_ path: CGPath) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in shapeLayers {
            l.removeAllAnimations()
            l.path = path
            if l === fill { l.shadowPath = path }
        }
        for l in contentLayers { l.removeAllAnimations() }
        contentLayers.first?.opacity = 1
        CATransaction.commit()
    }
    /// What shows the content: the picture of the last shelf while there is one (then the real content is still hidden).
    private var contentLayers: [CALayer] { [cover, hostView?.layer].compactMap { $0 } }

    /// Simple mode: a short cross-fade of the whole shelf, no shape change.
    private func fadeWindow(in: Bool, completion: (() -> Void)? = nil) {
        if `in` { window.alphaValue = 0 }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = `in` ? 0.16 : 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: `in` ? .easeOut : .easeIn)
            window.animator().alphaValue = `in` ? 1 : 0
        }, completionHandler: completion)
    }

    /// The opening: the notch drops a little, still narrow, and opens up into the shelf, a touch too far and back. The list
    /// is there from the first frame on and the outline has uncovered all of it after about 90 ms; what goes on after that is
    /// the shape settling around a list that can already be read. (Before, the items came in one by one, and a list of 16
    /// took 0.6 s to be readable; measured with Tests/film.)
    private func unfold() {
        func curve(_ a: Float, _ b: Float, _ c: Float, _ d: Float) -> CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: a, b, c, d) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let open = openPath()
        for l in shapeLayers {
            l.removeAllAnimations()
            l.path = open
            if l === fill { l.shadowPath = open }
            for k in (l === fill ? ["path", "shadowPath"] : ["path"]) {
                let a = CAKeyframeAnimation(keyPath: k)
                a.values = [closedPath(), dropPath(34), overPath(6), open]
                a.keyTimes = [0, 0.1, 0.36, 1]
                a.timingFunctions = [curve(0.2, 0.3, 0.6, 1), curve(0.15, 0.7, 0.4, 1), curve(0.35, 0, 0.35, 1)]
                a.duration = 0.28
                l.add(a, forKey: k)
            }
        }
        for l in contentLayers { l.removeAllAnimations() }
        contentLayers.first?.opacity = 1
        CATransaction.commit()
    }

    /// The closing: the outline goes back into the notch, the content fades first.
    private func fold(completion: @escaping () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)
        let to = closedPath()
        for l in shapeLayers {
            let current = l.presentation()?.path ?? openPath()
            l.removeAllAnimations()
            l.path = to
            if l === fill { l.shadowPath = to }
            for k in (l === fill ? ["path", "shadowPath"] : ["path"]) {
                let a = CAKeyframeAnimation(keyPath: k)
                a.values = [current, dropPath(), to]
                a.keyTimes = [0, 0.55, 1]
                a.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.6, 1.0),
                                     CAMediaTimingFunction(controlPoints: 0.5, 0.0, 0.8, 0.3)]
                a.duration = 0.3
                l.add(a, forKey: k)
            }
        }
        for layer in contentLayers {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? 1
            fade.toValue = 0
            fade.duration = 0.1
            fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
            layer.opacity = 0
            layer.add(fade, forKey: "fade")
        }
        CATransaction.commit()
    }

    func close(animated: Bool, picked: Bool = false) {
        guard model.open || window.isVisible else { return }
        keptOpenForTest = false
        edgeTimer?.invalidate(); edgeTimer = nil
        removeMonitors()
        endLayoutTransition()
        model.open = false
        model.actionsFor = nil
        if !picked {
            // The menu bar is in its normal state now: a good moment to refresh icons for next time.
            let items = model.items
            if !DemoContent.enabled { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { IconCache.shared.refresh(items, maxAge: 5) { _ in } } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.remember() }
        let mode = Settings.shared.effectiveAnimation
        if animated && mode == .full {
            closing = true
            fold { [weak self] in
                guard let self, self.closing else { return }
                self.closing = false
                self.hideWindow()
            }
        } else if animated && mode == .reduced {
            closing = true
            fadeWindow(in: false) { [weak self] in
                guard let self, self.closing else { return }
                self.closing = false
                self.window.orderOut(nil)
                self.window.alphaValue = 1
            }
        } else {
            closing = false
            for l in [fill, glassMask, glassRim] { l.removeAllAnimations() }
            hostView?.layer?.removeAllAnimations()
            hideWindow()
        }
    }

    /// Search / settings changed while open: re-measure and glide the outline to the new size.
    private var openedAt = Date.distantPast

    /// Re-measures the content and springs the outline to the new size. Returns how far the window's own
    /// coordinates moved (it grows sideways from its middle, so what stays put on screen shifts by this much).
    @discardableResult
    private func relayout(animated: Bool, prepared: CGSize? = nil, moveHost: Bool = true) -> CGFloat {
        guard model.open, !closing, screen != nil else { return 0 }
        ready = nil
        // Only settings changes get here. Search keeps the frame the shelf opened with.
        let cs: CGSize
        if let prepared {
            // A layout change made ready ahead: the content's published sizes change later, with the layout
            // (changed here they re-render the old layout inside the commit of the flight).
            cs = prepared
        } else {
            model.lockedSize = nil
            cs = measure()
            model.lockedSize = cs
            guard cs != model.contentSize else { return 0 }
            model.contentSize = cs
        }
        return reshape(to: cs, moveHost: moveHost)
    }

    /// Springs the outline (and the window, if it has to grow) from where it is now to a new content size.
    private func reshape(to cs: CGSize, moveHost: Bool = true) -> CGFloat {
        bodyW = cs.width
        bodyBottom = model.glass ? neckH + cs.height : cs.height
        // Where the outline is now; it springs from there.
        var froms = Dictionary(uniqueKeysWithValues: shapeLayers.map { (ObjectIdentifier($0), $0.presentation()?.path ?? $0.path) })
        // Grow the window if needed (e.g. grid → list, or labels turned on while open). Shrinking keeps the window.
        var dx: CGFloat = 0
        let needW = max(bodyW, neckW) + 2 * margin, needH = bodyBottom + margin
        if needW > root.bounds.width || needH > root.bounds.height {
            let w = max(needW, root.bounds.width), h = max(needH, root.bounds.height)
            dx = (w - root.bounds.width) / 2
            let f = window.frame
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            window.setFrame(NSRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h), display: false)
            root.frame = NSRect(origin: .zero, size: NSSize(width: w, height: h))
            glass.frame = root.bounds
            clip.frame = root.bounds; contentMask.frame = clip.bounds
            // The outline stays where it is on screen: same path, shifted into the wider window.
            var t = CGAffineTransform(translationX: dx, y: 0)
            for l in shapeLayers {
                let p = froms[ObjectIdentifier(l)]??.copy(using: &t)
                froms[ObjectIdentifier(l)] = p
                l.removeAllAnimations(); l.path = p ?? openPath(); if l === fill { l.shadowPath = l.path }
            }
            transitionLayer?.frame = clip.bounds
            CATransaction.commit()
        }
        if moveHost { host.frame = NSRect(x: cx - cs.width / 2, y: model.glass ? neckH : 0, width: cs.width, height: cs.height) }
        let to = openPath()
        guard Settings.shared.effectiveAnimation == .full else {
            for l in shapeLayers { CATransaction.begin(); CATransaction.setDisableActions(true); l.path = to; if l === fill { l.shadowPath = to }; CATransaction.commit() }
            return dx
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in shapeLayers {
            let from = froms[ObjectIdentifier(l)] ?? l.path ?? to
            l.path = to
            if l === fill { l.shadowPath = to }
            for k in (l === fill ? ["path", "shadowPath"] : ["path"]) {
                let sp = CASpringAnimation(keyPath: k)
                sp.stiffness = Self.springStiffness; sp.damping = Self.springDamping
                sp.duration = sp.settlingDuration
                sp.fromValue = from; sp.toValue = to
                l.add(sp, forKey: k)
            }
        }
        CATransaction.commit()
        DispatchQueue.main.async { [weak self] in self?.attachScroller() }
        return dx
    }

    /// The spring of every size change of the open shelf, shared by the outline and the items when the layout changes.
    private static let springStiffness: CGFloat = 420, springDamping: CGFloat = 34

    // MARK: Switching between grid and list while open

    /// The picture over the content while the layout changes (see switchLayout).
    private var transitionLayer: CALayer?
    private var transitionToken = 0
    /// The layout change made here relayouts itself; the settings observer must not do it again mid-flight.
    private var skipSettingsRelayout = false

    /// Items a layout shows right now: while searching, the grid keeps the misses (dimmed) and the list leaves them out.
    private func shownIDs(_ layout: ShelfLayout) -> [String] {
        layout == .grid ? model.sections.flatMap(\.items).map(\.id) : model.flat.map(\.id)
    }

    /// Grid ⇄ list from the shelf itself (header toggle, ⌘1 / ⌘2), animated like one movement: each item flies
    /// from where it is to where the other layout puts it while the outline springs to the new size, all on the
    /// render server (the FLIP technique: First, Last, Invert, Play).
    /// - Last is ready ahead (prepareLayoutSwitch): the other layout's size, picture and frames.
    /// - First, at the click: the frames on screen and a picture of the content, which covers it from now on.
    /// - Play: per item, its old and new picture travel together and cross-fade; the header, section titles and
    ///   footer slide; the selection highlight travels on its own layer; the rest of the old picture fades at once.
    ///   The animations are committed before the live content is told to change, so SwiftUI's work on the new
    ///   layout (under the cover, hidden) happens while they run; the live content fades in as they land.
    func switchLayout(to layout: ShelfLayout) {
        let st = Settings.shared
        guard st.layout != layout else { return }
        openedByHover = false   // working with the shelf on purpose: don't close when the pointer drifts off
        // Only when there is a card: setting a published value re-renders the content, and that render would
        // run inside the commit of the flight below (20–40 ms before anything moves).
        if model.actionsFor != nil { model.actionsFor = nil }
        guard model.open, !closing, st.effectiveAnimation == .full, host.layer != nil else { prepared = nil; st.layout = layout; return }
        guard let prep = prepared, preparedValid(prep, for: layout), let first = prep.old, let last = prep.new else {
            // Not ready (⌘1 / ⌘2, or a click faster than the pointer's approach): get ready, then go.
            prepareLayoutSwitch { [weak self] in self?.switchLayout(to: layout) }
            return
        }
        var marks: [(String, CFTimeInterval)] = [("start", CACurrentMediaTime())]
        func mark(_ n: String) { marks.append((n, CACurrentMediaTime())) }
        endLayoutTransition()
        prepared = nil
        // Frames in the shelf content's space, scrolled as in each picture.
        let oldFrames = ShelfModel.contentSpace(first.frames, offset: prep.oldOffset), oldIDs = shownIDs(st.layout), oldHost = host.frame, oldList = st.layout == .list
        let newFrames = ShelfModel.contentSpace(last.frames, offset: prep.newOffset)
        let hl = model.selectedID.flatMap { oldFrames[$0] }.map { SelectionHighlight.area($0, list: oldList) }
        let oldShot = first, newShot = last
        if exp["AM_KEEP_PICTURES"] != nil { lastLayoutPictures = (oldShot.image, newShot.image) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cover = CALayer()
        cover.frame = clip.bounds
        let old = CALayer()
        old.frame = oldHost
        old.contents = oldShot.contents
        old.contentsGravity = .resize
        cover.addSublayer(old)
        clip.layer?.addSublayer(cover)
        transitionLayer = cover
        host.layer?.removeAllAnimations()
        host.layer?.opacity = 0
        // The outline springs to the new size (the window may grow; the cover is shifted along with it).
        // The live content keeps its frame until the flight is handed over: resizing it here made the commit
        // lay out the old layout at the new size (20 ms) before anything could move.
        let dx = relayout(animated: true, prepared: prep.size, moveHost: false)
        mark("relayout")
        let newHost = NSRect(x: cx - prep.size.width / 2, y: model.glass ? neckH : 0, width: prep.size.width, height: prep.size.height)
        let oldHostNow = oldHost.offsetBy(dx: dx, dy: 0)
        old.frame = oldHostNow
        play(cover: cover, oldShot: oldShot, oldHost: oldHostNow, oldFrames: oldFrames, oldIDs: oldIDs,
             oldViewport: first.frames["#viewport"], newViewport: last.frames["#viewport"],
             newShot: newShot, newHost: newHost, newFrames: newFrames, newList: layout == .list, highlight: hl)
        mark("play")
        CATransaction.commit()
        CATransaction.flush()   // the flight is on the render server before SwiftUI starts on the new layout
        mark("flight committed")

        host.frame = newHost
        model.lockedSize = prep.size
        model.contentSize = prep.size
        // The live highlight waits under the cover (it would glide from the old place); the flying one stands in.
        model.selection.hidden = true
        // Item frames of the old layout go (the new item views report theirs as they appear); the header,
        // section titles and footer stay the same views and report only when they move.
        for k in model.selection.frames.keys where !k.hasPrefix("#") && !k.hasPrefix("~") { model.selection.frames[k] = nil }
        skipSettingsRelayout = true
        st.layout = layout
        transitionToken += 1
        let token = transitionToken
        DispatchQueue.main.async { [weak self] in
            guard let self, token == self.transitionToken else { return }
            self.host.layoutSubtreeIfNeeded()
            // Scrolled as in the picture it lands on.
            self.attachScroller()
            self.scroll(to: prep.newOffset, animated: false)
            mark("new layout laid out")
            // The live content fades in once the pictures are within a few points of their place (the spring has
            // 1.5 % of the way left at 0.2 s); faded in earlier, its items showed beside the still-flying ones.
            if let l = self.host.layer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                l.opacity = 1
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 0; a.toValue = 1
                a.beginTime = l.convertTime(CACurrentMediaTime(), from: nil) + max(0, Self.liveFadeIn - (CACurrentMediaTime() - marks[0].1))
                a.duration = 0.1
                a.fillMode = .backwards
                l.add(a, forKey: "fade")
                CATransaction.commit()
            }
            if self.exp["AM_TIMING"] != nil {
                var line = "layout switch:"
                for i in 1..<marks.count { line += String(format: " %@ %.1f ms ·", marks[i].0, (marks[i].1 - marks[i - 1].1) * 1000) }
                FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
            }
        }
        // The pictures go once the live content is in and they are within a point or so of their place.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.liveFadeIn + 0.16) { [weak self] in
            guard let self, token == self.transitionToken else { return }
            // Judge for tests: the copy laid out ahead must have put everything where the live content did.
            self.preparedFramesMismatchForTest = last.frames.filter { k, f in
                guard let g = self.model.selection.frames[k] else { return true }
                return abs(f.minX - g.minX) > 0.5 || abs(f.minY - g.minY) > 0.5 || abs(f.width - g.width) > 0.5 || abs(f.height - g.height) > 0.5
            }.count
            if self.exp["AM_TIMING"] != nil {
                for (k, f) in last.frames { let g = self.model.selection.frames[k]; if g != f { FileHandle.standardError.write("   prepared \(k) \(f) live \(String(describing: g))\n".data(using: .utf8)!) } }
            }
            self.endLayoutTransition()
        }
    }

    /// How long the springs of a size change take to settle.
    /// When the live content starts to fade in over the flying pictures (from the click).
    private static let liveFadeIn: CFTimeInterval = 0.2
    private static let settle: CFTimeInterval = {
        let a = CASpringAnimation(keyPath: "position")
        a.stiffness = springStiffness; a.damping = springDamping
        return a.settlingDuration
    }()

    private func play(cover: CALayer, oldShot: Picture, oldHost: CGRect, oldFrames: [String: CGRect], oldIDs: [String],
                      oldViewport: CGRect?, newViewport: CGRect?,
                      newShot: Picture, newHost: CGRect, newFrames: [String: CGRect], newList: Bool, highlight: CGRect?) {
        let settle = Self.settle
        /// A part of a picture: the whole picture shown through a window onto it, so every flying piece shares one
        /// image and the render server receives each picture once (separate crops took 15–25 ms to hand over).
        func crop(_ pic: Picture, _ r: CGRect, _ hostSize: CGSize) -> (Any, CGRect)? {
            guard hostSize.width > 0, hostSize.height > 0, r.width > 0, r.height > 0 else { return nil }
            let unit = CGRect(x: r.minX / hostSize.width, y: r.minY / hostSize.height, width: r.width / hostSize.width, height: r.height / hostSize.height)
            return (pic.contents, unit)   // top-left origin, like the picture
        }
        func spring(_ key: String, _ from: Any, _ to: Any) -> CASpringAnimation {
            let a = CASpringAnimation(keyPath: key)
            a.stiffness = Self.springStiffness; a.damping = Self.springDamping
            a.duration = a.settlingDuration
            a.fromValue = from; a.toValue = to
            return a
        }
        func fade(_ l: CALayer, from: Float, to: Float, delay: CFTimeInterval, duration: CFTimeInterval) {
            l.opacity = to
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = from; a.toValue = to
            a.beginTime = CACurrentMediaTime() + delay; a.duration = duration
            a.fillMode = .backwards
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            l.add(a, forKey: "fade")
        }
        /// Flies a picture from frame a to frame b; `own` keeps its own size (a picture of a header doesn't stretch).
        func move(_ l: CALayer, from a: CGRect, to b: CGRect, own: CGSize? = nil) {
            if let own { l.bounds.size = own } else { l.frame = b }
            l.position = CGPoint(x: b.midX, y: b.midY)
            l.add(spring("position", NSValue(point: CGPoint(x: a.midX, y: a.midY)), NSValue(point: CGPoint(x: b.midX, y: b.midY))), forKey: "position")
            if own == nil { l.add(spring("bounds.size", NSValue(size: a.size), NSValue(size: b.size)), forKey: "size") }
        }
        func pair(_ ia: (Any, CGRect), _ a: CGRect, _ ib: (Any, CGRect), _ b: CGRect, slide: Bool) {
            let lo = CALayer(), ln = CALayer()
            for (l, img, size) in [(lo, ia, a.size), (ln, ib, b.size)] as [(CALayer, (Any, CGRect), CGSize)] {
                l.contents = img.0
                l.contentsRect = img.1
                l.contentsGravity = .resize
                cover.addSublayer(l)
                move(l, from: a, to: b, own: slide ? size : nil)
            }
            // The new picture comes in on top before the old one goes, so the pair never looks faint mid-way.
            if slide {
                fade(ln, from: 0, to: 1, delay: 0, duration: 0.1)
                fade(lo, from: 1, to: 0, delay: 0.05, duration: 0.1)
            } else {
                fade(ln, from: 0, to: 1, delay: 0, duration: settle * 0.25)
                fade(lo, from: 1, to: 0, delay: settle * 0.15, duration: settle * 0.2)
            }
        }
        // The rest of the old content (names, badges) gets out of the way.
        if let old = cover.sublayers?.first { fade(old, from: 1, to: 0, delay: 0, duration: 0.06) }
        // Only what is in view at both ends flies, cut to the scrolling area (the rest leaves with the old picture,
        // or comes with the live content).
        func inView(_ f: CGRect, _ v: CGRect?) -> CGRect? {
            guard let v else { return f }
            let r = f.intersection(v)
            return r.isNull || r.height < 1 ? nil : r
        }
        // The highlight travels on its own.
        if let a0 = highlight, let id = model.selectedID, let f = newFrames[id],
           let a = inView(a0, oldViewport), let b = inView(SelectionHighlight.area(f, list: newList), newViewport) {
            let h = CALayer()
            h.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.3).cgColor
            h.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
            h.borderWidth = 1.5
            h.cornerRadius = newList ? 10 : 12
            h.cornerCurve = .continuous
            cover.addSublayer(h)
            move(h, from: a.offsetBy(dx: oldHost.minX, dy: oldHost.minY), to: b.offsetBy(dx: newHost.minX, dy: newHost.minY))
        }
        // Each item shown in both layouts.
        let newSet = Set(newList ? model.flat.map(\.id) : model.sections.flatMap(\.items).map(\.id))
        for id in oldIDs where newSet.contains(id) {
            guard let fa = oldFrames[id].flatMap({ inView($0, oldViewport) }), let fb = newFrames[id].flatMap({ inView($0, newViewport) }),
                  let ia = crop(oldShot, fa, oldHost.size), let ib = crop(newShot, fb, newHost.size) else { continue }
            pair(ia, fa.offsetBy(dx: oldHost.minX, dy: oldHost.minY), ib, fb.offsetBy(dx: newHost.minX, dy: newHost.minY), slide: false)
        }
        // The header, section titles and footer are in both layouts: they slide to their new place, keeping their size.
        for (id, f) in oldFrames where (id.hasPrefix("#") || id.hasPrefix("~")) && id != "#toggle" && id != "#viewport" {
            let scrolled = id.hasPrefix("~")
            guard let fa = scrolled ? inView(f, oldViewport) : f, let g = newFrames[id], let fb = scrolled ? inView(g, newViewport) : g,
                  let ia = crop(oldShot, fa, oldHost.size), let ib = crop(newShot, fb, newHost.size) else { continue }
            pair(ia, fa.offsetBy(dx: oldHost.minX, dy: oldHost.minY), ib, fb.offsetBy(dx: newHost.minX, dy: newHost.minY), slide: true)
        }
    }

    /// Ends a layout change at once: the live content and its highlight are back, the pictures go.
    private func endLayoutTransition() {
        guard let cover = transitionLayer else { return }
        transitionToken += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cover.removeFromSuperlayer()
        if !closing { host.layer?.removeAnimation(forKey: "fade"); host.layer?.opacity = 1 }
        CATransaction.commit()
        transitionLayer = nil
        hideHighlight(false)
    }

    private func hideHighlight(_ hide: Bool) {
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { model.selection.hidden = hide }
    }

    private func hideWindow() {
        window.mayTakeKeyboard = false
        dropCover()
        if expKeepOrdered {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
        } else {
            window.orderOut(nil)
        }
    }

    func pickForTest(_ item: MenuExtra) { pick(item) }
    /// Tests: the window's frame on screen.
    var windowFrame: NSRect { window.frame }
    /// Tests: delete the last typed key / clear the search, as backspace and esc would.
    func backspaceForTest() { if !model.keys.isEmpty { model.keys.removeLast() }; model.selectedID = model.flat.first?.id }
    func clearSearchForTest() { model.keys = []; model.selectedID = nil }
    /// Tests: type into the search as the keyboard would.
    func typeForTest(_ s: String) { model.keys += s.map(String.init); model.selectedID = model.flat.first?.id }
    /// Tests: the size the shelf was laid out for vs. what its content actually needs right now.
    var sizeCheck: (laidOut: CGSize, actual: CGSize) {
        // Independent judge: a brand-new hosting view of the same content (same frozen icons).
        // (Measured for the layout explicitly, so that the locked size doesn't answer for it.)
        (model.contentSize, fit(NSHostingView(rootView: content(layout: Settings.shared.layout).environment(\.recordsFrames, false)).fittingSize))
    }

    /// Test hook: keep a hover-opened shelf open, and read what the render server is drawing.
    func keepOpenForTest() { openedByHover = false; keptOpenForTest = true }
    /// Tests: clicks elsewhere (someone using the Mac during a measurement) don't close the shelf either.
    private var keptOpenForTest = false
    var presentedOutline: CGRect {
        let l = model.glass ? glassMask : fill
        return (l.presentation()?.path ?? l.path)?.boundingBoxOfPath ?? .zero
    }
    var presentedContentOpacity: Float { host.layer?.presentation()?.opacity ?? host.layer?.opacity ?? 0 }

    private func pick(_ picked: MenuExtra) {
        let item = model.items.first { $0.id == picked.id } ?? picked   // where it is now (the view may hold an older reading)
        model.actionsFor = nil
        if DemoContent.enabled { close(animated: true, picked: true); return }
        let st = Settings.shared
        guard st.flyToMenuBar, st.effectiveAnimation == .full else {
            close(animated: st.effectiveAnimation == .reduced, picked: true)
            MenuExtras.press(item)
            return
        }
        let start = tileScreenRect(item) ?? {
            let m = NSEvent.mouseLocation
            return NSRect(x: m.x - 24, y: m.y - 19, width: 48, height: 38)
        }()
        let icon = IconCache.shared.cached(item) ?? IconCache.fallback(item)
        close(animated: true, picked: true)
        FlyTo.fly(icon: icon, tinted: icon?.mono == true || st.iconStyle == .monochrome, from: start, to: item) {
            st.tap(.alignment)
            MenuExtras.press(item)
        }
    }

    /// A tile's rect on screen, from the frame SwiftUI last reported in the content's own space (top-left origin
    /// in the hosting view). Not from SwiftUI's global space: those frames can be left over from the window's
    /// size at launch (prewarm), off by hundreds of points.
    private func tileScreenRect(_ item: MenuExtra) -> NSRect? {
        guard let f = model.itemFrames[item.id], f.width > 0 else { return nil }
        let wf = window.frame
        return NSRect(x: wf.minX + host.frame.minX + f.minX, y: wf.maxY - (host.frame.minY + f.maxY), width: f.width, height: f.height)
    }

    /// The visible body, in screen coordinates.
    private var bodyScreenRect: NSRect {
        let wf = window.frame
        return NSRect(x: wf.minX + cx - bodyW / 2, y: wf.maxY - bodyBottom, width: bodyW, height: bodyBottom)
    }

    /// Shows or hides the item's app in the menu bar (off the main thread), then reads the menu bar again.
    /// One at a time: a request while another is under way is ignored (the views don't offer it then).
    static func switchApp(_ item: MenuExtra, on: Bool, display: CGRect?) {
        let state = MenuBarSwitchState.shared
        guard state.begin(item, on: on) else { NSSound.beep(); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = MenuBarSwitch.set(item, on: on)
            // Read again now, so whatever shows the items is up to date the moment the progress ends.
            let shown = display ?? NSScreen.main.map(MenuExtras.cgBounds)
            let items = MenuExtras.enumerate(viewDisplay: shown)
            ItemsCache.shared.prefetch(for: shown)
            DispatchQueue.main.async {
                state.end()
                NotificationCenter.default.post(name: .menuBarSwitched, object: items)
                if r == .done { Settings.shared.tap(.levelChange) }
                tell(r, item: item, on: on)
            }
        }
    }

    /// Asks the item's app to quit, as its own Quit command would (it may ask about unsaved work first, or refuse).
    /// Once it has quit, the menu bar is read again so the shelf drops it.
    static func quitApp(_ item: MenuExtra, display: CGRect?, done: ((Bool) -> Void)? = nil) {
        guard !item.isSystem, let app = NSRunningApplication(processIdentifier: item.pid) else { done?(false); return }
        app.terminate()
        DispatchQueue.global(qos: .userInitiated).async {
            let end = Date().addingTimeInterval(8)
            while !app.isTerminated, Date() < end { usleep(100_000) }
            let quit = app.isTerminated
            let items = MenuExtras.enumerate(viewDisplay: display ?? NSScreen.main.map(MenuExtras.cgBounds))
            DispatchQueue.main.async {
                if quit { NotificationCenter.default.post(name: .menuBarSwitched, object: items) }
                done?(quit)
            }
        }
    }

    /// Says what happened when it isn't what was asked for (done: the icon simply comes or goes).
    static func tell(_ r: MenuBarSwitch.Result, item: MenuExtra, on: Bool) {
        let text: String
        switch r {
        case .done: return
        case .already:
            text = on ? L("%@ is already allowed in the menu bar in System Settings. The app itself hides its icon: look for a menu bar option in its settings.", item.appName)
                      : L("%@ is already switched off in System Settings.", item.appName)
        case .notFound: text = L("%@ wasn't found in System Settings > Menu Bar. Switch it there yourself: the pane is open.", item.appName)
        case .failed: text = L("System Settings didn't take the change for %@. Switch it there yourself: the pane is open.", item.appName)
        }
        let a = NSAlert()
        a.messageText = on ? L("Show in the Menu Bar") : L("Hide from the Menu Bar")
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    /// The item a click at `p` (content coordinates, top-left origin) is on. In the list the recorded frame is the icon's:
    /// a row is the whole width at its height. In the grid it is the whole tile. The nearest one wins.
    func item(at p: CGPoint) -> String? {
        // Only in the scrolling area: what is scrolled out of it can't be pointed at.
        if let v = model.viewport, p.y < v.minY || p.y > v.maxY { return nil }
        let shown = Set(model.flat.map(\.id))
        let list = Settings.shared.layout == .list
        let hits = model.itemFrames.filter { k, f in
            guard shown.contains(k) else { return false }
            return list ? abs(p.y - f.midY) <= max(f.height / 2, 18) && p.x >= 0 : tile(f).contains(p)
        }
        return hits.min(by: { list ? abs(p.y - $0.value.midY) < abs(p.y - $1.value.midY)
                                   : hypot(p.x - $0.value.midX, p.y - $0.value.midY) < hypot(p.x - $1.value.midX, p.y - $1.value.midY) })?.key
    }

    /// A grid tile's recorded frame is the whole tile; the 6-point gaps between tiles count half to each side.
    private func tile(_ f: CGRect) -> CGRect { f.insetBy(dx: -3, dy: -3) }

    var itemFramesForTest: [String: CGRect] { model.itemFrames }
    var flatForTest: [MenuExtra] { model.flat }
    var layoutTransitionActiveForTest: Bool { transitionLayer != nil }
    func prepareLayoutSwitchForTest() { prepareLayoutSwitch() }
    // Tests: scrolling.
    var scrollOffsetForTest: CGFloat { scrollOffset }
    var maxScrollOffsetForTest: CGFloat { maxScrollOffset }
    var maxContentHeightForTest: CGFloat { maxContentHeight }
    func scrollForTest(to offset: CGFloat) { attachScroller(); scroll(to: offset, animated: false) }
    func moveSelectionForTest(_ delta: Int) { model.move(delta); reveal(model.selectedID) }
    /// The scrolling area on screen (CG coordinates, top-left origin).
    var viewportScreenRectForTest: CGRect? {
        guard let v = model.viewport else { return nil }
        let c = contentScreenRectForTest
        return v.offsetBy(dx: c.minX, dy: c.minY)
    }
    /// The selected item's highlighted area and the scrolling area, in the content's space.
    var selectedAreaForTest: (area: CGRect, viewport: CGRect)? {
        guard let id = model.selectedID, let f = model.itemFrames[id], let v = model.viewport else { return nil }
        return (SelectionHighlight.area(f, list: Settings.shared.layout == .list), v)
    }
    /// The item a pointer at this screen point (CG coordinates) would select.
    func itemUnderForTest(_ p: CGPoint) -> String? {
        let h = NSScreen.screens[0].frame.maxY
        return hoverItem(at: contentPoint(NSPoint(x: p.x, y: h - p.y)))
    }
    var anchorForTest: String? { anchorItem(raw: model.selection.frames, offset: model.scrollOffset, selected: model.selectedID) }
    /// Where an item is, relative to the top of the scrolling area.
    func viewportYForTest(_ id: String) -> CGFloat? {
        guard let f = model.itemFrames[id], let v = model.viewport else { return nil }
        return f.minY - v.minY
    }
    /// Recording: make the window of the (still closed) shelf big enough for both layouts, so that a capture of the
    /// window keeps one size while the layout changes (a window that grows is scaled into the capture).
    func fitWindowToBothLayoutsForTest() {
        let other: ShelfLayout = Settings.shared.layout == .grid ? .list : .grid
        let o = measure(other)
        let w = max(bodyW, o.width, neckW) + 2 * margin, h = max(bodyBottom, (model.glass ? neckH : 0) + o.height) + margin
        guard w > root.bounds.width || h > root.bounds.height else { return }
        let W = max(w, root.bounds.width), H = max(h, root.bounds.height), f = window.frame
        window.setFrame(NSRect(x: f.midX - W / 2, y: f.maxY - H, width: W, height: H), display: false)
        root.frame = NSRect(origin: .zero, size: NSSize(width: W, height: H))
        glass.frame = root.bounds
        clip.frame = root.bounds; contentMask.frame = clip.bounds
        host.frame = NSRect(x: cx - model.contentSize.width / 2, y: model.glass ? neckH : 0, width: model.contentSize.width, height: model.contentSize.height)
        setShape(closedPath())
        host.layer?.opacity = 0
    }
    /// Tests: is the other layout ready (pictures made)?
    var layoutSwitchReadyForTest: Bool { prepared?.new != nil && prepared?.query == model.query && prepared?.layout != Settings.shared.layout }
    /// Tests: hide or show the live selection highlight.
    func hideHighlightForTest(_ hide: Bool) { hideHighlight(hide) }
    /// Tests: the prepared picture of the current layout put in place of the live content, exactly as a layout change
    /// starts (true), or the live content back (false). The two on screen should look the same.
    private var testCover: CALayer?
    func showPreparedPictureForTest(_ on: Bool) -> Bool {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if on {
            guard let pic = prepared?.old else { return false }
            let cover = CALayer()
            cover.frame = clip.bounds
            let l = CALayer()
            l.frame = host.frame
            l.contents = pic.contents
            l.contentsGravity = .resize
            cover.addSublayer(l)
            clip.layer?.addSublayer(cover)
            testCover = cover
            host.layer?.opacity = 0
        } else {
            testCover?.removeFromSuperlayer(); testCover = nil
            host.layer?.opacity = 1
        }
        return true
    }
    /// Tests: the live content's rect on screen (CG coordinates, top-left origin).
    var contentScreenRectForTest: CGRect {
        let wf = window.frame, h = NSScreen.screens[0].frame.maxY
        return CGRect(x: wf.minX + host.frame.minX, y: h - wf.maxY + host.frame.minY, width: host.frame.width, height: host.frame.height)
    }
    /// Tests: how many item frames of the prepared layout differ from where the live content put them.
    var preparedFramesMismatchForTest: Int?
    /// Tests: keep the pictures of the next layout change (old, new) to look at.
    var lastLayoutPictures: (CGImage, CGImage)?
    /// An item's icon (list) or tile (grid) on screen, AppKit coordinates, from the frame in the content's own space.
    func tileScreenRectForTest(_ id: String) -> NSRect? { model.items.first { $0.id == id }.flatMap(tileScreenRect) }
    var geometryForTest: String {
        "window \(window.frame) host \(host.frame)\n" + model.flat.prefix(4).map { "     \($0.shortName): \(model.itemFrames[$0.id] ?? CGRect.zero)" }.joined(separator: "\n")
    }

    /// The selection follows the pointer from the raw mouse-moved stream, hit-tested against the recorded item frames,
    /// rather than from SwiftUI's hover callbacks: those come from tracking areas, which the window server serves
    /// unreliably to a window of an app that isn't active (the shelf never activates All Menus) — some arrive late,
    /// some never (measured with --hover-bench, also with plain AppKit tracking areas). A late "entered" also moved the
    /// highlight back to a row the pointer had already left.
    private func pointerMoved() {
        lastPointerMove = CACurrentMediaTime()
        guard model.open, !closing, model.actionsFor == nil else { return }
        if scroller == nil { attachScroller() }
        let p = contentPoint(NSEvent.mouseLocation)
        selectUnderPointer()
        if prepared?.query != model.query || prepared?.layout == Settings.shared.layout, let t = model.itemFrames["#toggle"], t.insetBy(dx: -40, dy: -24).contains(p) { prepareLayoutSwitch() }
    }

    // MARK: Scrolling

    /// The scroll view SwiftUI made for the items (an NSScrollView under the hosting view).
    static func findScrollView(_ v: NSView) -> NSScrollView? {
        if let s = v as? NSScrollView { return s }
        for sub in v.subviews { if let s = findScrollView(sub) { return s } }
        return nil
    }
    private weak var scroller: NSScrollView?
    private var scrollObserver: NSObjectProtocol?
    private var lastScroll: CFTimeInterval = 0

    /// Follows the items' scroll view: its position goes to the model (for hit-testing and frames), and scrolling
    /// re-selects the item under a resting pointer, closes an action card and updates the ends' fades.
    private func attachScroller() {
        guard let sv = Self.findScrollView(host) else { return }
        if sv !== scroller {
            if let o = scrollObserver { NotificationCenter.default.removeObserver(o) }
            scroller = sv
            sv.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: sv.contentView,
                                                                    queue: .main) { [weak self] _ in self?.scrolled() }
        }
        scrolled(user: false)
    }

    /// The scroll position, from the top of the items.
    private var scrollOffset: CGFloat {
        guard let sv = scroller, let doc = sv.documentView else { return 0 }
        let b = sv.contentView.bounds
        return doc.isFlipped ? b.minY : doc.frame.height - b.maxY
    }
    private var maxScrollOffset: CGFloat {
        guard let sv = scroller, let doc = sv.documentView else { return 0 }
        return max(0, doc.frame.height - sv.contentView.bounds.height)
    }

    private func scroll(to offset: CGFloat, animated: Bool) {
        guard let sv = scroller, let doc = sv.documentView else { return }
        let o = min(max(0, offset), maxScrollOffset)
        let y = doc.isFlipped ? o : doc.frame.height - sv.contentView.bounds.height - o
        if animated && Settings.shared.effectiveAnimation != .off {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                sv.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
            }
        } else {
            sv.contentView.scroll(to: NSPoint(x: 0, y: y))
        }
        sv.reflectScrolledClipView(sv.contentView)
    }

    private func scrolled(user: Bool = true) {
        let o = scrollOffset
        if user { lastScroll = CACurrentMediaTime() }
        guard abs(o - model.scrollOffset) > 0.01 || !user else { return }
        model.scrollOffset = o
        if user, model.actionsFor != nil { model.actionsFor = nil }   // it pointed at where the item was
        let above = o > 0.5, below = o < maxScrollOffset - 0.5
        if model.selection.moreAbove != above || model.selection.moreBelow != below || !user {
            if model.selection.moreAbove != above { model.selection.moreAbove = above }
            if model.selection.moreBelow != below { model.selection.moreBelow = below }
            fadeEnds(above: above, below: below)
        }
        if user { selectUnderPointer() }
    }

    /// The items fade out at an end that has more past it: a gradient mask on the scroll view, only while needed.
    private func fadeEnds(above: Bool, below: Bool) {
        guard let sv = scroller else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard above || below else { sv.layer?.mask = nil; return }
        sv.wantsLayer = true
        let g = (sv.layer?.mask as? CAGradientLayer) ?? CAGradientLayer()
        g.frame = sv.bounds
        let h = max(sv.bounds.height, 1), band = ScrollEdges.band / h
        let solid = NSColor.black.cgColor, clear = NSColor.clear.cgColor
        // From the top of the area (the layer may be flipped; the start point follows its geometry).
        let top = sv.layer?.isGeometryFlipped == true || sv.isFlipped
        g.startPoint = CGPoint(x: 0.5, y: top ? 0 : 1); g.endPoint = CGPoint(x: 0.5, y: top ? 1 : 0)
        g.colors = [above ? clear : solid, solid, solid, below ? clear : solid]
        g.locations = [0, NSNumber(value: Double(band)), NSNumber(value: Double(1 - band)), 1]
        sv.layer?.mask = g
    }

    /// Keyboard moves: scroll the selected item into view (with a little room).
    private func reveal(_ id: String?) {
        guard let id, let v = model.viewport, let raw = model.selection.frames[id] else { return }
        let f = SelectionHighlight.area(raw, list: Settings.shared.layout == .list)
        let o = model.scrollOffset, room: CGFloat = ScrollEdges.band
        if f.minY - room < o { scroll(to: f.minY - room, animated: true) }
        else if f.maxY + room > o + v.height { scroll(to: f.maxY + room - v.height, animated: true) }
    }

    /// The pointer resting on an end of the scrolling area that has more past it scrolls that way, faster the
    /// deeper it is in (like the arrows of a long menu), and selects nothing there.
    private var edgeTimer: Timer?
    private var edgeLast: CFTimeInterval = 0
    private func edgeDepth(_ p: CGPoint) -> CGFloat? {
        guard let v = model.viewport, p.x >= v.minX, p.x <= v.maxX else { return nil }
        let band = ScrollEdges.band
        if model.selection.moreAbove, p.y >= v.minY - 6, p.y < v.minY + band { return -min(1, (v.minY + band - p.y) / band) }
        if model.selection.moreBelow, p.y > v.maxY - band, p.y <= v.maxY + 6 { return min(1, (p.y - (v.maxY - band)) / band) }
        return nil
    }
    private func edgeScroll() {
        guard edgeTimer == nil else { return }
        edgeLast = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in self?.edgeTick() }
        RunLoop.main.add(t, forMode: .common)
        edgeTimer = t
    }
    private func edgeTick() {
        let now = CACurrentMediaTime(), dt = min(now - edgeLast, 0.05)
        edgeLast = now
        guard model.open, !closing, let d = edgeDepth(contentPoint(NSEvent.mouseLocation)) else { edgeTimer?.invalidate(); edgeTimer = nil; return }
        let speed = 180 + 720 * d * d   // pt/s
        scroll(to: model.scrollOffset + (d < 0 ? -1 : 1) * speed * dt, animated: false)
    }

    /// A point on screen → the shelf content's space.
    private func contentPoint(_ m: NSPoint) -> CGPoint {
        let wf = window.frame
        return CGPoint(x: m.x - wf.minX - host.frame.minX, y: (wf.maxY - m.y) - host.frame.minY)
    }

    /// Selects the item under the pointer (after the pointer or the items moved).
    private func selectUnderPointer() {
        guard model.open, !closing, model.actionsFor == nil, transitionLayer == nil else { return }
        let p = contentPoint(NSEvent.mouseLocation)
        if edgeDepth(p) != nil { edgeScroll(); return }
        if let id = hoverItem(at: p), id != model.selectedID { model.selectedID = id }
    }

    /// The item the pointer is over: on a list row itself (not beside it) or a tile, and one that can be picked.
    func hoverItem(at p: CGPoint) -> String? {
        guard let id = item(at: p), let f = model.itemFrames[id] else { return nil }
        if Settings.shared.layout == .list, p.x < f.minX - 10 || p.x > f.minX + 410 || abs(p.y - f.midY) > 19 { return nil }
        if let it = model.items.first(where: { $0.id == id }), model.isDimmed(it) || MenuBarSwitchState.shared.isPending(it) { return nil }
        return id
    }

    private func installMonitors() {
        removeMonitors()
        // Pointer moves meant for other apps (the shelf doesn't activate All Menus) and for the shelf itself once it has the keyboard.
        hoverMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in self?.pointerMoved() },
            NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] e in self?.pointerMoved(); return e },
        ].compactMap { $0 }
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, !self.keptOpenForTest else { return }
            // A click on the notch arrives here too, before or after the agent's word of it: that one counts (notchClicked).
            if PanelLink.active, Settings.shared.clickNotchToOpen, let s = self.screen, let n = NotchTrigger.notchRect(on: s),
               n.insetBy(dx: -1, dy: -1).contains(NSEvent.mouseLocation) { return }
            self.close(animated: true)
        }
        // Right-click on an item: its action card, instead of the system's menu.
        rightMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] e in
            guard let self, e.window === self.window else { return e }
            self.goLive(at: true)
            let p = self.host.convert(e.locationInWindow, from: nil)
            let y = self.host.isFlipped ? p.y : self.host.bounds.height - p.y
            guard let id = self.item(at: CGPoint(x: p.x, y: y))
            else { withAnimation(.easeOut(duration: 0.12)) { self.model.actionsFor = nil }; return nil }
            self.openedByHover = false   // working with the shelf on purpose: don't close when the pointer drifts off
            self.model.selectedID = id
            withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) { self.model.actionsFor = id }
            return nil
        }
        outsideSince = nil
        exitTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.checkMouseExit(); self?.prepareWhenIdle() }
    }

    private func removeMonitors() {
        if let m = outsideMonitor { NSEvent.removeMonitor(m); outsideMonitor = nil }
        if let m = rightMonitor { NSEvent.removeMonitor(m); rightMonitor = nil }
        hoverMonitors.forEach(NSEvent.removeMonitor); hoverMonitors = []
        exitTimer?.invalidate(); exitTimer = nil
    }

    /// Opened by hovering the notch → leaving the panel closes it again, like a Dynamic Island.
    /// When the pointer last asked for the keyboard, and whether macOS gave it straight back.
    private var keyAskedAt: Date?
    private var keyRefused = false

    private func checkMouseExit() {
        guard openedByHover, model.open else { return }
        let p = NSEvent.mouseLocation
        let inside = bodyScreenRect.insetBy(dx: -14, dy: -14).contains(p)
        let belowNotch = p.y < (screen?.frame.maxY ?? 0) - model.topInset
        if inside && belowNotch && !window.isKeyWindow && !keyRefused {
            keyAskedAt = Date()
            window.takeKeyboard()
        }
        guard Settings.shared.closeOnMouseExit else { return }
        if inside { outsideSince = nil; return }
        if outsideSince == nil { outsideSince = Date() }
        if Date().timeIntervalSince(outsideSince!) > 0.45 { close(animated: true) }
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        goLive(at: true)
        if e.modifierFlags.contains(.command) {
            if e.charactersIgnoringModifiers == "," { model.onSettings?(); return true }
            if e.charactersIgnoringModifiers == "1" { switchLayout(to: .grid); return true }
            if e.charactersIgnoringModifiers == "2" { switchLayout(to: .list); return true }
            return false
        }
        // Using the keyboard means the user is here on purpose: don't auto-close on mouse exit.
        openedByHover = false
        switch Int(e.keyCode) {
        case 53:  // esc
            if model.actionsFor != nil { withAnimation(.easeOut(duration: 0.12)) { model.actionsFor = nil } }
            else if model.keys.isEmpty { close(animated: true) } else { model.keys = []; model.selectedID = nil }
        case 123, 126: model.move(-1); reveal(model.selectedID)
        case 124, 125: model.move(1); reveal(model.selectedID)
        case 36, 76:
            if let s = model.selected ?? model.flat.first { pick(s) }
        case 51:  // delete
            if !model.keys.isEmpty { model.keys.removeLast(); model.selectedID = model.flat.first?.id }
            model.lastTyped = Date()
        default:
            guard let ch = e.characters, !ch.isEmpty,
                  ch.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
            model.keys += Hangul.typed(ch).map(String.init)
            model.lastTyped = Date()
            model.selectedID = model.flat.first?.id
        }
        return true
    }
}
