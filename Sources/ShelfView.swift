import SwiftUI

/// Which item is selected, and where every item is: the only state the selection highlight reads.
/// Kept apart from ShelfModel so that moving the pointer over the shelf re-renders the highlight
/// (and the footer line naming the item) instead of the whole shelf.
final class ShelfSelection: ObservableObject {
    @Published var id: String?
    /// Where things are, top-left origin: each item (the icon column of a list row, or a whole tile) and section
    /// title ("~…") in the scrolled content's own space, so scrolling doesn't change them; the header, the footer and
    /// the scrolling area itself ("#…") in the shelf content's space. ShelfModel.itemFrames puts it all in the latter.
    @Published var frames: [String: CGRect] = [:]
    /// Which ends of the scrolling area have more items past them (shown as a fade and a chevron there).
    @Published var moreAbove = false
    @Published var moreBelow = false
    /// Off while the layout changes: a copy of it flies on its own layer then.
    @Published var hidden = false
}

/// State shared between the shelf window (AppKit) and its SwiftUI content.
final class ShelfModel: ObservableObject {
    @Published var items: [MenuExtra] = []
    /// What the search box shows (assembled Hangul syllables).
    @Published var query = ""
    /// What was actually typed, key by key (jamo for Korean). Search matches on this, so the
    /// in-between states of Hangul composition (a syllable briefly absorbing the next consonant
    /// as its final) never hide the right result.
    var keys: [String] = [] { didSet { query = Hangul.compose(keys) } }
    var searchKey: String { keys.joined() }
    let selection = ShelfSelection()
    var selectedID: String? {
        get { selection.id }
        set { if selection.id != newValue { selection.id = newValue } }
    }
    @Published var open = false
    @Published var iconsVersion = 0
    /// Icon images frozen when the shelf opens: a capture landing mid-session must not change tile
    /// sizes under the user (it applies from the next opening).
    var iconSnapshot: [String: IconImage] = [:]
    @Published var contentSize: CGSize = .zero
    /// Size of the notch (or a thin sliver on screens without one): where the panel grows from.
    @Published var closedSize = CGSize(width: 180, height: 32)
    /// Height covered by the notch / menu bar; content starts below it.
    @Published var topInset: CGFloat = 32
    @Published var glass = false
    /// Tiles start hidden and are revealed one after another (only in the full animation mode).
    @Published var revealed = true
    /// The shelf has the keyboard (its window is key): the search box shows a blinking caret.
    @Published var searchFocused = false
    /// Last keystroke: the caret stays solid while typing and blinks from here on, like a text field.
    @Published var lastTyped = Date()
    var onFocusSearch: (() -> Void)?
    /// The size the shelf opened with. While searching the content is pinned to it, so typing
    /// never makes the panel shrink and grow (results change *inside* a fixed frame).
    @Published var lockedSize: CGSize?

    var isSearching: Bool { !query.isEmpty }

    func matches(_ item: MenuExtra) -> Bool {
        Hangul.matches(item.searchText, searchKey) || Hangul.matches(item.searchText, query)
    }

    /// Grid search: non-matching tiles stay where they are, dimmed (spatial memory is kept).
    func isDimmed(_ item: MenuExtra) -> Bool {
        isSearching && Settings.shared.layout == .grid && !matches(item)
    }

    var onPick: ((MenuExtra) -> Void)?
    /// Grid ⇄ list from the shelf's header.
    var onLayout: ((ShelfLayout) -> Void)?
    var onSettings: (() -> Void)?
    /// The item whose action card is open (right-click on it).
    @Published var actionsFor: String?
    var onAction: ((MenuExtra, ItemAction) -> Void)?
    /// Each item's frame in the shelf content's own coordinates (top-left origin): where action cards go,
    /// right-clicks land, and flights start.
    var itemFrames: [String: CGRect] { Self.contentSpace(selection.frames, offset: scrollOffset) }
    /// How far the items are scrolled (kept up to date by ShelfController; not published: scrolling re-renders nothing).
    var scrollOffset: CGFloat = 0
    /// The scrolling area in the shelf content's space.
    var viewport: CGRect? { selection.frames["#viewport"] }

    /// Recorded frames → the shelf content's space, for a given scroll offset.
    static func contentSpace(_ raw: [String: CGRect], offset: CGFloat) -> [String: CGRect] {
        guard let v = raw["#viewport"] else { return raw }
        var out = raw
        for (k, f) in raw where !k.hasPrefix("#") { out[k] = f.offsetBy(dx: v.minX, dy: v.minY - offset) }
        return out
    }
    /// Records an item's frames (only real changes are published).
    func setFrame(_ id: String, _ f: CGRect) {
        if selection.frames[id] != f { selection.frames[id] = f }
    }

