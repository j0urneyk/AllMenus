import Cocoa

/// What the panel learned about items that is only true for now, kept in a file because the panel process comes and goes:
/// the clicks items were seen to receive (valid while the item's app runs) and items whose press switches something
/// (kept until All Menus quits).
enum SessionMemory {
    private struct Click: Codable { let app: String; let event: Data }
    private struct Memory: Codable { var session = ""; var toggles: [String] = []; var clicks: [String: Click] = [:] }

    private static let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("AllMenus/session.plist")
    private static let lock = NSLock()
    /// The agent, while there is one: its end is All Menus quitting.
    private static let session = identity(PanelLink.active ? getppid() : getpid())
    nonisolated(unsafe) private static var memory: Memory = {
        var m = (try? PropertyListDecoder().decode(Memory.self, from: Data(contentsOf: file))) ?? Memory()
        if m.session != session { m.session = session; m.toggles = [] }
        m.clicks = m.clicks.filter { c in c.value.app == identity(pid_t(c.value.app.prefix { $0 != ":" }) ?? 0) }
        return m
    }()

    /// A process, told apart from a later one with the same number.
    private static func identity(_ pid: pid_t) -> String {
        var i = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &i, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return "" }
        return "\(pid):\(i.pbi_start_tvsec).\(i.pbi_start_tvusec)"
    }

    private static func save() {
        guard PanelLink.active else { return }   // tests and tools remember nothing
        let e = PropertyListEncoder(); e.outputFormat = .binary
        try? e.encode(memory).write(to: file, options: .atomic)
    }

    static func isToggle(_ key: String) -> Bool { lock.withLock { PanelLink.active && memory.toggles.contains(key) } }
    static func addToggle(_ key: String) { lock.withLock { if !memory.toggles.contains(key) { memory.toggles.append(key); save() } } }

    static func click(_ key: String, pid: pid_t) -> CGEvent? {
        lock.withLock {
            guard let c = memory.clicks[key], c.app == identity(pid) else { return nil }
            let e = CGEvent(withDataAllocator: nil, data: c.event as CFData)
            e?.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))   // the one field that isn't saved along
            return e
        }
    }
    static func setClick(_ key: String, pid: pid_t, _ event: CGEvent?) {
        lock.withLock {
            memory.clicks[key] = event?.data.map { Click(app: identity(pid), event: $0 as Data) }
            save()
        }
    }
}
