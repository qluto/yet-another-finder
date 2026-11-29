import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import YAFCore

func writeTestImage(_ path: String, width: Int, height: Int, type: UTType = .jpeg, hue: CGFloat = 0.3) {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: hue, green: 0.5, blue: 1 - hue, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
}

@Suite struct ThumbnailTests {
    func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("yaf-thumb-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test func generatesThenServesFromMemoryThenDisk() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let img = dir.appendingPathComponent("a.jpg").path
        writeTestImage(img, width: 1600, height: 1200)
        let key = ThumbnailKey(path: img, size: 1, mtime: 1, pixels: 240)
        #expect(key.pixels == 256)

        let svc = ThumbnailService(diskDirectory: dir.appendingPathComponent("cache"))
        let (a, s1) = svc.load(key)
        #expect(s1 == .generated)
        #expect(max(a!.width, a!.height) == 256)
        #expect(svc.load(key).1 == .memory)
        svc.flushDiskWrites()

        let fresh = ThumbnailService(diskDirectory: dir.appendingPathComponent("cache"))
        let (b, s3) = fresh.load(key)
        #expect(s3 == .disk)
        #expect(b!.width == a!.width && b!.height == a!.height)
    }

    @Test func squareCropStaysSharpForExtremeAspect() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let strip = dir.appendingPathComponent("sheet.png").path
        writeTestImage(strip, width: 3600, height: 240, type: .png) // 15:1 sprite sheet
        // Decoded short side must reach the tile size (not 3600→256 long side = 17px short side).
        let decoded = ThumbnailService.imageIOThumbnail(URL(fileURLWithPath: strip), 256, coverShortSide: true)!
        #expect(min(decoded.width, decoded.height) >= 240)
        let svc = ThumbnailService(diskDirectory: nil)
        let (sq, _) = svc.load(ThumbnailKey(path: strip, size: 1, mtime: 1, pixels: 256, square: true))
        #expect(sq!.width == sq!.height)
        #expect(sq!.width == 240) // short side is 240: crop, never upscale
        // Square and aspect-fit variants are cached separately.
        #expect(ThumbnailKey(path: strip, size: 1, mtime: 1, pixels: 256, square: true).digest
                != ThumbnailKey(path: strip, size: 1, mtime: 1, pixels: 256).digest)
    }

    @Test func changedFileMissesCache() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let img = dir.appendingPathComponent("a.png").path
        writeTestImage(img, width: 400, height: 300, type: .png)
        let svc = ThumbnailService(diskDirectory: dir.appendingPathComponent("cache"))
        _ = svc.load(ThumbnailKey(path: img, size: 10, mtime: 100, pixels: 128))
        #expect(svc.load(ThumbnailKey(path: img, size: 10, mtime: 101, pixels: 128)).1 == .generated)
    }

    @Test func datalessIsNeverRead() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let img = dir.appendingPathComponent("a.jpg").path
        writeTestImage(img, width: 200, height: 200)
        let svc = ThumbnailService(diskDirectory: nil)
        #expect(svc.load(ThumbnailKey(path: img, size: 1, mtime: 1, pixels: 128), isDataless: true).1 == .failed)
    }

    @Test func nonImageWithoutThumbnailFailsGracefully() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = dir.appendingPathComponent("x.bin").path
        try Data(repeating: 7, count: 100).write(to: URL(fileURLWithPath: p))
        let svc = ThumbnailService(diskDirectory: nil)
        let (img, _) = svc.load(ThumbnailKey(path: p, size: 100, mtime: 1, pixels: 128))
        // Quick Look may return a generic icon or nothing; it must not crash or hang.
        _ = img
    }

    @Test func trimRemovesOldestFirst() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let svc = ThumbnailService(diskDirectory: dir)
        for i in 0..<5 {
            let u = dir.appendingPathComponent("f\(i).jpg")
            try Data(repeating: 1, count: 1000).write(to: u)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(i) * 1000)], ofItemAtPath: u.path)
        }
        #expect(svc.trimDisk(maxBytes: 2500) == 3000)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("f4.jpg").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("f0.jpg").path))
    }

    @Test func presentationHeuristic() {
        func item(_ n: String, dir: Bool = false) -> FileItem {
            FileItem(name: n, path: "/x/" + n, isDirectory: dir, isPackage: false, isSymlink: false,
                     isHidden: false, isDataless: false, size: 1, mtime: 1)
        }
        let photos = (0..<20).map { item("p\($0).jpg") } + [item("notes.txt"), item("sub", dir: true)]
        #expect(FolderPresentation.prefersTiles(photos))
        let code = (0..<20).map { item("f\($0).swift") } + (0..<5).map { item("i\($0).png") }
        #expect(!FolderPresentation.prefersTiles(code))
        // Few files but clearly a photo folder (≥ 80%).
        #expect(FolderPresentation.prefersTiles((0..<5).map { item("p\($0).heic") }))
        #expect(FolderPresentation.prefersTiles((0..<4).map { item("p\($0).jpg") } + [item("notes.txt")]))
        #expect(!FolderPresentation.prefersTiles((0..<3).map { item("p\($0).jpg") } + [item("a.txt"), item("b.txt")]))
        // Subfolders don't count against the ratio.
        #expect(FolderPresentation.prefersTiles([item("a.png"), item("sub", dir: true), item("sub2", dir: true)]))
        #expect(!FolderPresentation.prefersTiles([item("sub", dir: true)]))
    }
}

