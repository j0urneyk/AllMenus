// Judge for how soon the shelf can be read: plays the agent for a panel program, films the shelf while it opens, and lets
// macOS's own text recognition say when each item's name can be read. Nothing shows on screen and nothing takes the focus:
// with AM_OFFSTAGE the shelf hangs off the edge of the display by all but one transparent point, where it is still drawn.
//
//   swiftc -O -swift-version 5 Tests/film.swift -o Tests/film
//   Tests/film <app> [runs] [items] [cold] [strip.png]
//
// Times count from the pointer reaching the notch: the agent's hover delay (0.1 s) is part of them, and with "cold" (the
// panel program isn't running at that moment) also what the panel takes beyond that delay to be ready.
import Cocoa
import ScreenCaptureKit
import Vision

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
let cold = args.contains("cold"); args.removeAll { $0 == "cold" }
let strip = args.last?.hasSuffix(".png") == true ? args.removeLast() : nil
let app = args[0], runs = args.count > 1 ? Int(args[1])! : 3, items = args.count > 2 ? Int(args[2])! : 16
let hoverDelay = 100.0
func now() -> Double { CACurrentMediaTime() * 1000 }

final class Film: NSObject, SCStreamOutput {
    var frames: [(t: Double, image: CGImage)] = []
    let ci = CIContext(), lock = NSLock()
    var stream: SCStream?
    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of: SCStreamOutputType) {
        guard let a = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              a[.status] as? Int == SCFrameStatus.complete.rawValue, let p = CMSampleBufferGetImageBuffer(b),
              let shown = a[.displayTime] as? UInt64 else { return }
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        let i = CIImage(cvPixelBuffer: p)
        guard let cg = ci.createCGImage(i, from: i.extent) else { return }
        lock.withLock { frames.append((Double(shown) * Double(tb.numer) / Double(tb.denom) / 1e6, cg)) }
    }
    func start(_ id: CGWindowID, _ size: CGSize) async throws {
        let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let w = c.windows.first(where: { $0.windowID == id }) else { throw CocoaError(.featureUnsupported) }
        let g = SCStreamConfiguration()
        g.width = Int(size.width); g.height = Int(size.height)
        g.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        g.pixelFormat = kCVPixelFormatType_32BGRA; g.queueDepth = 8; g.showsCursor = false; g.backgroundColor = .clear
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: w), configuration: g, delegate: nil)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "film", qos: .userInteractive))
        try await s.startCapture()
        stream = s
    }
}

/// The panel's biggest window.
func shelfWindow(_ pid: pid_t) -> (CGWindowID, CGSize)? {
    let l = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    return l.compactMap { w -> (CGWindowID, CGSize)? in
        guard w[kCGWindowOwnerPID as String] as? pid_t == pid, w[kCGWindowIsOnscreen as String] as? Bool == true,
              let r = CGRect(dictionaryRepresentation: w[kCGWindowBounds as String] as! CFDictionary), r.height > 150 else { return nil }
        return (w[kCGWindowNumber as String] as! CGWindowID, r.size)
    }.max { $0.1.height < $1.1.height }
}

func names(_ image: CGImage) -> [(String, CGFloat)] {
    let r = VNRecognizeTextRequest(); r.recognitionLevel = .accurate; r.usesLanguageCorrection = false; r.recognitionLanguages = ["en-US"]
    try? VNImageRequestHandler(cgImage: image).perform([r])
    return (r.results ?? []).compactMap { o in o.topCandidates(1).first.map { ($0.string.lowercased().filter { !$0.isWhitespace }, o.boundingBox.midY) } }
}

struct Run { var first = 0.0, half = 0.0, all = 0.0, count = 0, start = 0.0, wait = 0.0, worst = 0.0, lost = 0 }