    struct Section: Identifiable {
        let id: String
        let title: String?
        let items: [MenuExtra]
    }

    var sections: [Section] {
        let st = Settings.shared
        let visible = st.ordered(items.filter { !st.hiddenKeys.contains($0.cacheKey) })
        // List search: matches gather at the top (the rest of the fixed-size shelf stays empty).
        // Grid search keeps every section as is and dims the tiles that don't match.
        if isSearching && st.layout == .list {
            let hits = visible.filter(matches)
            return hits.isEmpty ? [] : [Section(id: "results", title: nil, items: hits)]
        }
        let pinned = visible.filter { st.pinnedKeys.contains($0.cacheKey) }
        var rest = visible.filter { !st.pinnedKeys.contains($0.cacheKey) }
        var out: [Section] = []
        if !pinned.isEmpty { out.append(Section(id: "pinned", title: L("Pinned"), items: pinned)) }
        if st.groupHidden {
            let hidden = rest.filter { $0.hiddenHere && !$0.notInBar }
            let off = rest.filter(\.notInBar)
            rest = rest.filter { !$0.hiddenHere }
            if !hidden.isEmpty { out.append(Section(id: "hidden", title: L("Hidden in the menu bar"), items: hidden)) }
            if !off.isEmpty { out.append(Section(id: "off", title: L("Not in the menu bar"), items: off)) }
        }
        if !rest.isEmpty { out.append(Section(id: "rest", title: out.isEmpty ? nil : L("Menu bar"), items: rest)) }
        return out
    }

    /// What the keyboard moves through: only matches while searching (dimmed tiles are skipped).
    var flat: [MenuExtra] {
        let all = sections.flatMap(\.items)
        return isSearching ? all.filter(matches) : all
    }
    var selected: MenuExtra? { flat.first { $0.id == selectedID } }

    func move(_ delta: Int) {
        let f = flat
        guard !f.isEmpty else { return }
        let i = f.firstIndex { $0.id == selectedID } ?? (delta > 0 ? -1 : f.count)
        selectedID = f[max(0, min(f.count - 1, i + delta))].id
    }
}

struct SizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

/// A shape that hangs from the top edge like the notch: concave flares where it meets
/// the screen edge, rounded bottom corners. Both radii animate, so it can morph out of the notch.
struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }

    func path(in r: CGRect) -> Path {
        let t = min(topRadius, r.width / 4), b = min(bottomRadius, (r.width - 2 * t) / 2, r.height / 2)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + t, y: r.minY + t), control: CGPoint(x: r.minX + t, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + t, y: r.maxY - b))
        p.addQuadCurve(to: CGPoint(x: r.minX + t + b, y: r.maxY), control: CGPoint(x: r.minX + t, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - t - b, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - t, y: r.maxY - b), control: CGPoint(x: r.maxX - t, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - t, y: r.minY + t))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - t, y: r.minY))
        p.closeSubpath()
        return p
    }
}

/// Outline of the shelf, shared by the live panel (Core Animation) and previews (SwiftUI):
/// a "neck" exactly as wide as the notch fills the menu bar height, and the body widens only
/// *below* the menu bar, so the shelf never sits on top of real menu bar items. Smooth concave
/// shoulders join neck and body. Coordinates are y-down. The path always has the same elements,
/// so Core Animation can interpolate between the closed (just the notch) and open outlines.
enum ShelfPath {
    static func make(cx: CGFloat, top: CGFloat = 0, neckWidth: CGFloat, neckHeight: CGFloat,
                     bodyWidth: CGFloat, bodyBottom: CGFloat,
                     shoulder: CGFloat = 12, topCorner: CGFloat = 18, bottomCorner: CGFloat = 26) -> CGPath {
        let nw = max(neckWidth, 0)
        let nl = cx - nw / 2, nr = cx + nw / 2
        let bt = top + neckHeight
        let bb = max(bodyBottom, bt)
        let bodyH = bb - bt
        let bw = max(bodyWidth, nw)
        let minX = cx - bw / 2, maxX = cx + bw / 2
        let side = max(nl - minX, 0)
        let s = nw > 0 ? max(0, min(shoulder, bodyH / 2, side / 2)) : 0
        let tc = max(0, min(topCorner, bodyH / 2, side - s))
        let bc = max(0, min(bottomCorner, bodyH - tc, bw / 2))
        let p = CGMutablePath()
        p.move(to: CGPoint(x: nl, y: top))
        p.addLine(to: CGPoint(x: nl, y: bt - s))
        p.addQuadCurve(to: CGPoint(x: nl - s, y: bt), control: CGPoint(x: nl, y: bt))
        p.addLine(to: CGPoint(x: minX + tc, y: bt))
        p.addQuadCurve(to: CGPoint(x: minX, y: bt + tc), control: CGPoint(x: minX, y: bt))
        p.addLine(to: CGPoint(x: minX, y: bb - bc))
        p.addQuadCurve(to: CGPoint(x: minX + bc, y: bb), control: CGPoint(x: minX, y: bb))
        p.addLine(to: CGPoint(x: maxX - bc, y: bb))
        p.addQuadCurve(to: CGPoint(x: maxX, y: bb - bc), control: CGPoint(x: maxX, y: bb))
        p.addLine(to: CGPoint(x: maxX, y: bt + tc))
        p.addQuadCurve(to: CGPoint(x: maxX - tc, y: bt), control: CGPoint(x: maxX, y: bt))
        p.addLine(to: CGPoint(x: nr + s, y: bt))
        p.addQuadCurve(to: CGPoint(x: nr, y: bt - s), control: CGPoint(x: nr, y: bt))
        p.addLine(to: CGPoint(x: nr, y: top))
        p.closeSubpath()
        return p
    }
}

