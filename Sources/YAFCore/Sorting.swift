import Foundation

public enum SortKey: String, Sendable, Equatable, CaseIterable {
    case name, size, modified
}

/// How a folder's listing is ordered. The natural direction of each key comes first:
/// names A→Z with folders on top, sizes largest first, dates newest first.
public struct ListOrder: Sendable, Equatable {
    public var key: SortKey
    public var reversed: Bool

    public init(key: SortKey = .name, reversed: Bool = false) {
        self.key = key; self.reversed = reversed
    }

    /// Choosing the current key again flips the direction; a new key starts in its natural one.
    public func choosing(_ k: SortKey) -> ListOrder {
        k == key ? ListOrder(key: k, reversed: !reversed) : ListOrder(key: k)
    }

    /// - Parameter folderSizes: total size of each child folder by name (from the index); folders
    ///   without a known size sort after everything else when ordering by size.
    public func sort(_ items: [FileItem], folderSizes: [String: Int64] = [:]) -> [FileItem] {
        func nameAscending(_ a: FileItem, _ b: FileItem) -> Bool {
            a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        func isFolder(_ i: FileItem) -> Bool { i.isDirectory && !i.isPackage }
        switch key {
        case .name:
            return items.sorted { a, b in
                let ad = isFolder(a), bd = isFolder(b)
                if ad != bd { return ad } // folders stay on top in both directions
                return reversed ? nameAscending(b, a) : nameAscending(a, b)
            }
        case .size:
            func size(_ i: FileItem) -> Int64? { isFolder(i) ? folderSizes[i.name] : i.size }
            return items.sorted { a, b in
                switch (size(a), size(b)) {
                case let (x?, y?) where x != y: return reversed ? x < y : x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: return nameAscending(a, b)
                }
            }
        case .modified:
            return items.sorted { a, b in
                if a.mtime != b.mtime { return reversed ? a.mtime < b.mtime : a.mtime > b.mtime }
                return nameAscending(a, b)
            }
        }
    }
}
