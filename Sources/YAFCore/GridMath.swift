import CoreGraphics

/// Photos-style justified square grid: as many columns as fit `targetSide`, then every
/// column is stretched so the row spans the full width exactly with a fixed `gap`.
/// Column edges are rounded to whole points, so widths may differ by 1pt but gaps never do.
public struct PhotoGrid: Equatable, Sendable {
    public let width: CGFloat
    public let columns: Int
    public let gap: CGFloat
    /// Nominal tile side (row height and the size thumbnails are requested for).
    public let side: CGFloat

    public init(width: CGFloat, targetSide: CGFloat = 110, gap: CGFloat = 2) {
        self.width = max(width, 1)
        self.gap = gap
        columns = max(1, Int(((self.width + gap) / (targetSide + gap)).rounded()))
        side = ((self.width - gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
    }

    public func frame(at index: Int) -> CGRect {
        let row = index / columns, col = index % columns
        let x0 = (CGFloat(col) * (width + gap) / CGFloat(columns)).rounded()
        let x1 = (CGFloat(col + 1) * (width + gap) / CGFloat(columns)).rounded() - gap
        return CGRect(x: x0, y: CGFloat(row) * (side + gap), width: x1 - x0, height: side)
    }

    public func contentHeight(count: Int) -> CGFloat {
        let rows = (count + columns - 1) / columns
        return rows == 0 ? 0 : CGFloat(rows) * (side + gap) - gap
    }

    /// Indices whose frames intersect `rect` (vertical range only; every column is always visible).
    public func indices(in rect: CGRect, count: Int) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        let firstRow = max(0, Int((rect.minY / (side + gap)).rounded(.down)))
        let lastRow = max(firstRow, Int((rect.maxY / (side + gap)).rounded(.down)))
        let lo = min(count, firstRow * columns)
        let hi = min(count, (lastRow + 1) * columns)
        return lo..<hi
    }
}

extension PhotoGrid {
    /// Index of the tile under `point` (grid coordinates, y down), or nil in a gap/past the end.
    public func index(at point: CGPoint, count: Int) -> Int? {
        guard point.x >= 0, point.y >= 0, point.x <= width else { return nil }
        let row = Int(point.y / (side + gap))
        let col = min(columns - 1, Int(point.x * CGFloat(columns) / (width + gap)))
        let i = row * columns + col
        return i < count ? i : nil
    }
}

/// Tile size steps (like Photos' zoom slider) and pinch clamping.
public enum TileZoom {
    public static let levels: [CGFloat] = [56, 80, 110, 150, 210, 300, 420]
    public static let defaultSide: CGFloat = 110
    public static let range: ClosedRange<CGFloat> = 48...480

    /// Next level strictly above/below `side` (so a pinched in-between size snaps sensibly).
    public static func step(from side: CGFloat, by direction: Int) -> CGFloat {
        if direction > 0 { return levels.first { $0 > side + 0.5 } ?? levels.last! }
        if direction < 0 { return levels.last { $0 < side - 0.5 } ?? levels.first! }
        return defaultSide
    }

    /// Applies one magnify-gesture delta (NSEvent.magnification).
    public static func pinch(_ side: CGFloat, magnification: CGFloat) -> CGFloat {
        min(max(side * (1 + magnification), range.lowerBound), range.upperBound)
    }
}