/// SwiftUI wrapper of ShelfPath (used for off-screen previews).
struct NeckShape: Shape {
    var neckWidth: CGFloat
    var neckHeight: CGFloat
    func path(in r: CGRect) -> Path {
        Path(ShelfPath.make(cx: r.midX, top: r.minY, neckWidth: neckWidth, neckHeight: neckHeight,
                            bodyWidth: r.width, bodyBottom: r.maxY))
    }
}

/// Wraps tiles into rows, centered.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var maxWidth: CGFloat = 520

    private func rows(_ subviews: Subviews, width: CGFloat) -> [[(Int, CGSize)]] {
        var rows: [[(Int, CGSize)]] = [[]]
        var x: CGFloat = 0
        for (i, v) in subviews.enumerated() {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > width && !rows[rows.count - 1].isEmpty { rows.append([]); x = 0 }
            rows[rows.count - 1].append((i, s)); x += s.width + spacing
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = min(proposal.width ?? maxWidth, maxWidth)
        let rs = rows(subviews, width: width)
        let w = rs.map { $0.reduce(0) { $0 + $1.1.width } + spacing * CGFloat(max($0.count - 1, 0)) }.max() ?? 0
        let h = rs.map { $0.map(\.1.height).max() ?? 0 }.reduce(0, +) + spacing * CGFloat(max(rs.count - 1, 0))
        return CGSize(width: w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            let rw = row.reduce(0) { $0 + $1.1.width } + spacing * CGFloat(max(row.count - 1, 0))
            let rh = row.map(\.1.height).max() ?? 0
            var x = bounds.minX + (bounds.width - rw) / 2
            for (i, s) in row {
                subviews[i].place(at: CGPoint(x: x, y: y + (rh - s.height) / 2), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += rh + spacing
        }
    }
}

struct ShelfRoot: View {
    @ObservedObject var model: ShelfModel
    @ObservedObject var settings: Settings

    var body: some View {
        let open = model.open
        let cs = model.contentSize == .zero ? CGSize(width: 320, height: 160) : model.contentSize
        ZStack(alignment: .top) {
            background(open: open, cs: cs)
            ShelfContent(model: model, settings: settings)
                .fixedSize()
                .opacity(open ? 1 : 0)
                .scaleEffect(open ? 1 : 0.9, anchor: .top)
                .blur(radius: open ? 0 : 5)
                .modifier(DarkIf(on: !model.glass))
        }
        .padding(.top, model.glass ? model.topInset + 6 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private func background(open: Bool, cs: CGSize) -> some View {
        if model.glass {
            let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
            GlassFill(shape: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                .frame(width: open ? cs.width : cs.width * 0.7, height: open ? cs.height : cs.height * 0.3)
                .opacity(open ? 1 : 0)
                .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
        } else {
            NeckShape(neckWidth: model.closedSize.width, neckHeight: model.topInset)
                .fill(Color.black)
                .frame(width: open ? cs.width : model.closedSize.width,
                       height: open ? cs.height : model.topInset)
                .shadow(color: .black.opacity(open ? 0.4 : 0), radius: 22, y: 10)
        }
    }
}

struct GlassFill<S: Shape>: View {
    let shape: S
    var body: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            shape.fill(.ultraThinMaterial)
        }
    }
}

struct DarkIf: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.environment(\.colorScheme, .dark) } else { content }
    }
}

struct ShelfContent: View {
    @ObservedObject var model: ShelfModel
    @ObservedObject var settings: Settings
    @ObservedObject private var switching = MenuBarSwitchState.shared
    /// Measuring the other layout ahead of a switch (see ShelfController.prepareLayoutSwitch).
    var layoutOverride: ShelfLayout? = nil
    /// With layoutOverride: the size of a copy made for a layout change (nil: measure, take what it needs).
    var sizeOverride: CGSize? = nil
    private var layout: ShelfLayout { layoutOverride ?? settings.layout }
    /// A copy made for a layout change shows the ends of its own scroll position.
    @Environment(\.edgeSource) private var edgeSource

