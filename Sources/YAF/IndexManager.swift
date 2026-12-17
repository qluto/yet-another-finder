import Foundation
import YAFCore

/// One window's view of the index for the folder it is browsing. The index itself lives in the
/// `IndexPool` and is shared: two windows on the same tree use one walk and one copy in memory.
///
/// `ensure` picks the index for a folder: the one already in use if its walk reaches the folder,
/// else another one in memory, else one saved on disk, else a new walk rooted at the folder.
/// So drilling down never re-walks, entering a folder the index skips (`node_modules`, a hidden
/// folder) gets an index of its own, and coming back out re-adopts the wider one.
@MainActor
final class IndexManager {
    private var shared: SharedIndex?
    /// Closed window: never start walking or watching again (a late paste callback may navigate).
    private var isShutDown = false
    /// Whether the owning window is currently visible (true by default for headless tests).
    private var visible = true

    /// Index content changed (walk progress, or an update was applied).
    var onProgress: (() -> Void)?
    /// The folder being shown changed on disk: re-read its listing.
    var onFocusChanged: (() -> Void)?

    var index: FileIndex? { shared?.index }
    /// Per-folder aggregates, built once the walk completes (nil until then).
    var table: FolderTable? { shared?.table }
    /// Last applied update, for tests and diagnostics.
    var lastUpdate: IndexUpdateResult? { shared?.lastUpdate }
    /// FolderTable builds started (tests: bounded under sustained change).
    var tableBuildsForTesting: Int { shared?.tableBuilds ?? 0 }

    /// Returns the relative scope of `path` inside the index now in use for it.
    @discardableResult
    func ensure(for path: String, includeHidden hidden: Bool) -> String {
        guard !isShutDown else { return "" }
        let options = WalkOptions.configured(includeHidden: hidden)
        let next = IndexPool.shared.acquire(path: path, options: options, current: shared)
        if next !== shared {
            let previous = shared
            shared = next
            next.add(self, visible: visible) // before leaving the old one: it may be the same tree's parent
            previous?.remove(self)
        }
        let scope = Self.scope(of: path, under: next.root) ?? ""
        next.setFocus(self, scope: scope)
        return scope
    }

    func setVisible(_ isVisible: Bool) {
        guard !isShutDown, visible != isVisible else { return }
        visible = isVisible
        shared?.setVisible(self, isVisible)
    }

    /// YAF changed files itself: patch those folders in now instead of waiting for FSEvents
    /// (whose echo then finds nothing new).
    func refresh(folders: Set<String>) { shared?.refresh(folders: folders) }

    /// Waits until queued updates have run (tests).
    func drainForTesting() { shared?.drainForTesting() }

    /// The window is closing: let go of the index now (deallocation may come later).
    func shutdown() {
        isShutDown = true
        shared?.remove(self)
        shared = nil
    }

    static func scope(of path: String, under root: String) -> String? {
        if path == root { return "" }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }
}
