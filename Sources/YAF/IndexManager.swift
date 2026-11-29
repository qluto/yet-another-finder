import Foundation
import YAFCore

/// Owns the background index for the folder being browsed. Navigating into a
/// subfolder reuses the existing index (search is scoped by path prefix), so
/// drilling down never re-walks the disk.
@MainActor
final class IndexManager {
    private(set) var index: FileIndex?
    /// Per-folder aggregates, built once the walk completes (nil until then).
    private(set) var table: FolderTable?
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
        table = nil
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
        let snap = idx.snapshot()
        onProgress?()
        if snap.complete {
            timer?.invalidate(); timer = nil
            // One pass over the finished index; afterwards per-folder stats are table lookups.
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let built = FolderTable.build(snap)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.index === idx else { return }
                        self.table = built
                        self.onProgress?()
                    }
                }
            }
        }
    }

    /// Files changed on disk: drop the index so the next `ensure` walks again.
    func invalidate() {
        cancel.cancel()
        timer?.invalidate(); timer = nil
        index = nil
        table = nil
    }

    static func scope(of path: String, under root: String) -> String? {
        if path == root { return "" }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }
}