    /// Center-out cascade: tiles nearest the notch (horizontal middle, top row) appear first.
    private func revealDelay(_ item: MenuExtra, index: Int) -> Double {
        guard let f = model.itemFrames[item.id], model.contentSize.width > 0 else { return min(0.3, 0.02 * Double(index)) }
        let dx = abs(f.midX - model.contentSize.width / 2) / 46
        let row = Double(Int(max(f.minY - 60, 0) / 46))
        return min(0.3, 0.035 + 0.022 * Double(dx) + 0.045 * row)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.glass { Color.clear.frame(width: 1, height: model.topInset + 2) }
            header.modifier(Tracked(model: model, id: "#header"))
            itemsArea
            footer.modifier(Tracked(model: model, id: "#footer"))
        }
        .padding(.horizontal, 16)
        .padding(.top, model.glass ? 12 : 0)
        .padding(.bottom, 12)
        .frame(minWidth: 340, alignment: .leading)
        // While open, the content keeps the size it opened with (see ShelfModel.lockedSize). A copy made for a layout
        // change gets the size it will have; measured for a layout given explicitly, the content takes what it needs.
        .frame(width: layoutOverride == nil ? model.lockedSize?.width : sizeOverride?.width,
               height: layoutOverride == nil ? model.lockedSize?.height : sizeOverride?.height, alignment: .top)
        // The action card of a right-clicked item, over the content (it never changes the shelf's size).
        .coordinateSpace(name: "shelfContent")
        .overlay(alignment: .topLeading) { actionCard }
    }

    /// The sections, in a scrolling area: it takes what the shelf leaves between header and footer, which is all
    /// they need unless that would be taller than the screen allows (ShelfController.fit).
    private var itemsArea: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) { sectionsBody }
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The selection highlight: one shape behind the items that glides to the selected one.
                .background(alignment: .topLeading) {
                    SelectionHighlight(selection: model.selection, list: layout == .list, motion: settings.effectiveAnimation == .full)
                }
                .coordinateSpace(name: "shelfScroll")
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.never)
        .modifier(Tracked(model: model, id: "#viewport"))
        .modifier(ScrollEdges(selection: edgeSource ?? model.selection))
    }

    @ViewBuilder
    private var sectionsBody: some View {
        let sections = model.sections
            if model.isSearching && model.flat.isEmpty && layout == .list {
                VStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 20, weight: .light))
                    Text(L("Nothing matches “%@”", model.query)).font(.system(size: 12))
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            ForEach(sections) { s in
                VStack(alignment: .leading, spacing: 6) {
                    if let t = s.title {
                        HStack(spacing: 5) {
                            if s.id == "hidden" { Circle().fill(Color.orange).frame(width: 5, height: 5) }
                            if s.id == "pinned" { Image(systemName: "star.fill").font(.system(size: 8)) }
                            Text(t)
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 2)
                        .modifier(Tracked(model: model, id: "~section-" + s.id, space: "shelfScroll"))
                    }
                    if layout == .list {
                        VStack(spacing: 2) {
                            ForEach(s.items) { item in
                                ListRow(model: model,
                                        revealed: model.revealed,
                                        revealDelay: min(0.3, 0.03 + 0.022 * Double(model.flat.firstIndex { $0.id == item.id } ?? 0)),
                                        item: item,
                                        icon: icon(item),
                                        pinned: settings.pinnedKeys.contains(item.cacheKey),
                                        forceMono: settings.iconStyle == .monochrome,
                                        onPick: { model.onPick?(item) })
                                .modifier(Switching(on: switching.isPending(item)))
                                .transition(.opacity)
                            }
                        }
                        // Matches slide up into place as the search narrows; misses fade out.
                        .animation(settings.effectiveAnimation == .full ? .spring(response: 0.3, dampingFraction: 0.86) : nil,
                                   value: model.query)
                    } else {
                    FlowLayout(spacing: 6, maxWidth: 520) {
                        ForEach(Array(s.items.enumerated()), id: \.element.id) { index, item in
                            TileView(model: model,
                                     dimmed: model.isDimmed(item),
                                     revealed: model.revealed,
                                     revealDelay: revealDelay(item, index: index),
                                     item: item,
                                     icon: icon(item),
                                     showLabel: settings.showLabels,
                                     forceMono: settings.iconStyle == .monochrome,
                                     onPick: { model.onPick?(item) })
                            .modifier(Switching(on: switching.isPending(item)))
                        }
                    }
                    }
                }
            }
    }

    @ViewBuilder
    private var actionCard: some View {
        if let id = model.actionsFor, let item = model.items.first(where: { $0.id == id }), let f = model.itemFrames[id] {
            let size = model.lockedSize ?? model.contentSize
            let card = ItemActionCard.size(for: item)
            let x = min(max(f.minX, 10), max(10, size.width - card.width - 10))
            let below = f.maxY + 6
            let y = below + card.height <= size.height - 6 ? below : max(6, f.minY - card.height - 6)
            ZStack(alignment: .topLeading) {
                // A click anywhere else in the shelf only closes the card.
                Color.black.opacity(0.001).contentShape(Rectangle())
                    .onTapGesture { model.actionsFor = nil }
                ItemActionCard(item: item, icon: icon(item), forceMono: settings.iconStyle == .monochrome,
                               pinned: settings.pinnedKeys.contains(item.cacheKey)) { action in
                    model.onAction?(item, action)
                }
                .frame(width: card.width)
                .offset(x: x, y: y)
                .transition(.scale(scale: 0.94, anchor: y >= below ? .top : .bottom).combined(with: .opacity))
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }

    private func icon(_ item: MenuExtra) -> IconImage? {
        if let frozen = model.iconSnapshot[item.id] { return frozen }
        return IconCache.shared.cached(item) ?? IconCache.fallback(item)
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                // Text and caret sit flush, like a real text field (no stack spacing between them).
                HStack(spacing: 0) {
                    if !model.query.isEmpty { Text(model.query).foregroundStyle(.primary) }
                    if model.searchFocused {
                        Caret(since: model.lastTyped).padding(.leading, model.query.isEmpty ? 0 : 1)
                    }
                    if model.query.isEmpty {
                        Text(L("Type to search")).foregroundStyle(.tertiary)
                            .padding(.leading, model.searchFocused ? 2 : 0)
                    }
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Capsule().fill(Color.primary.opacity(model.searchFocused ? 0.11 : 0.08)))
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(model.searchFocused ? 0.45 : 0), lineWidth: 1))
            .contentShape(Capsule())
            .onTapGesture { model.onFocusSearch?() }

            LayoutToggle(layout: layout) { model.onLayout?($0) }
                .modifier(Tracked(model: model, id: "#toggle"))

            Button { model.onSettings?() } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 12))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(L("Settings (⌘,)"))
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if model.isSearching && model.flat.isEmpty {
                // The list says it in the middle of the shelf; the grid keeps its tiles, so it says it here.
                Text(layout == .grid ? L("Nothing matches “%@”", model.query) : "")
                    .lineLimit(1).truncationMode(.middle)
            } else if let p = switching.pending {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(p.on ? L("Showing %@ in the menu bar…", p.name) : L("Hiding %@ from the menu bar…", p.name))
                }
                .lineLimit(1)
            } else {
                FooterStatus(model: model, selection: model.selection)
            }
            Spacer(minLength: 12)
            KeyHint(key: layout == .list ? "↑↓" : "←→", label: L("Move"))
            KeyHint(key: "⏎", label: L("Open"))
            KeyHint(key: "esc", label: L("Close"))
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .padding(.top, 2)
    }
}

