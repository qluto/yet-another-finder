import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import YAFCore

enum ThumbBench {
    static func makeImages(_ dir: String) -> [FileItem] {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func write(_ name: String, _ w: Int, _ h: Int, _ type: UTType, embed: Bool, _ i: Int) {
            let path = dir + "/" + name
            if fm.fileExists(atPath: path) { return }
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            // Noisy content so codecs do real work (flat images decode unrealistically fast).
            for y in stride(from: 0, to: h, by: 40) {
                for x in stride(from: 0, to: w, by: 40) {
                    let v = CGFloat((x * 7 + y * 13 + i * 31) % 255) / 255
                    ctx.setFillColor(CGColor(red: v, green: 1 - v, blue: CGFloat(i % 10) / 10, alpha: 1))
                    ctx.fill(CGRect(x: x, y: y, width: 40, height: 40))
                }
            }
            let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, type.identifier as CFString, 1, nil)!
            let props: [CFString: Any] = embed ? [kCGImageDestinationEmbedThumbnail: true, kCGImageDestinationLossyCompressionQuality: 0.85] : [:]
            CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        DispatchQueue.concurrentPerform(iterations: 300) { i in
            if i < 200 { write(String(format: "photo_%03d.jpg", i), 4000, 3000, .jpeg, embed: true, i) }
            else { write(String(format: "shot_%03d.png", i), 2000, 2000, .png, embed: false, i) }
        }
        return DirectoryListing.list(dir, includeHidden: false).items.filter(\.isVisualMedia)
    }

    /// Runs every item through `svc.request` (the app's real path) and waits.
    static func pass(_ svc: ThumbnailService, _ items: [FileItem], px: Int) -> (Double, Double, [ThumbnailSource: Int]) {
        final class Tally: @unchecked Sendable {
            let lock = NSLock()
            var sources: [ThumbnailSource: Int] = [:]
            var firstScreen = 0.0
            var done = 0
        }
        let tally = Tally()
        let group = DispatchGroup()
        let t0 = DispatchTime.now().uptimeNanoseconds
        for it in items {
            group.enter()
            svc.request(ThumbnailKey(path: it.path, size: it.size, mtime: it.mtime, pixels: px)) { _, src in
                tally.lock.lock()
                tally.sources[src, default: 0] += 1
                tally.done += 1
                if tally.done == 30 { tally.firstScreen = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9 }
                tally.lock.unlock()
                group.leave()
            }
        }
        group.wait()
        return (Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9, tally.firstScreen, tally.sources)
    }

    static func run(workdir: String) {
        let imgDir = workdir + "/images"
        print("preparing test images in \(imgDir) …")
        let items = makeImages(imgDir)
        print("\(items.count) images (200× 4000x3000 JPEG w/ embedded thumb, 100× 2000x2000 PNG)  cores: \(ProcessInfo.processInfo.activeProcessorCount)")
        let px = 256
        for allowEmbedded in [true, false] {
            let cache = URL(fileURLWithPath: workdir + "/cache-\(allowEmbedded)")
            try? FileManager.default.removeItem(at: cache)
            let svc = ThumbnailService(diskDirectory: cache)
            svc.allowSmallEmbedded = allowEmbedded
            let (cold, first, s1) = pass(svc, items, px: px)
            svc.flushDiskWrites()
            let (mem, _, s2) = pass(svc, items, px: px)
            let svc2 = ThumbnailService(diskDirectory: cache)
            let (disk, firstDisk, s3) = pass(svc2, items, px: px)
            let sample = svc.load(ThumbnailKey(path: items.first { $0.ext == "jpg" }!.path, size: items[0].size, mtime: items[0].mtime, pixels: px)).0
            print("mode: \(allowEmbedded ? "embedded preview allowed" : "always decode (sharp)")  jpg thumb = \(sample.map { "\($0.width)x\($0.height)" } ?? "-")")
            print(String(format: "  cold generate : %6.2fs  %6.0f/s  first 30 in %4.0fms  %@", cold, Double(items.count) / cold, first * 1000, "\(s1)"))
            print(String(format: "  disk cache    : %6.2fs  %6.0f/s  first 30 in %4.0fms  %@", disk, Double(items.count) / disk, firstDisk * 1000, "\(s3)"))
            print(String(format: "  memory cache  : %6.3fs  %6.0f/s  %@", mem, Double(items.count) / mem, "\(s2)"))
        }
        // Per-type cold cost, single thread.
        for ext in ["jpg", "png"] {
            let sub = items.filter { $0.ext == ext }.prefix(20)
            let t0 = DispatchTime.now().uptimeNanoseconds
            for it in sub { _ = ThumbnailService(diskDirectory: nil).load(ThumbnailKey(path: it.path, size: it.size, mtime: it.mtime, pixels: px)) }
            print(String(format: "  single-thread %@: %.1f ms/image", ext, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 / Double(sub.count)))
        }
    }
}
