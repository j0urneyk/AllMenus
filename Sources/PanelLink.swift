import Cocoa

/// The panel process's end of the socket to the small program that is always running (Agent/main.c), and the panel's
/// life: it is started when something is about to be shown, stays a moment for the next opening, and quits.
/// Run with any other argument than `--panel` (tests, `--show`) there is no agent and the process stays.
final class PanelLink {
    static let shared = PanelLink()
    static let active = CommandLine.arguments.contains("--panel")
    private static let fd: Int32 = 3

    /// What the agent asks for; see Agent/main.c for the letters.
    var handler: ((Character) -> Void)?
    /// Whether something is on screen or under way, so the process has to stay.
    var busy: () -> Bool = { false }

    private var source: DispatchSourceRead?
    private var heard: UInt8 = 0
    private var last = CACurrentMediaTime()
    private var timer: Timer?
    /// How long it stays with nothing to do. AM_LINGER: tests.
    private let linger = Double(ProcessInfo.processInfo.environment["AM_LINGER"] ?? "") ?? 15

    /// Starts listening. What was sent while the process was starting is handled right here.
    func start() {
        guard Self.active else { return }
        _ = fcntl(Self.fd, F_SETFL, O_NONBLOCK)
        _ = fcntl(Self.fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(Self.fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        read()
        let s = DispatchSource.makeReadSource(fileDescriptor: Self.fd, queue: .main)
        s.setEventHandler { [weak self] in self?.read() }
        s.resume()
        source = s
        timer = Timer.scheduledTimer(withTimeInterval: max(1, linger / 5), repeats: true) { [weak self] _ in self?.rest() }
        timer?.tolerance = 1
    }

    private func read() {
        var buf = [UInt8](repeating: 0, count: 64)
        while true {
            let n = Darwin.read(Self.fd, &buf, buf.count)
            if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
            // Closed: the agent is gone, or it lets this process go (see `rest`).
            guard n > 0 else { exit(0) }
            for b in buf[..<n] {
                heard &+= 1
                last = CACurrentMediaTime()
                handler?(Character(UnicodeScalar(b)))
            }
        }
    }

    /// The agent has sent something that hasn't been read yet.
    var pending: Bool {
        guard Self.active else { return false }
        var p = pollfd(fd: Self.fd, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, 0) > 0
    }

    func tell(_ line: String) {
        guard Self.active else { return }
        let bytes = Array((line + "\n").utf8)
        _ = bytes.withUnsafeBytes { write(Self.fd, $0.baseAddress, $0.count) }
    }

    /// Nothing to do for a while: asks to go. The agent agrees by closing the socket, unless it has sent something this
    /// process hasn't read yet (then that is handled first, and the process stays).
    private func rest() {
        if busy() { last = CACurrentMediaTime(); return }
        if CACurrentMediaTime() - last > linger { tell("x \(heard)") }
    }
}

/// Where the notches are, in global coordinates with a top-left origin. Known to the panel from its first moment on (the
/// agent passes them along), so the menu bar can be read on another thread while AppKit is still starting.
enum Notches {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var rects: [CGRect]? = ProcessInfo.processInfo.environment["AM_NOTCHES"].flatMap { s in
        let r = s.split(separator: ";").compactMap { one -> CGRect? in
            let v = one.split(separator: " ").compactMap { Double($0) }
            return v.count == 4 ? CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) : nil
        }
        return r.isEmpty ? nil : r
    }
    /// Nil until known (then only the main thread can find out, once AppKit is there).
    static var current: [CGRect]? { lock.withLock { rects } }

    /// Main thread: looks again, and tells the agent, which watches the pointer there.
    static func update() {
        let all = NSScreen.screens.compactMap { s -> CGRect? in
            guard let r = NotchTrigger.notchRect(on: s) else { return nil }
            return CGRect(x: r.minX, y: NSScreen.screens[0].frame.maxY - r.maxY, width: r.width, height: r.height)
        }
        lock.withLock { rects = all }
        PanelLink.shared.tell("g " + all.map { "\($0.minX) \($0.minY) \($0.width) \($0.height)" }.joined(separator: ";"))
    }
}