/// Records a view's frame in the shelf content's space under `id` (the header, section titles and footer
/// travel with the items when the layout changes; the toggle's frame tells when the pointer heads for it).
struct Tracked: ViewModifier {
    let model: ShelfModel
    let id: String
    /// Items are recorded in the scrolled content's space, the rest in the shelf content's.
    var space = "shelfContent"
    /// Off for the copy of the content that is only measured: its frames are not the shelf's.
    @Environment(\.recordsFrames) private var records
    /// Where the frames go instead of the shelf's model (the copy laid out ahead of a layout change).
    @Environment(\.frameSink) private var sink
    func body(content: Content) -> some View {
        if !records { content } else { tracked(content) }
    }
    private func tracked(_ content: Content) -> some View {
        let put: (CGRect) -> Void = { f in if let sink { sink(id, f) } else { model.setFrame(id, f) } }
        return content.background(GeometryReader { g in
            Color.clear
                .onAppear { put(g.frame(in: .named(space))) }
                .onChange(of: g.frame(in: .named(space))) { _, f in put(f) }
        })
    }
}

extension EnvironmentValues {
    @Entry var recordsFrames = true
    @Entry var frameSink: ((String, CGRect) -> Void)? = nil
    /// Off in the copy laid out ahead of a layout change: its picture must not show a highlight.
    @Entry var showsSelection = true
    @Entry var edgeSource: ShelfSelection? = nil
}

