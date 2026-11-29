import CoreGraphics

/// Squarified treemap (Bruls, Huizing, van Wijk). `values` must be sorted descending.
public enum Treemap {
    public static func layout(_ values: [Double], in rect: CGRect) -> [CGRect] {
        let total = values.reduce(0, +)
        guard total > 0, rect.width > 0, rect.height > 0 else { return values.map { _ in .zero } }
        let scale = Double(rect.width * rect.height) / total
        let areas = values.map { $0 * scale }
        var result = [CGRect](repeating: .zero, count: values.count)
        var free = rect
        var i = 0
        while i < areas.count {
            let side = Double(min(free.width, free.height))
            var row = [i]
            var rowSum = areas[i]
            var j = i + 1
            while j < areas.count {
                let candidate = rowSum + areas[j]
                if worst(row.map { areas[$0] } + [areas[j]], candidate, side) <= worst(row.map { areas[$0] }, rowSum, side) {
                    row.append(j); rowSum = candidate; j += 1
                } else { break }
            }
            // Lay the row along the shorter side.
            let thickness = rowSum / side
            var offset = 0.0
            for k in row {
                let len = areas[k] / thickness
                if free.width >= free.height {
                    result[k] = CGRect(x: free.minX, y: free.minY + offset, width: thickness, height: len)
                } else {
                    result[k] = CGRect(x: free.minX + offset, y: free.minY, width: len, height: thickness)
                }
                offset += len
            }
            if free.width >= free.height {
                free = CGRect(x: free.minX + thickness, y: free.minY, width: max(0, free.width - thickness), height: free.height)
            } else {
                free = CGRect(x: free.minX, y: free.minY + thickness, width: free.width, height: max(0, free.height - thickness))
            }
            i = j
        }
        return result
    }

    private static func worst(_ row: [Double], _ sum: Double, _ side: Double) -> Double {
        guard let mx = row.max(), let mn = row.min(), mn > 0 else { return .infinity }
        let s2 = sum * sum, w2 = side * side
        return max(w2 * mx / s2, s2 / (w2 * mn))
    }
}
