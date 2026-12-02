import Darwin
import Foundation

/// Answers "does the walk rooted at `root` go into `path`?" from the rules alone (a few lstat
/// calls), without looking at any index. So it also works for an index that is still being
/// walked, or one that is saved on disk and not loaded.
public enum IndexCoverage {
    /// True iff `path` is `root` or a folder below it that the walk descends into: every
    /// component on the way is a real directory (not a symlink) on the root's volume, not a
    /// cloud placeholder, not pruned (`node_modules`…), not a package, and hidden only when
    /// hidden files are indexed. Uses the same `EntryRules.classify` as the walk itself.
    public static func covers(root: String, path: String, options: WalkOptions) -> Bool {
        var rootStat = stat()
        // stat, not lstat: the root may be a symlink (`yaf /tmp`); the walk lists through it.
        guard stat(root, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else { return false }
        if path == root { return true }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return false }
        let rules = EntryRules(options: options, rootDevice: rootStat.st_dev)
        var current = root == "/" ? "" : root
        for component in path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: true) {
            current += "/" + component
            var st = stat()
            guard lstat(current, &st) == 0 else { return false }
            let kind: EntryKind
            switch st.st_mode & S_IFMT {
            case S_IFDIR: kind = .directory
            case S_IFLNK: kind = .symlink
            case S_IFREG: kind = .file
            default: kind = .other
            }
            let descends = Array(component.utf8).withUnsafeBytes { name in
                rules.classify(RawEntry(name: name, kind: kind, size: 0, mtime: 0, flags: st.st_flags, device: st.st_dev))?.descend ?? false
            }
            guard descends else { return false }
        }
        return true
    }
}
