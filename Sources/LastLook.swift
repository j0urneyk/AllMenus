import Cocoa
import CryptoKit

/// A picture of the shelf as it last was, kept on disk (in the app's caches, next to the icons). The panel program, started
/// for an opening, needs about 60 ms to have a window and another 100 ms to lay the shelf out: the picture can be shown in
/// between, so the list is there when the pointer has rested on the notch. The real shelf takes its place at once when it is
/// ready, as a game shows its guess until the server answers. Nothing is ever clicked on the picture.
enum LastLook {
    struct Shelf {
        let image: CGImage
        /// The content's size in points.
        let size: CGSize
        /// What the picture is good for: the display, the settings and the version.
        let key: String
        /// What is in it: the items and their icons.
        let digest: String
    }
    private struct Header: Codable {
        let key: String, digest: String, size: CGSize
        let width: Int, height: Int, bytesPerRow: Int, bitsPerComponent: Int, bitsPerPixel: Int
        let bitmapInfo: UInt32, colors: Data
    }

    private static let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(DemoContent.enabled ? "AllMenus/last-look-demo" : "AllMenus/last-look")
    private static let queue = DispatchQueue(label: "allmenus.lastlook", qos: .userInteractive)
    nonisolated(unsafe) private static var shelf: Shelf?
    private static var enabled: Bool { PanelLink.active && ProcessInfo.processInfo.environment["AM_NO_LAST_LOOK"] == nil }

    /// Reads the picture on another thread, first thing in the process.
    static func preload() {
        guard enabled else { return }
        queue.async { shelf = read() }
    }
    static func load() -> Shelf? { enabled ? queue.sync { shelf } : nil }

    static func save(_ s: Shelf) {
        guard enabled else { return }
        queue.async(qos: .utility) {
            shelf = s
            guard let data = s.image.dataProvider?.data as Data?, let colors = s.image.colorSpace?.copyICCData() as Data?,
                  let packed = try? (data as NSData).compressed(using: .lz4) as Data else { return }
            let i = s.image
            let h = Header(key: s.key, digest: s.digest, size: s.size, width: i.width, height: i.height, bytesPerRow: i.bytesPerRow,
                           bitsPerComponent: i.bitsPerComponent, bitsPerPixel: i.bitsPerPixel, bitmapInfo: i.bitmapInfo.rawValue, colors: colors)
            let e = PropertyListEncoder(); e.outputFormat = .binary
            guard let head = try? e.encode(h) else { return }
            var out = withUnsafeBytes(of: UInt32(head.count).littleEndian) { Data($0) }
            out.append(head); out.append(packed)
            try? out.write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    private static func read() -> Shelf? {
        guard let d = try? Data(contentsOf: file), d.count > 4 else { return nil }
        let n = Int(d.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        guard d.count > 4 + n, let h = try? PropertyListDecoder().decode(Header.self, from: d.subdata(in: 4..<4 + n)),
              let raw = try? (d.subdata(in: 4 + n..<d.count) as NSData).decompressed(using: .lz4), raw.length >= h.bytesPerRow * h.height,
              let colors = CGColorSpace(iccData: h.colors as CFData), let from = CGDataProvider(data: raw as CFData),
              let image = CGImage(width: h.width, height: h.height, bitsPerComponent: h.bitsPerComponent, bitsPerPixel: h.bitsPerPixel,
                                  bytesPerRow: h.bytesPerRow, space: colors, bitmapInfo: CGBitmapInfo(rawValue: h.bitmapInfo),
                                  provider: from, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return Shelf(image: image, size: h.size, key: h.key, digest: h.digest)
    }

    /// A short name for some content.
    static func digest(_ parts: [String], _ images: [NSImage]) -> String {
        var h = SHA256()
        for p in parts { h.update(data: Data(p.utf8)); h.update(data: Data([0])) }
        for i in images {
            if let d = i.cgImage(forProposedRect: nil, context: nil, hints: nil)?.dataProvider?.data { h.update(data: d as Data) }
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