/// The ends of the scrolling area when there is more past them: a chevron shows the way (resting the pointer on it
/// scrolls, like the arrows of a long menu; see ShelfController.edgeScroll), and the items fade out there (a Core
/// Animation mask on the scroll view, set only while there is more: a SwiftUI mask made SwiftUI redraw the whole
/// area for every frame of the highlight's movement and of scrolling, and dropped 60 % of the frames).
struct ScrollEdges: ViewModifier {
    @ObservedObject var selection: ShelfSelection
    static let band: CGFloat = 22
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) { chevron("chevron.compact.up").opacity(selection.moreAbove ? 1 : 0) }
            .overlay(alignment: .bottom) { chevron("chevron.compact.down").opacity(selection.moreBelow ? 1 : 0) }
            .animation(.easeOut(duration: 0.15), value: selection.moreAbove)
            .animation(.easeOut(duration: 0.15), value: selection.moreBelow)
    }
    private func chevron(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary)
            .frame(height: Self.band).allowsHitTesting(false)
    }
}

/// Grid ⇄ list, in the header: two icons in a capsule, the current one on a plate that slides to the other.
struct LayoutToggle: View {
    let layout: ShelfLayout
    let pick: (ShelfLayout) -> Void
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            ForEach([ShelfLayout.grid, .list]) { l in
                Button { pick(l) } label: {
                    Image(systemName: l == .grid ? "square.grid.2x2" : "list.bullet")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 30, height: 24)
                        .foregroundStyle(l == layout ? Color.primary : Color.secondary)
                        .background {
                            if l == layout {
                                Capsule().fill(Color.primary.opacity(0.14)).matchedGeometryEffect(id: "plate", in: ns)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(l == .grid ? L("Grid (⌘1)") : L("List (⌘2)"))
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .animation(Settings.shared.effectiveAnimation == .full ? .spring(response: 0.25, dampingFraction: 0.85) : nil, value: layout)
    }
}

/// The footer's left side: the selected item, or what the shelf holds. Watches the selection on its own,
/// so hovering re-renders this line and not the whole shelf.
private struct FooterStatus: View {
    let model: ShelfModel
    @ObservedObject var selection: ShelfSelection

    var body: some View {
        if let s = model.selected {
            Text(s.displayName + (s.notInBar ? L(" · not in the menu bar") : s.hiddenHere ? L(" · hidden in the menu bar") : ""))
                .lineLimit(1).truncationMode(.middle)
        } else {
            let hidden = model.items.filter { $0.hiddenHere && !$0.notInBar }.count, off = model.items.filter(\.notInBar).count
            Text(hidden > 0 && off > 0 ? L("%ld items · %ld hidden · %ld not in the menu bar", model.items.count, hidden, off)
                 : hidden > 0 ? L("Hidden in the menu bar: %2$ld of %1$ld", model.items.count, hidden)
                 : off > 0 ? L("%ld items · %ld not in the menu bar", model.items.count, off)
                 : L("%ld items", model.items.count))
        }
    }
}

/// The selection highlight: a single shape behind the items that moves to the selected one.
/// Only its position animates; the items themselves are never redrawn for it.
struct SelectionHighlight: View {
    @ObservedObject var selection: ShelfSelection
    let list: Bool
    let motion: Bool
    @Environment(\.showsSelection) private var showsSelection
    /// Appearing after having been hidden is a fade in place, not a slide from elsewhere.
    @State private var shown = false

    /// The highlighted area of an item: list frames hold the icon column of a 420 × 38 row that starts 10 pt to its left.
    static func area(_ f: CGRect, list: Bool) -> CGRect {
        list ? CGRect(x: f.minX - 10, y: f.midY - 19, width: 420, height: 38) : f
    }

    /// Quick and without bounce, so it reads as attached to the pointer: a stiff, nearly critically damped
    /// spring (response 0.14 s) that leaves already moving, so the first frames after a hover show motion.
    /// Interpolating springs add up when retargeted, so a pointer sweeping across rows gets one smooth glide.
    /// (Compared with --hover-bench against 0.16 s and 0.12 s springs without the push; see docs/testing.md.)
    static let glide: Animation = {
        let w = 2 * Double.pi / 0.14
        return .interpolatingSpring(mass: 1, stiffness: w * w, damping: 2 * 0.9 * w, initialVelocity: 8)
    }()

    var body: some View {
        let r = selection.hidden || !showsSelection ? nil : selection.id.flatMap { selection.frames[$0] }.map { Self.area($0, list: list) }
        let radius: CGFloat = list ? 10 : 12
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Color.accentColor.opacity(0.3))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1.5))
            .frame(width: r?.width ?? 0, height: r?.height ?? 0)
            .offset(x: r?.minX ?? 0, y: r?.minY ?? 0)
            .opacity(r == nil ? 0 : 1)
            .animation(motion && shown && r != nil ? Self.glide : nil, value: r)
            .allowsHitTesting(false)
            .onChange(of: r == nil) { _, hidden in shown = !hidden }
            .onAppear { shown = r != nil }
    }
}

