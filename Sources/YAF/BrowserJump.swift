import AppKit
import YAFCore

// MARK: - Bookmarks (m / '), jump list (z / ⌘P), go to path (⇧⌘G), folder filter (f)

extension BrowserWindowController {
    func setMark(_ c: Character) {
        places.setMark(c, currentPath)
        statusLabel.stringValue = L.markSet(c, (currentPath as NSString).abbreviatingWithTildeInPath)
    }

    func jumpToMark(_ c: Character) {
        guard let path = places.marks[c] else { statusLabel.stringValue = L.markUnset(c); return }
        guard Self.folderInfo(path) != nil else {
            statusLabel.stringValue = L.markMissing(c, (path as NSString).abbreviatingWithTildeInPath)
            return
        }
        navigate(to: path, select: nil)
    }

    /// mtime and cloud-only flag of an existing folder (symlinks to folders count).
    private static func folderInfo(_ path: String) -> (mtime: Int64, dataless: Bool)? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return (Int64(st.st_mtimespec.tv_sec), (st.st_flags & UInt32(SF_DATALESS)) != 0)
    }

    /// Bookmarks, then visited folders by frecency, then the usual places and volumes. Folders
    /// that no longer exist are left out (and forgotten).
    func gatherJumpRows() -> [Row] {
        let system = places.systemPlaces
        let list = Place.list(marks: places.marks, visits: places.visits, standard: system.standard, volumes: system.volumes,
                              now: Int64(Date().timeIntervalSince1970), excluding: currentPath)
        return list.compactMap { place in
            guard let info = Self.folderInfo(place.path) else {
                if place.source == .visited { places.forget(place.path) }
                return nil
            }
            let item = FileItem(name: (place.path as NSString).lastPathComponent, path: place.path, isDirectory: true, isPackage: false,
                                isSymlink: false, isHidden: false, isDataless: info.dataless, size: 0, mtime: info.mtime)
            var tag: String?
            if case .mark(let c) = place.source { tag = "'\(c)" }
            return Row(item: item, display: (place.path as NSString).abbreviatingWithTildeInPath, highlights: [], tag: tag)
        }
    }

    /// Searches that work on a short list in memory (everything except the index search).
    func runListSearch(keepSelection: Bool) {
        let previous = selectedRow?.item.path
        let q = query
        var found: [Row]
        switch searchKind {
        case .recursive:
            return
        case .local:
            found = items.filter { q.isEmpty || FuzzyMatcher.matches(q, item: $0) }.map {
                Row(item: $0, display: $0.name, highlights: q.hasTerms ? FuzzyMatcher.matchedRanges(q, in: $0.name) : [])
            }
            statusLabel.stringValue = L.filtered(found.count, items.count)
        case .jump:
            if q.hasTerms {
                // Best match first; equal scores keep the bookmark / frecency order.
                found = jumpRows.enumerated()
                    .compactMap { i, r in FuzzyMatcher.score(q, string: r.display).map { (i, $0, r) } }
                    .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
                    .map { Row(item: $0.2.item, display: $0.2.display, highlights: FuzzyMatcher.matchedRanges(q, in: $0.2.display), tag: $0.2.tag) }
            } else {
                found = jumpRows
            }
            statusLabel.stringValue = L.jumpHints(found.count)
        case .path:
            let (folder, prefix) = PathCompletion.split(searchField.stringValue, base: currentPath, home: NSHomeDirectory())
            // Never list a cloud-only folder: that would download it.
            if let info = Self.folderInfo(folder), !info.dataless {
                let list = DirectoryListing.list(folder, includeHidden: includeHidden || prefix.hasPrefix(".")).items
                found = PathCompletion.candidates(list, prefix: prefix).map {
                    Row(item: $0, display: $0.name, highlights: prefix.isEmpty ? [] : [0..<min(prefix.utf8.count, $0.name.utf8.count)])
                }
                statusLabel.stringValue = L.pathHints
            } else {
                found = []
                statusLabel.stringValue = L.pathNoFolder((folder as NSString).abbreviatingWithTildeInPath)
            }
        }
        rows = found
        table.reloadData()
        let keep = keepSelection ? previous.flatMap { p in rows.firstIndex { $0.item.path == p } } : nil
        select(row: rows.isEmpty ? -1 : (keep ?? 0))
    }

    /// tab while typing a path: take the selected candidate.
    func completePath() {
        guard let item = selectedRow?.item else { return }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir) // a symlink to a folder completes like one
        let text = (item.path as NSString).abbreviatingWithTildeInPath + (isDir.boolValue ? "/" : "")
        searchField.stringValue = text
        searchField.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        queryChanged(text)
    }

    /// ⏎ while typing a path: the path as typed if it exists, otherwise the selected candidate.
    func commitPath() {
        let text = searchField.stringValue
        let typed = (PathCompletion.expand(text, base: currentPath, home: NSHomeDirectory()) as NSString).standardizingPath
        var isDir: ObjCBool = false
        if !text.isEmpty, FileManager.default.fileExists(atPath: typed, isDirectory: &isDir) {
            if isDir.boolValue {
                navigate(to: typed, select: nil)
            } else {
                navigate(to: (typed as NSString).deletingLastPathComponent, select: (typed as NSString).lastPathComponent)
            }
        } else if selectedRow != nil {
            activateSelection(openFiles: false)
        } else {
            statusLabel.stringValue = L.pathNotFound(text)
        }
    }
}
