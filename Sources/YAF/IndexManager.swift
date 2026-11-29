import Foundation
import YAFCore

/// Owns the background index for the folder being browsed. Navigating into a
/// subfolder reuses the existing index (search is scoped by path prefix), so
/// drilling down never re-walks the disk.
@MainActor
final class IndexManager {
    private(set) var index: FileIndex?
    private var cancel = CancelToken()
    private var includeHidden = false
    private var timer: Timer?
    var onProgress: (() -> Void)?

    /// Returns the relative scope of `path` inside the active index, starting a new walk if needed.
    @discardableResult
    func ensure(for path: String, includeHidden hidden: Bool) -> String {
        if let idx = index, hidden == includeHidden, let scope = Self.scope(of: path, under: idx.root) {
            return scope
        }
        cancel.cancel()
        let token = CancelToken()
        cancel = token
        includeHidden = hidden
        let idx = FileIndex(root: path)
        index = idx
        let opts = WalkOptions(includeHidden: hidden)
        DispatchQueue.global(qos: .userInitiated).async {
            ParallelWalker.walk(index: idx, options: opts, cancel: token)
        }
        timer?.invalidate()
        // Coalesced progress ticks: results stream into an open search ~10×/s while walking.
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick(idx) }
        }
        return ""
    }

    private func tick(_ idx: FileIndex) {
        guard index === idx else { return }
        let complete = idx.snapshot().complete
        onProgress?()
        if complete { timer?.invalidate(); timer = nil }
    }

    static func scope(of path: String, under root: String) -> String? {
        if path == root { return "" }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }
}