/// One row of the list layout: icon, name, owning app, hidden/pinned badges.
struct ListRow: View {
    let model: ShelfModel
    let revealed: Bool
    let revealDelay: Double
    let item: MenuExtra
    let icon: IconImage?
    let pinned: Bool
    let forceMono: Bool
    let onPick: () -> Void
    private var motion: Bool { Settings.shared.effectiveAnimation == .full }

    private var secondary: String {
        if item.shortName != item.appName { return item.appName }
        let d = !item.title.isEmpty && item.title != item.shortName ? item.title : item.detail
        return d == "StatusItem" ? "" : d
    }

    /// Text-like icons (the clock, timers, "35%") are too wide for the icon column: show a symbol
    /// there and the captured content on the right, at its real size, like a value.
    private var isWide: Bool {
        guard let s = icon?.image.size, s.height > 0 else { return false }
        return s.width / s.height > 1.9
    }
    /// Wide icons: a symbol (system items) or the app's own icon in the icon column.
    private var leadingIcon: IconImage? { isWide ? (DemoContent.listSymbol(for: item) ?? IconCache.fallback(item) ?? icon) : icon }

    var body: some View {
        HStack(spacing: 12) {
            IconView(icon: leadingIcon, forceMono: forceMono, maxWidth: 28)
                .frame(width: 34)
                .modifier(Tracked(model: model, id: item.id, space: "shelfScroll"))
            VStack(alignment: .leading, spacing: 1) {
                Text(item.shortName).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
                if !secondary.isEmpty {
                    Text(secondary).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            if isWide {
                IconView(icon: icon, forceMono: forceMono, maxWidth: 170).opacity(0.85)
            }
            if pinned { Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(.yellow) }
            if item.hiddenHere {
                Text(item.notInBar ? L("Not shown") : L("Hidden"))
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill((item.notInBar ? Color.gray : Color.orange).opacity(0.2)))
                    .foregroundStyle(item.notInBar ? Color.secondary : Color.orange)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 420, height: 38)
        // No hover tint of its own: the selection highlight follows the pointer (two highlights would chase each other).
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .opacity(revealed ? 1 : 0)
        .offset(y: revealed ? 0 : -8)
        .animation(revealed && motion ? .spring(response: 0.38, dampingFraction: 0.78).delay(revealDelay) : nil, value: revealed)
        .onTapGesture(perform: onPick)
        .help(item.displayName)
    }
}

/// A text-field caret: solid right after a keystroke, then blinking on/off every 0.53 s (the macOS rate).
struct Caret: View {
    let since: Date
    var body: some View {
        TimelineView(.periodic(from: since, by: 0.53)) { ctx in
            let phase = Int(max(ctx.date.timeIntervalSince(since), 0) / 0.53) % 2
            RoundedRectangle(cornerRadius: 0.75)
                .fill(Color.accentColor)
                .frame(width: 1.5, height: 15)
                .opacity(phase == 0 ? 1 : 0)
        }
    }
}

struct KeyHint: View {
    let key: String
    let label: String
    var body: some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1)))
            Text(label)
        }
    }
}

struct TileView: View {
    let model: ShelfModel
    let dimmed: Bool
    let revealed: Bool
    let revealDelay: Double
    let item: MenuExtra
    let icon: IconImage?
    let showLabel: Bool
    let forceMono: Bool
    let onPick: () -> Void
    @State private var hover = false
    private var motion: Bool { Settings.shared.effectiveAnimation == .full }

    var body: some View {
        VStack(spacing: 4) {
            IconView(icon: icon, forceMono: forceMono)
            if showLabel {
                Text(item.shortName)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 76)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, showLabel ? 8 : 9)
        .frame(minWidth: 42, minHeight: 38)
        // The tile's resting plate; the selection highlight (behind it) shows where the pointer is.
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.06)))
        .overlay(alignment: .topTrailing) {
            if item.hiddenHere {
                Circle().fill(item.notInBar ? Color.gray : Color.orange).frame(width: 6, height: 6).padding(5)
            }
        }
        .scaleEffect(hover && motion && !dimmed ? 1.07 : 1)
        // Search: non-matches fade back in place and can't be hovered or clicked.
        .saturation(dimmed ? 0 : 1)
        .opacity(dimmed ? 0.22 : 1)
        .animation(motion ? .easeOut(duration: 0.16) : nil, value: dimmed)
        .allowsHitTesting(!dimmed)
        // Staggered entrance: drift down out of the notch, fade and settle.
        .opacity(revealed ? 1 : 0)
        .scaleEffect(revealed ? 1 : 0.86, anchor: .top)
        .offset(y: revealed ? 0 : -10)
        .animation(revealed && motion ? .spring(response: 0.42, dampingFraction: 0.72).delay(revealDelay) : nil, value: revealed)
        .animation(motion ? .spring(response: 0.22, dampingFraction: 0.65) : nil, value: hover)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .modifier(Tracked(model: model, id: item.id, space: "shelfScroll"))
        // Only the tile's little pop; which item is selected follows the pointer in ShelfController.pointerMoved.
        .onHover { hover = $0 }
        .onTapGesture(perform: onPick)
        .help(item.displayName)
    }

}

