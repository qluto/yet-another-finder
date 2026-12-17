import Accelerate
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Still-image preview in the forge-neo-mobile style: the image fitted in the card with a soft
/// shadow, over a heavily blurred, saturated, oversized copy of itself (web: `object-cover
/// scale-125 blur-3xl opacity-45 saturate-150`), so the area outside the image takes on its colors.
@MainActor
final class ImagePreviewView: NSView {
    /// Animated / vector / document formats stay with Quick Look.
    private static let quickLookOnly: Set<String> = ["gif", "svg", "pdf", "ico", "icns", "eps", "ai", "psd"]

    static func handles(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, !quickLookOnly.contains(ext) else { return false }
        return UTType(filenameExtension: ext)?.conforms(to: .image) == true
    }

    /// Called when the file can't be decoded (the pane falls back to Quick Look).
    var onFailure: ((URL) -> Void)?
    private(set) var url: URL?
    /// True once the image for `url` is on screen (for self-tests).
    private(set) var isLoaded = false

    private let backdrop = CALayer()
    private let shadowLayer = CALayer()
    private let imageLayer = CALayer()
    /// Pixel size of the file itself (not of the decoded copy): small images show at actual size.
    private var originalPixels: CGSize = .zero
    /// Decoded images, shared by every window: going back to an image (or onto a prefetched
    /// neighbor) shows it in the same runloop turn, like Quick Look. Room for the image on screen
    /// and its 3 prefetched neighbors (cleared automatically when the app goes idle).
    nonisolated(unsafe) private static let cache: NSCache<NSString, Decoded> = { // NSCache is thread-safe
        let c = NSCache<NSString, Decoded>()
        c.totalCostLimit = 48 << 20
        return c
    }()

    /// Memory is short or app went idle: drop every decoded image (the one on screen stays in its layer).
    static func clearCache() { cache.removeAllObjects() }
    /// Only the newest request is worth decoding: anything the cursor already passed is skipped
    /// before it starts, so holding j never builds a backlog.
    private let latest = Latest()
    private let prefetchLatest = Latest()
    private static let queue = DispatchQueue(label: "yaf.image-preview", qos: .userInitiated)
    private static let prefetchQueue = DispatchQueue(label: "yaf.image-prefetch", qos: .utility)
    private var pendingNeighbors: [URL] = []

    static let inset: CGFloat = 20
    static let backdropOpacity: Float = 0.45

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        backdrop.contentsGravity = .resizeAspectFill
        backdrop.opacity = Self.backdropOpacity
        imageLayer.contentsGravity = .resize // frame is already the fitted rect
        imageLayer.minificationFilter = .trilinear
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.5
        shadowLayer.shadowRadius = 25          // ≈ CSS 0 18px 50px
        shadowLayer.shadowOffset = CGSize(width: 0, height: -18)
        for l in [backdrop, shadowLayer, imageLayer] { layer?.addSublayer(l) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Releases the currently displayed CGImages when detached from the preview pane.
    func clearContent() {
        _ = latest.bump()
        _ = prefetchLatest.bump()
        url = nil
        isLoaded = false
        originalPixels = .zero
        pendingNeighbors = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        backdrop.contents = nil
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        shadowLayer.shadowOpacity = dark ? 0.5 : 0.18
    }

    /// Decode size for the current pane: its longest side in pixels, bucketed so small resizes
    /// keep hitting the cache.
    private var targetPixels: Int {
        let scale = window?.backingScaleFactor ?? 2
        let side = max(bounds.width, bounds.height) - 2 * Self.inset
        let px = side > 0 ? Int(side * scale) : 1536
        return min(4096, max(512, (px + 511) / 512 * 512))
    }

    /// Shows `url`; once it is on screen, decodes `neighbors` in the background.
    func load(_ url: URL, neighbors: [URL] = []) {
        pendingNeighbors = neighbors
        guard url != self.url else { return }
        self.url = url
        let px = targetPixels
        let keyStr = Self.keyString(url, px)
        if let hit = Self.cache.object(forKey: keyStr as NSString) {
            _ = latest.bump() // cancel a decode still queued for an earlier row
            apply(hit)
            return
        }
        isLoaded = false // keep the previous image up until this one is ready (no flash to empty)
        let gen = latest.bump()
        let latest = self.latest
        Self.queue.async { [weak self] in
            guard latest.is(gen) else { return } // passed over while waiting
            let decoded = Self.decodeEntry(url, px)
            if let decoded { Self.cache.setObject(decoded, forKey: keyStr as NSString, cost: decoded.cost) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, latest.is(gen), self.url == url else { return }
                    guard let decoded else { self.url = nil; self.onFailure?(url); return }
                    self.apply(decoded)
                }
            }
        }
    }

    private func apply(_ d: Decoded) {
        CATransaction.begin()
        CATransaction.setDisableActions(true) // swap instantly, like Quick Look
        imageLayer.contents = d.image
        backdrop.contents = d.blurred
        CATransaction.commit()
        originalPixels = d.original
        isLoaded = true
        needsLayout = true
        prefetch(pendingNeighbors)
    }

    private func prefetch(_ urls: [URL]) {
        let px = targetPixels
        let todo = urls.filter { Self.cache.object(forKey: Self.keyString($0, px) as NSString) == nil }
        let gen = prefetchLatest.bump()
        guard !todo.isEmpty else { return }
        let latest = prefetchLatest
        Self.prefetchQueue.async {
            for u in todo {
                guard latest.is(gen) else { return } // the cursor moved on: new neighbors
                let keyStr = Self.keyString(u, px)
                guard Self.cache.object(forKey: keyStr as NSString) == nil, let d = Self.decodeEntry(u, px) else { continue }
                Self.cache.setObject(d, forKey: keyStr as NSString, cost: d.cost)
            }
        }
    }

