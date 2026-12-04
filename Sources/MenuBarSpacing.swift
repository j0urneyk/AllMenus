import Cocoa
import Security

/// Makes chosen apps' menu bar items narrower, so more of them fit next to the notch. Nothing is moved.
///
/// An item is as wide as its content plus a spacing of 16 points, which AppKit reads from the app's own preferences
/// (`NSStatusItemSpacing`) when the app creates the item. So a change shows once the app has been opened again.
/// What an app had there before is remembered and put back. Every write is read back before it counts.
final class MenuBarSpacing: ObservableObject {
    static let shared = MenuBarSpacing(UserDefaults.standard)
    static let normal = 16

    enum Level: String, CaseIterable, Identifiable {
        case normal, narrow, narrowest
        var id: String { rawValue }
        var points: Int? { self == .narrow ? 8 : self == .narrowest ? 2 : nil }
        var title: String {
            switch self {
            case .normal: L("Standard")
            case .narrow: L("Narrow")
            case .narrowest: L("Narrowest")
            }
        }
    }

    enum State: Equatable { case unchanged, inUse, waiting, waitingForNormal, sandboxed, failed }

    struct App: Identifiable {
        let id: String   // bundle identifier
        let name: String
        let icon: NSImage?
        let url: URL?
        let running: NSRunningApplication?
        let items: Int
        let sandboxed: Bool
        /// Apps inside other apps are started by those; opening them alone could do something else.
        var canReopen: Bool { running != nil && url != nil && !(url!.deletingLastPathComponent().path.contains(".app/")) }
    }

    @Published var level: Level { didSet { if level != oldValue { save(); apply() } } }
    /// Bundle identifiers of the apps the spacing is for.
    @Published private(set) var chosen: Set<String>
    @Published private(set) var apps: [App] = []
    @Published private(set) var reopening: Set<String> = []
    @Published private(set) var failed: Set<String> = []

    private let d: UserDefaults
    /// What each changed app had before: its value, or -1 for none.
    private var original: [String: Int]
    /// When each app's value last changed: a process older than that still uses the old one.
    private var changed: [String: Double]

    init(_ defaults: UserDefaults) {
        d = defaults
        level = Level(rawValue: d.string(forKey: "spacingLevel") ?? "") ?? .normal
        chosen = Set(d.stringArray(forKey: "spacingApps") ?? [])
        original = d.dictionary(forKey: "spacingOriginal") as? [String: Int] ?? [:]
        changed = d.dictionary(forKey: "spacingChanged") as? [String: Double] ?? [:]
    }

    private func save() {
        d.set(level.rawValue, forKey: "spacingLevel")
        d.set(Array(chosen).sorted(), forKey: "spacingApps")
        d.set(original, forKey: "spacingOriginal")
        d.set(changed, forKey: "spacingChanged")
    }

    // MARK: Choosing

    func set(_ id: String, _ on: Bool) {
        if on { chosen.insert(id) } else { chosen.remove(id) }
        save()
        apply()
    }

    func chooseAll() {
        chosen.formUnion(apps.filter { !$0.sandboxed }.map(\.id))
        save()
        apply()
    }

    /// Every app back to what it had before.
    func restoreAll() {
        chosen = []
        level = .normal
        save()
        apply()
    }

    /// Room gained, in points, once the chosen apps have been opened again.
    var gain: Int { level.points.map { p in apps.filter { chosen.contains($0.id) && !$0.sandboxed }.reduce(0) { $0 + $1.items } * (Self.normal - p) } ?? 0 }

    // MARK: Applying

    private func apply() {
        let sandboxed = Set(apps.filter(\.sandboxed).map(\.id))
        for id in chosen.union(original.keys) where !sandboxed.contains(id) {
            let now = Self.read(id)
            let wanted: Int?
            if chosen.contains(id), let p = level.points {
                if original[id] == nil { original[id] = now ?? -1 }
                wanted = p
            } else {
                guard let o = original[id] else { continue }
                wanted = o < 0 ? nil : o
            }
            var ok = true
            if now != wanted {
                ok = Self.write(id, wanted)
                if ok { changed[id] = Date().timeIntervalSince1970 }
            }
            if ok { failed.remove(id) } else { failed.insert(id) }
            // Back to what it was: nothing left to remember.
            if ok, !(chosen.contains(id) && level.points != nil) { original[id] = nil }
        }
        save()
        objectWillChange.send()
    }

    func state(_ a: App) -> State {
        if a.sandboxed { return .sandboxed }
        if failed.contains(a.id) { return .failed }
        let on = chosen.contains(a.id) && level.points != nil
        guard let t = changed[a.id] else { return .unchanged }
        if let r = a.running, let s = Self.started(r.processIdentifier), s < t { return on ? .waiting : .waitingForNormal }
        return on ? .inUse : .unchanged
    }

    // MARK: Apps

    /// Looks up the apps with menu bar items. Reading the menu bar takes a moment, so it is done off the main thread.
    func refresh() {
        DispatchQueue.global(qos: .userInitiated).async {
            let found = Self.find()
            DispatchQueue.main.async { self.apps = found }
        }
    }

    private static func find() -> [App] {
        var out: [String: App] = [:]
        for item in MenuExtras.enumerate() where !item.isSystem {
            guard let id = item.bundleID, let r = NSRunningApplication(processIdentifier: item.pid), r.bundleURL?.pathExtension == "app" else { continue }
            let n = (out[id]?.items ?? 0) + 1
            out[id] = App(id: id, name: r.localizedName ?? id, icon: r.icon, url: r.bundleURL, running: r, items: n,
                          sandboxed: out[id]?.sandboxed ?? isSandboxed(r.bundleURL!))
        }
        return out.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Sandboxed apps keep their preferences in a container of their own, which macOS guards from other apps.
    static func isSandboxed(_ url: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return true }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
        guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess else { return true }
        let e = (info as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        return e?["com.apple.security.app-sandbox"] as? Bool ?? false
    }

    /// Quits the app and opens it again. Only ever on the user's request: the app may ask about unsaved work, or refuse.
    func reopen(_ a: App, done: @escaping (Bool) -> Void = { _ in }) {
        guard a.canReopen, let r = a.running, let url = a.url, !reopening.contains(a.id) else { done(false); return }
        reopening.insert(a.id)
        r.terminate()
        DispatchQueue.global(qos: .userInitiated).async {
            let end = Date().addingTimeInterval(15)
            while !r.isTerminated, Date() < end { usleep(100_000) }
            guard r.isTerminated else {
                DispatchQueue.main.async { self.reopening.remove(a.id); done(false) }
                return
            }
            usleep(500_000)
            let c = NSWorkspace.OpenConfiguration()
            c.activates = false
            c.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: url, configuration: c) { app, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self.reopening.remove(a.id)
                    self.refresh()
                    done(app != nil)
                }
            }
        }
    }

    // MARK: Another app's preferences

    private static let key = "NSStatusItemSpacing" as CFString

    static func read(_ id: String) -> Int? {
        CFPreferencesSynchronize(id as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesCopyValue(key, id as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Int
    }

    /// True when the value reads back as written.
    static func write(_ id: String, _ value: Int?) -> Bool {
        CFPreferencesSetValue(key, value.map { $0 as CFNumber }, id as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(id as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else { return false }
        return read(id) == value
    }

    /// When a process was started. (`NSRunningApplication.launchDate` is missing for some apps.)
    private static func started(_ pid: pid_t) -> Double? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000
    }
}