struct IconView: View {
    let icon: IconImage?
    let forceMono: Bool
    var maxWidth: CGFloat = 170

    /// Natural menu bar size (capped at 20pt tall), shrunk to fit `maxWidth`.
    private func fit(_ s: CGSize) -> (CGFloat, CGFloat) {
        var h = min(s.height, 20)
        var w = s.height > 0 ? s.width * h / s.height : h
        if w > maxWidth { h *= maxWidth / w; w = maxWidth }
        return (w, h)
    }

    var body: some View {
        if let icon {
            let (w, h) = fit(icon.image.size)
            Image(nsImage: icon.image)
                .renderingMode(icon.mono || forceMono ? .template : .original)
                .resizable()
                .interpolation(.high)
                .frame(width: w, height: h)
                .foregroundStyle(.primary)
        } else {
            Image(systemName: "app.dashed").font(.system(size: 16)).foregroundStyle(.secondary)
        }
    }
}

/// An item whose app is being shown or hidden in the menu bar: dimmed, a spinner on it, and not clickable until done.
struct Switching: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content
            .opacity(on ? 0.45 : 1)
            .overlay { if on { ProgressView().controlSize(.small) } }
            .allowsHitTesting(!on)
            .animation(.easeOut(duration: 0.15), value: on)
    }
}

enum ItemAction { case open, hide, show, pin, quit }

/// What a right-click on an item shows: a card in the shelf's own style with what can be done with that item.
struct ItemActionCard: View {
    let item: MenuExtra
    let icon: IconImage?
    let forceMono: Bool
    let pinned: Bool
    let onAction: (ItemAction) -> Void
    @ObservedObject private var switching = MenuBarSwitchState.shared

    static let rowHeight: CGFloat = 32
    static func size(for item: MenuExtra) -> CGSize {
        // Header, rows, and for apps the separate quit row under a divider.
        CGSize(width: 248, height: 52 + rowHeight * CGFloat(item.isSystem ? 2 : 4) + (item.isSystem ? 14 : 27))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                IconView(icon: icon, forceMono: forceMono, maxWidth: 40).frame(width: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.shortName).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    Text(status).font(.system(size: 10.5)).foregroundStyle(statusColor).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).frame(height: 52)
            Divider().opacity(0.4).padding(.horizontal, 8)
            VStack(spacing: 2) {
                row(L("Open"), "arrow.up.forward.app") { onAction(.open) }
                if !item.isSystem {
                    if switching.isPending(item) {
                        progressRow
                    } else if item.notInBar {
                        row(L("Show in the Menu Bar"), "eye", disabled: switching.pending != nil) { onAction(.show) }
                    } else {
                        row(L("Hide from the Menu Bar"), "eye.slash", disabled: switching.pending != nil) { onAction(.hide) }
                    }
                }
                row(pinned ? L("Unpin") : L("Pin to front"), pinned ? "pin.slash" : "pin") { onAction(.pin) }
                // Apart from the rest, and red when pointed at: it ends the app, not just its menu bar item.
                if !item.isSystem {
                    Divider().opacity(0.4).padding(.horizontal, 2).padding(.vertical, 4)
                    ActionRow(title: L("Quit %@", item.appName), symbol: "xmark.circle", disabled: switching.isPending(item),
                              tint: .red) { onAction(.quit) }
                }
            }
            .padding(6)
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(white: 0.13)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
    }

    private var status: String {
        item.notInBar ? L("Not in the menu bar") : item.hiddenHere ? L("Hidden in the menu bar") : L("In the menu bar")
    }
    private var statusColor: Color { item.notInBar ? .secondary : item.hiddenHere ? .orange : .secondary }

    private var progressRow: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).frame(width: 18)
            Text(switching.pending?.on == true ? L("Showing %@ in the menu bar…", item.appName) : L("Hiding %@ from the menu bar…", item.appName))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8).frame(height: Self.rowHeight)
    }

    private func row(_ title: String, _ symbol: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        ActionRow(title: title, symbol: symbol, disabled: disabled, action: action)
    }
}

private struct ActionRow: View {
    let title: String
    let symbol: String
    let disabled: Bool
    var tint: Color = .accentColor
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium)).frame(width: 18)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8).frame(height: ItemActionCard.rowHeight)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(hover && !disabled ? 0.85 : 0)))
            .foregroundStyle(hover && !disabled ? Color.white : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .onHover { hover = $0 }
    }
}