    /// Path + size + mtime + decode size: an edited file misses instead of showing stale pixels.
    nonisolated private static func keyString(_ url: URL, _ px: Int) -> String {
        let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return "\(url.path)|\(v?.fileSize ?? -1)|\(v?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0)|\(px)"
    }

    /// One decode per file: the backdrop is made from the decoded image, not a second read.
    nonisolated private static func decodeEntry(_ url: URL, _ px: Int) -> Decoded? {
        guard let full = decode(url, maxPixels: px) else { return nil }
        let original = pixelSize(url) ?? CGSize(width: full.width, height: full.height)
        return Decoded(image: full, blurred: makeBackdrop(full, maxSide: 32), original: original)
    }

    /// Heavy blur + 1.5× saturation on a tiny (≤32px) CPU buffer via vImage — avoids initializing
    /// a Metal/CoreImage `CIContext` (which otherwise retains tens of MB of GPU/VM memory).
    nonisolated private static func makeBackdrop(_ img: CGImage, maxSide: Int) -> CGImage? {
        let s = min(1.0, Double(maxSide) / Double(max(img.width, img.height, 1)))
        let w = max(1, Int(Double(img.width) * s)), h = max(1, Int(Double(img.height) * s))
        let rowBytes = w * 4
        var srcData = [UInt8](repeating: 0, count: rowBytes * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = srcData.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: rowBytes, space: colorSpace, bitmapInfo: bitmapInfo) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }

        // 3-pass box convolve ≈ Gaussian blur (kernel ≈ 5 for 32px matches sigma ≈ 2.3).
        let rawK = max(3, Int((Double(max(w, h)) / 14.0 * 1.8).rounded()))
        let k = UInt32(rawK | 1)
        var tmpData = [UInt8](repeating: 0, count: rowBytes * h)
        srcData.withUnsafeMutableBytes { aPtr in
            tmpData.withUnsafeMutableBytes { bPtr in
                var a = vImage_Buffer(data: aPtr.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)
                var b = vImage_Buffer(data: bPtr.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)
                let flags = vImage_Flags(kvImageEdgeExtend)
                vImageBoxConvolve_ARGB8888(&a, &b, nil, 0, 0, k, k, nil, flags)
                vImageBoxConvolve_ARGB8888(&b, &a, nil, 0, 0, k, k, nil, flags)
                vImageBoxConvolve_ARGB8888(&a, &b, nil, 0, 0, k, k, nil, flags)
            }
        }
        // Apply 1.5× saturation in place (tmpData holds the 3rd pass result).
        let sat: Float = 1.5
        for i in stride(from: 0, to: tmpData.count, by: 4) {
            let r = Float(tmpData[i]), g = Float(tmpData[i + 1]), b = Float(tmpData[i + 2])
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            tmpData[i] = UInt8(min(255, max(0, (luma + sat * (r - luma)).rounded())))
            tmpData[i + 1] = UInt8(min(255, max(0, (luma + sat * (g - luma)).rounded())))
            tmpData[i + 2] = UInt8(min(255, max(0, (luma + sat * (b - luma)).rounded())))
        }
        return tmpData.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: rowBytes, space: colorSpace, bitmapInfo: bitmapInfo) else { return nil }
            return ctx.makeImage()
        }
    }

    /// Where the image is drawn: aspect-fit inside the inset bounds, never larger than actual size.
    var imageRect: CGRect {
        let box = bounds.insetBy(dx: Self.inset, dy: Self.inset)
        let o = originalPixels
        guard o.width > 0, o.height > 0, box.width > 0, box.height > 0 else { return .zero }
        let actual = 1 / (window?.backingScaleFactor ?? 2) // points per pixel at 100%
        let s = min(box.width / o.width, box.height / o.height, actual)
        let w = max(1, (o.width * s).rounded()), h = max(1, (o.height * s).rounded())
        return CGRect(x: (box.midX - w / 2).rounded(), y: (box.midY - h / 2).rounded(), width: w, height: h)
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        // Oversized like `scale-125`, so the blurred edges never show inside the card.
        backdrop.frame = bounds.insetBy(dx: -bounds.width * 0.125, dy: -bounds.height * 0.125)
        let r = imageRect
        imageLayer.frame = r
        shadowLayer.frame = r
        shadowLayer.shadowPath = CGPath(rect: CGRect(origin: .zero, size: r.size), transform: nil)
        CATransaction.commit()
    }

    nonisolated static func decodeForTesting(_ url: URL, maxPixels: Int) -> CGImage? { decode(url, maxPixels: maxPixels) }

    nonisolated private static func pixelSize(_ url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var w = p[kCGImagePropertyPixelWidth] as? Int, var h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        if let o = p[kCGImagePropertyOrientation] as? Int, (5...8).contains(o) { swap(&w, &h) } // rotated EXIF
        return CGSize(width: w, height: h)
    }

    nonisolated private static func decode(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

private final class Decoded: @unchecked Sendable { // immutable
    let image: CGImage
    let blurred: CGImage?
    let original: CGSize
    var cost: Int { image.bytesPerRow * image.height }
    init(image: CGImage, blurred: CGImage?, original: CGSize) { self.image = image; self.blurred = blurred; self.original = original }
}

/// Generation counter readable from the decode queue.
private final class Latest: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    func `is`(_ g: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return value == g }
}