@Suite struct PhotoGridTests {
    @Test(arguments: [320.0, 539.0, 640.0, 879.0, 1203.0])
    func rowsSpanWidthExactlyWithFixedGaps(width: Double) {
        let g = PhotoGrid(width: width, targetSide: 110, gap: 2)
        let row = (0..<g.columns).map { g.frame(at: $0) }
        #expect(row.first!.minX == 0)
        #expect(row.last!.maxX == CGFloat(width))
        for (a, b) in zip(row, row.dropFirst()) { #expect(b.minX - a.maxX == 2) }
        for f in row { #expect(abs(f.width - g.side) <= 1) }
        // Tiles stay close to the target size.
        #expect(g.side > 110 * 0.75 && g.side < 110 * 1.35)
    }

    @Test func rowsAndVisibleRange() {
        let g = PhotoGrid(width: 539, targetSide: 110, gap: 2)
        let c = g.columns
        #expect(g.frame(at: c).minY == g.side + 2)
        #expect(g.contentHeight(count: c * 3) == 3 * g.side + 4)
        #expect(g.indices(in: CGRect(x: 0, y: 0, width: 539, height: g.side), count: 100) == 0..<c)
        #expect(g.indices(in: CGRect(x: 0, y: 0, width: 539, height: g.side + 3), count: 100) == 0..<(2 * c))
        #expect(g.indices(in: CGRect(x: 0, y: 0, width: 539, height: 10_000), count: 7) == 0..<7)
    }
}

@Suite struct TileZoomTests {
    @Test func steps() {
        #expect(TileZoom.step(from: 110, by: 1) == 150)
        #expect(TileZoom.step(from: 110, by: -1) == 80)
        #expect(TileZoom.step(from: 130, by: 1) == 150)   // between levels → next up
        #expect(TileZoom.step(from: 130, by: -1) == 110)  // → next down
        #expect(TileZoom.step(from: 420, by: 1) == 420)
        #expect(TileZoom.step(from: 56, by: -1) == 56)
        #expect(TileZoom.step(from: 300, by: 0) == TileZoom.defaultSide)
    }

    @Test func pinchClamps() {
        #expect(TileZoom.pinch(110, magnification: 0.5) == 165)
        #expect(TileZoom.pinch(470, magnification: 0.5) == 480)
        #expect(TileZoom.pinch(50, magnification: -0.5) == 48)
    }

    @Test func hitTesting() {
        let g = PhotoGrid(width: 539, targetSide: 110, gap: 2)
        for i in [0, 1, g.columns - 1, g.columns, 2 * g.columns + 2] {
            let f = g.frame(at: i)
            #expect(g.index(at: CGPoint(x: f.midX, y: f.midY), count: 100) == i)
        }
        #expect(g.index(at: CGPoint(x: 10, y: 10_000), count: 100) == nil)
    }
}