func film(_ n: Int) async throws -> Run? {
    var sv: [Int32] = [0, 0]; socketpair(AF_UNIX, SOCK_STREAM, 0, &sv)
    var fa: posix_spawn_file_actions_t?; posix_spawn_file_actions_init(&fa)
    for i: Int32 in 0..<3 { posix_spawn_file_actions_addinherit_np(&fa, i) }
    let log = NSTemporaryDirectory() + "film-\(getpid()).log"
    posix_spawn_file_actions_addopen(&fa, 2, log, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    posix_spawn_file_actions_adddup2(&fa, sv[1], 3)
    var at: posix_spawnattr_t?; posix_spawnattr_init(&at); posix_spawnattr_setflags(&at, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    var env = ProcessInfo.processInfo.environment
    if cold { env["AM_KEEP_COVER"] = "1" }   // the camera takes longer to set up than the shelf waits with its last look
    env["AM_DEMO"] = "1"; env["AM_DEMO_COUNT"] = "\(items)"; env["AM_OFFSTAGE"] = "1"; env["AM_TIMING"] = "1"; env["AM_LINGER"] = "60"
    let s = NSScreen.screens.first { $0.safeAreaInsets.top > 0 }!, l = s.auxiliaryTopLeftArea!, r = s.auxiliaryTopRightArea!
    env["AM_NOTCHES"] = "\(l.maxX) \(NSScreen.screens[0].frame.maxY - s.frame.maxY) \(r.minX - l.maxX) \(s.safeAreaInsets.top)"
    var exe = app + "/Contents/MacOS/AllMenusPanel"
    if !FileManager.default.fileExists(atPath: exe) { exe = app + "/Contents/MacOS/AllMenus" }   // up to 0.3.0: one program
    let argv = [exe, "--panel", "-layout", env["AM_FILM_LAYOUT"] ?? "list"].map { strdup($0) } + [nil], envp = env.map { strdup("\($0)=\($1)") } + [nil]
    var pid: pid_t = 0
    let t0 = now()
    guard posix_spawn(&pid, exe, &fa, &at, argv, envp) == 0 else { print("can't start \(exe)"); exit(1) }
    close(sv[1])
    defer { close(sv[0]); usleep(200_000); kill(pid, SIGKILL); var st: Int32 = 0; waitpid(pid, &st, 0) }
    func send(_ c: String) { _ = c.withCString { write(sv[0], $0, 1) } }
    send("w")
    let old = !exe.hasSuffix("Panel")
    try await Task.sleep(for: .seconds(old ? 3 : 0.6))
    if !cold && !old { send("u"); try await Task.sleep(for: .seconds(0.7)); send("w"); try await Task.sleep(for: .seconds(0.5)) }
    // Up to 0.3.0 the window is only put up on opening. The same window is used every time: open it once, then again.
    var found = shelfWindow(pid)
    if found == nil && old { send("h"); try await Task.sleep(for: .seconds(1)); found = shelfWindow(pid); send("x"); try await Task.sleep(for: .seconds(0.8)) }
    guard let (id, size) = found else { print("no shelf window"); return nil }
    let film = Film()
    try await film.start(id, size)
    try await Task.sleep(for: .seconds(0.3))
    film.lock.withLock { film.frames = film.frames.suffix(1) }
    let h = now()
    send("h")
    try await Task.sleep(for: .seconds(1.3))
    try? await film.stream?.stopCapture()
    let frames = film.lock.withLock { film.frames }.sorted { $0.t < $1.t }
    // Cold: what the start of the program took beyond the hover delay, from its own log ("staged" is when it could open).
    var wait = 0.0
    let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
    if cold {
        let ready = text.split(separator: "\n").compactMap { l -> Double? in l.contains("staged after") ? Double(l.split(separator: " ")[0]) : nil }.first
        guard let ready else { print("no \"staged\" in the log"); return nil }
        wait = max(0, ready - t0 + 17 - hoverDelay)   // the agent starts the panel 15 ms into the visit, which takes it 2 ms
    }
    guard let last = frames.last else { print("no frames"); return nil }
    // Every line of text there in the end, by its height in the picture.
    let final = names(last.image).filter { $0.0.count >= 3 }
    var seen: [Int: Double] = [:]
    var out = Run(count: final.count, wait: wait)
    out.start = (frames.first { $0.t > h }?.t ?? h) - h
    var gap = 0.0
    for (a, b) in zip(frames, frames.dropFirst()) where a.t > h && b.t < h + 400 { gap = max(gap, b.t - a.t) }
    out.worst = gap
    var done: Double?
    for f in frames where f.t > h {
        let here = names(f.image)
        for (i, want) in final.enumerated() where seen[i] == nil && here.contains(where: { abs($0.1 - want.1) < 0.03 && ($0.0 == want.0 || $0.0.contains(want.0) || want.0.contains($0.0) && $0.0.count >= 3) }) { seen[i] = f.t - h }
        if seen.count == final.count { done = done ?? f.t; if f.t > done! + 350 { break } }
        // Once a line can be read it has to stay: a flash of anything else counts against the shelf.
        if let d = done, f.t > d, final.contains(where: { want in !here.contains { abs($0.1 - want.1) < 0.03 } }) { out.lost += 1 }
    }
    let t = seen.values.sorted().map { $0 + hoverDelay + wait }
    guard t.count == final.count, !t.isEmpty else { print("  only \(t.count) of \(final.count) lines read"); return nil }
    out.first = t[0]; out.half = t[t.count / 2]; out.all = t.last!
    if let strip, n == 0 {
        let pick = [0, 17, 33, 50, 67, 83, 100, 133, 167, 200, 300, 400, 600].map { ms in frames.last { $0.t <= h + Double(ms) } ?? frames[0] }
        let k = CGFloat(0.5), W = Int(size.width * k), H = Int(size.height * k)
        let c = CGContext(data: nil, width: (W + 6) * pick.count, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(red: 0.42, green: 0.45, blue: 0.75, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: c.width, height: H))
        for (i, f) in pick.enumerated() { c.draw(f.image, in: CGRect(x: i * (W + 6), y: 0, width: W, height: H)) }
        try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: strip))
    }
    if ProcessInfo.processInfo.environment["AM_FILM_LOG"] != nil { print(text) }
    // AM_FILM_FRAMES=<folder>: what was on screen every 1/120 s from 50 ms before the opening on, over a plain background.
    if let dir = ProcessInfo.processInfo.environment["AM_FILM_FRAMES"], n == 0 {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for k in 0..<66 {
            let f = frames.last { $0.t <= h - 50 + Double(k) * 1000 / 120 } ?? frames[0]
            let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.setFillColor(CGColor(red: 0.42, green: 0.45, blue: 0.75, alpha: 1)); c.fill(CGRect(origin: .zero, size: size))
            c.draw(f.image, in: CGRect(origin: .zero, size: size))
            try? NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: String(format: "%@/%03d.png", dir, k)))
        }
    }
    return out
}

NSApplication.shared.setActivationPolicy(.prohibited)
Task {
    var all: [Run] = []
    for n in 0..<runs {
        if let r = try await film(n) {
            all.append(r)
            print(String(format: "  first line %4.0f ms · half %4.0f · all %d lines %4.0f   (first change %2.0f ms after the word, longest frame %2.0f ms, frames with a line gone again %d%@)", r.first, r.half, r.count, r.all, r.start, r.worst, r.lost, cold ? String(format: ", extra wait for the program %.0f ms", r.wait) : ""))
        }
    }
    func med(_ k: (Run) -> Double) -> Double { let v = all.map(k).sorted(); return v.isEmpty ? -1 : v[v.count / 2] }
    print(String(format: "%@ %@: from touching the notch, first line readable %.0f ms, half %.0f ms, all %.0f ms (median of %d)", (app as NSString).lastPathComponent, cold ? "cold" : "warm", med { $0.first }, med { $0.half }, med { $0.all }, all.count))
    exit(all.isEmpty ? 1 : 0)
}
NSApplication.shared.run()
