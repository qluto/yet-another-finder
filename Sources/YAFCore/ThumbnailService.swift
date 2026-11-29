import CryptoKit
import Foundation
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Identity of one thumbnail. Size + mtime are part of the key, so an edited file
/// misses the cache instead of showing a stale image (no explicit invalidation needed).
public struct ThumbnailKey: Hashable, Sendable {
    public let path: String
    public let size: Int64
    public let mtime: Int64
    /// Requested longest side in pixels, rounded up to a bucket so zooming reuses work.
    public let pixels: Int
    /// Center-cropped square of `pixels`² (Photos-style tiles) instead of an aspect-fit image.
    public let square: Bool

    public init(path: String, size: Int64, mtime: Int64, pixels: Int, square: Bool = false) {
        self.path = path; self.size = size; self.mtime = mtime
        self.pixels = ThumbnailKey.bucket(pixels)
        self.square = square
    }

    public static func bucket(_ px: Int) -> Int {
        for b in [128, 256, 512, 1024] where px <= b { return b }
        return 1024
    }

    var digest: String {
        let s = "v1|\(path)|\(size)|\(mtime)|\(pixels)\(square ? "|sq" : "")"
        return SHA256.hash(data: Data(s.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

public enum ThumbnailSource: String, Sendable { case memory, disk, generated, failed }

/// Cancels an in-flight request (e.g. a tile scrolled out of view).
public final class ThumbnailTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var op: Operation?
    private var cancelled = false
    func attach(_ o: Operation) { lock.lock(); op = o; lock.unlock() }
    public func cancel() {
        lock.lock(); cancelled = true; let o = op; lock.unlock()
        o?.cancel()
    }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

/// Three-tier thumbnail pipeline: memory (NSCache) → disk (small JPEGs in Caches) → generate.
/// Generation uses ImageIO's subsampled/embedded-thumbnail decode for images and
/// QLThumbnailGenerator for everything else (video, PDF, ...). Work runs on a bounded queue so
/// a folder of 10k photos can't saturate memory bandwidth or starve the UI.
public final class ThumbnailService: @unchecked Sendable {
    private final class Box { let image: CGImage; init(_ i: CGImage) { image = i } }

    public let diskDirectory: URL?
    /// Use a JPEG/HEIC's embedded preview even when it is smaller than requested (faster, can be blurry).
    public var allowSmallEmbedded = false
    private let memory = NSCache<NSString, Box>()
    private let queue = OperationQueue()
    private let diskWriteQueue = DispatchQueue(label: "yaf.thumb.write", qos: .utility)

    public init(diskDirectory: URL? = ThumbnailService.defaultDirectory,
                memoryLimitBytes: Int = 256 << 20,
                concurrency: Int = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)) {
        self.diskDirectory = diskDirectory
        memory.totalCostLimit = memoryLimitBytes
        queue.maxConcurrentOperationCount = concurrency
        queue.qualityOfService = .userInitiated
        if let d = diskDirectory { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    public static let defaultDirectory: URL? = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("dev.qluto.yaf/thumbs/v1", isDirectory: true)

    /// Synchronous memory lookup, for filling a tile without a flash of placeholder.
    public func cached(_ key: ThumbnailKey) -> CGImage? {
        memory.object(forKey: key.digest as NSString)?.image
    }

    /// Best already-decoded image of the same file at any size (largest first): shown immediately
    /// while the right size loads, so zooming never flashes empty tiles.
    public func cachedAnySize(_ key: ThumbnailKey) -> CGImage? {
        for px in [1024, 512, 256, 128] where px != key.pixels {
            let k = ThumbnailKey(path: key.path, size: key.size, mtime: key.mtime, pixels: px, square: key.square)
            if let img = cached(k) { return img }
        }
        return nil
    }

    /// Asynchronous lookup/generation. `completion` runs on an arbitrary queue and is skipped if cancelled.
    @discardableResult
    public func request(_ key: ThumbnailKey, isDataless: Bool = false, highPriority: Bool = true,
                        completion: @escaping @Sendable (CGImage?, ThumbnailSource) -> Void) -> ThumbnailTicket {
        let ticket = ThumbnailTicket()
        if let img = cached(key) {
            completion(img, .memory)
            return ticket
        }
        let op = BlockOperation()
        op.addExecutionBlock { [unowned op, weak self] in
            guard let self, !op.isCancelled else { return }
            let (img, src) = self.load(key, isDataless: isDataless, cancelled: { op.isCancelled })
            if !op.isCancelled { completion(img, src) }
        }
        op.queuePriority = highPriority ? .high : .low
        ticket.attach(op)
        queue.addOperation(op)
        return ticket
    }

    /// Blocking variant (benchmarks, tests).
    public func load(_ key: ThumbnailKey, isDataless: Bool = false, cancelled: () -> Bool = { false }) -> (CGImage?, ThumbnailSource) {
        let digest = key.digest
        if let box = memory.object(forKey: digest as NSString) { return (box.image, .memory) }
        if let url = diskURL(digest), let img = Self.decodeSmall(url) {
            store(img, digest)
            return (img, .disk)
        }
        // Never read dataless (cloud-only) files: that would start a download.
        guard !isDataless, !cancelled() else { return (nil, .failed) }
        guard let img = Self.generate(path: key.path, pixels: key.pixels, square: key.square, allowSmallEmbedded: allowSmallEmbedded) else { return (nil, .failed) }
        store(img, digest)
        if let url = diskURL(digest) {
            diskWriteQueue.async { Self.writeJPEG(img, to: url) }
        }
        return (img, .generated)
    }

    /// Waits for pending disk writes (tests/benchmarks).
    public func flushDiskWrites() { diskWriteQueue.sync {} }

    public func clearMemory() { memory.removeAllObjects() }

    private func store(_ img: CGImage, _ digest: String) {
        memory.setObject(Box(img), forKey: digest as NSString, cost: img.bytesPerRow * img.height)
    }

    private func diskURL(_ digest: String) -> URL? {
        diskDirectory?.appendingPathComponent(String(digest.prefix(2)), isDirectory: true)
            .appendingPathComponent(digest + ".jpg")
    }

    // MARK: - Generation

    static func generate(path: String, pixels: Int, square: Bool = false, allowSmallEmbedded: Bool = false) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        let img = imageIOThumbnail(url, pixels, coverShortSide: square, allowSmallEmbedded: allowSmallEmbedded)
            ?? quickLookThumbnail(url, square ? pixels * 2 : pixels)
        guard let img else { return nil }
        return square ? centerSquare(img, pixels) : img
    }

    /// Center crop to a `pixels`² square, redrawn so the cached image doesn't retain the larger decode.
    static func centerSquare(_ img: CGImage, _ pixels: Int) -> CGImage? {
        let w = CGFloat(img.width), h = CGFloat(img.height)
        let side = min(w, h)
        let crop = CGRect(x: (w - side) / 2, y: (h - side) / 2, width: side, height: side).integral
        guard let cropped = img.cropping(to: crop) else { return nil }
        let out = min(pixels, Int(side)) // never upscale
        guard let ctx = CGContext(data: nil, width: out, height: out, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: out, height: out))
        return ctx.makeImage()
    }

    /// Uses the embedded EXIF/HEIC thumbnail when it is big enough, otherwise a subsampled
    /// decode; `ShouldCacheImmediately` decodes here (background) instead of at first draw (main thread).
    /// - Parameter coverShortSide: size so the *short* side reaches `pixels` (for square crops of
    ///   panoramas / sprite sheets), capped at 4096 to bound memory.
    static func imageIOThumbnail(_ url: URL, _ pixels: Int, coverShortSide: Bool = false, allowSmallEmbedded: Bool = false) -> CGImage? {
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts),
              let type = CGImageSourceGetType(src) as String?,
              UTType(type)?.conforms(to: .image) == true,
              CGImageSourceGetCount(src) > 0 else { return nil }
        var maxPixels = pixels
        if coverShortSide,
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
           min(w, h) > 0 {
            maxPixels = min(4096, Int((Double(pixels) * Double(max(w, h)) / Double(min(w, h))).rounded(.up)))
        }
        let opts: [CFString: Any] = [
            // "Always" ignores a too-small embedded preview (cameras embed ~160px) and does a
            // DCT-subsampled decode instead, which stays sharp at tile size.
            (allowSmallEmbedded ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways): true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    static func quickLookThumbnail(_ url: URL, _ pixels: Int) -> CGImage? {
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: pixels, height: pixels),
                                               scale: 1, representationTypes: .thumbnail)
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: CGImage?
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            result = rep?.cgImage
            sem.signal()
        }
        // Bounded wait: a stuck generator must not pin a worker forever.
        _ = sem.wait(timeout: .now() + 5)
        return result
    }

    static func decodeSmall(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    static func writeJPEG(_ img: CGImage, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.appendingPathExtension("tmp")
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        // rename(2) is atomic on one volume: readers never see a half-written JPEG.
        if !CGImageDestinationFinalize(dest) || rename(tmp.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    // MARK: - Disk cache maintenance

    /// Deletes least-recently-written thumbnails until the cache is under `maxBytes`. Returns bytes removed.
    @discardableResult
    public func trimDisk(maxBytes: Int64) -> Int64 {
        guard let dir = diskDirectory,
              let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return 0 }
        var files: [(URL, Int64, Date)] = []
        var total: Int64 = 0
        for case let u as URL in en {
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let s = v.fileSize else { continue }
            files.append((u, Int64(s), v.contentModificationDate ?? .distantPast))
            total += Int64(s)
        }
        guard total > maxBytes else { return 0 }
        var removed: Int64 = 0
        for (u, s, _) in files.sorted(by: { $0.2 < $1.2 }) where total - removed > maxBytes {
            if (try? FileManager.default.removeItem(at: u)) != nil { removed += s }
        }
        return removed
    }
}

/// Should a folder be shown as a photo grid rather than a treemap?
public enum FolderPresentation {
    /// Tiles when media clearly dominates (≥ `dominantRatio`, any count — e.g. 5 photos and a
    /// sidecar), or when there are many media files even among other things.
    public static func prefersTiles(_ items: [FileItem], minimumCount: Int = 12, minimumRatio: Double = 0.5,
                                    dominantRatio: Double = 0.8) -> Bool {
        let files = items.filter { !$0.isDirectory || $0.isPackage }
        guard !files.isEmpty else { return false }
        let visual = files.filter(\.isVisualMedia).count
        let ratio = Double(visual) / Double(files.count)
        return (visual > 0 && ratio >= dominantRatio) || (visual >= minimumCount && ratio >= minimumRatio)
    }
}

extension FileItem {
    public var isVisualMedia: Bool {
        guard !isDirectory else { return false }
        let k = FileKind.classify(ext: ext)
        return k == .image || k == .video
    }
}
