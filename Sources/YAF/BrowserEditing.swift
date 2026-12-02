import AppKit
import YAFCore

// MARK: - Rename (cw / F2), new file or folder (a / ⇧⌘N), duplicate (⌘D), trash the shelf (D)

extension BrowserWindowController {
    func beginRename() {
        guard let hit = selectedRow?.item else { return }
        if mode == .search {
            // Rename where the item lives, with its neighbours in view.
            navigate(to: (hit.path as NSString).deletingLastPathComponent, select: hit.name)
        }
        guard let item = selectedRow?.item, item.path == hit.path else { return }
        beginPrompt(.rename(item))
    }

    func beginPrompt(_ kind: PromptKind) {
        if mode == .search { endSearch(restore: true) }
        guard case .idle = pasteState else { return }
        prompt = kind
        configureInputBar()
        let text: String
        var selection: NSRange
        switch kind {
        case .rename(let item):
            text = item.name
            // Select the part before the extension, as Finder does.
            let stem = item.isDirectory && !item.isPackage ? item.name : (item.name as NSString).deletingPathExtension
            selection = NSRange(location: 0, length: ((stem.isEmpty ? item.name : stem) as NSString).length)
        case .create:
            text = ""
            selection = NSRange(location: 0, length: 0)
        case .newFolder:
            let here = currentPath == "/" ? "" : currentPath
            text = PastePlan.uniqueName(L.untitledFolder, isDirectory: true) { PastePlan.exists(here + "/" + $0) }
            selection = NSRange(location: 0, length: (text as NSString).length)
        }
        searchField.stringValue = text
        window?.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectedRange = selection
        statusLabel.stringValue = L.promptKeys
    }

    /// - Parameter refocus: false when the field already lost focus (the user clicked elsewhere).
    func endPrompt(refocus: Bool = true) {
        guard prompt != nil else { return }
        prompt = nil
        searchField.stringValue = ""
        configureInputBar()
        if refocus { window?.makeFirstResponder(table) }
        statusLabel.stringValue = L.items(items.count)
    }

    /// ⏎ in a rename / new-item prompt. On a problem the prompt stays open with the reason shown.
    func commitPrompt() {
        guard let kind = prompt else { return }
        var name = searchField.stringValue
        var directory = false
        switch kind {
        case .rename: break
        case .newFolder: directory = true
        case .create: directory = name.hasSuffix("/")
        }
        if directory { while name.hasSuffix("/") { name.removeLast() } }
        if let problem = FileOperator.problem(withName: name) {
            statusLabel.stringValue = L.nameProblem(problem)
            return
        }
        guard !shelfStore.busy else { statusLabel.stringValue = L.busy; return }
        let result: FileOpResult
        let done: String
        switch kind {
        case .rename(let item):
            if name == item.name { endPrompt(); return }
            result = FileOperator.rename(item.path, to: name)
            done = L.renamed(item.name, name)
        case .create, .newFolder:
            result = FileOperator.create(name: name, in: currentPath, directory: directory)
            done = L.created(name, folder: directory)
        }
        if let f = result.failures.first {
            statusLabel.stringValue = f.message == String(cString: strerror(EEXIST)) ? L.nameTaken(name) : L.editFailed(name, f.message)
            return
        }
        endPrompt()
        shelfStore.busy = true
        let folders = shelfStore.finishEdit(result, sender: self)
        filesChanged(folders, select: name)
        statusLabel.stringValue = done
    }

    /// ⌘D: a copy next to the original ("name 2.ext"); an APFS clone, so it is instant.
    func duplicateSelected() {
        guard let item = selectedRow?.item else { return }
        guard case .idle = pasteState, !shelfStore.busy else { statusLabel.stringValue = L.busy; return }
        let folder = (item.path as NSString).deletingLastPathComponent
        let prefix = folder == "/" ? "" : folder
        let name = PastePlan.uniqueName(item.name, isDirectory: item.isDirectory && !item.isPackage) { PastePlan.exists(prefix + "/" + $0) }
        let steps = [PastePlan.Step(source: item.path, target: prefix + "/" + name, replaces: false)]
        shelfStore.busy = true
        let trash = shelfStore.trash
        let store = shelfStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = FileOperator.run(steps, mode: .copy, destination: folder, trash: trash)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let folders = store.finishEdit(result, sender: self ?? store)
                    guard let self else { return }
                    if let f = result.failures.first {
                        self.statusLabel.stringValue = L.editFailed(item.name, f.message)
                        return
                    }
                    self.filesChanged(folders, select: name)
                    self.statusLabel.stringValue = L.duplicated(name)
                }
            }
        }
    }

    /// D: everything on the shelf goes to the Trash, after a confirmation in the shelf strip.
    func beginTrashShelf() {
        guard case .idle = pasteState else { return }
        guard !shelfStore.busy else { statusLabel.stringValue = L.busy; return }
        guard !shelfStore.shelf.isEmpty else { statusLabel.stringValue = L.shelfEmpty; return }
        pasteState = .confirmTrash(shelfStore.shelf.paths)
        renderShelf()
    }
}

// MARK: - Sorting (sn / ss / sm, or a click on a column header)

extension BrowserWindowController {
    static let sortKeyKey = "YAFSortKey"
    static let sortReversedKey = "YAFSortReversed"

    static func savedListOrder() -> ListOrder {
        let d = UserDefaults.standard
        return ListOrder(key: SortKey(rawValue: d.string(forKey: sortKeyKey) ?? "") ?? .name, reversed: d.bool(forKey: sortReversedKey))
    }

    func applySort(_ order: ListOrder) {
        sortOrder = order
        UserDefaults.standard.set(order.key.rawValue, forKey: Self.sortKeyKey)
        UserDefaults.standard.set(order.reversed, forKey: Self.sortReversedKey)
        updateSortIndicators()
        resortItems()
        statusLabel.stringValue = L.sortedBy(order)
    }

    func updateSortIndicators() {
        for col in table.tableColumns {
            let key: SortKey = switch col.identifier.rawValue {
            case "name": .name
            case "size": .size
            default: .modified
            }
            // Names start ascending; sizes and dates start with the largest / newest on top.
            let ascending = (key == .name) != sortOrder.reversed
            let image = key == sortOrder.key ? NSImage(named: ascending ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator") : nil
            table.setIndicatorImage(image, in: col)
        }
    }
}

// MARK: - Context menu

extension BrowserWindowController {
    /// - Parameter row: the row under the pointer, or -1 for the empty area below the list.
    func contextMenu(forRow row: Int) -> NSMenu? {
        if row >= 0 { select(row: row) }
        window?.makeFirstResponder(mode == .search && row < 0 ? searchField : table)
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            menu.addItem(i)
        }
        if row >= 0, let item = selectedRow?.item {
            add(L.ctxOpen, #selector(ctxOpen(_:)))
            if !item.isDirectory || item.isPackage, !item.isDataless {
                let holder = NSMenuItem(title: L.ctxOpenWith, action: nil, keyEquivalent: "")
                holder.submenu = openWithMenu(for: item.url)
                if holder.submenu?.items.isEmpty == false { menu.addItem(holder) }
            }
            add(L.ctxReveal, #selector(ctxReveal(_:)))
            menu.addItem(.separator())
            add(L.ctxRename, #selector(ctxRename(_:)))
            add(L.ctxDuplicate, #selector(ctxDuplicate(_:)))
            add(shelfStore.shelf.contains(item.path) ? L.ctxUnshelve : L.ctxShelve, #selector(ctxShelve(_:)))
            add(L.ctxCopyPath, #selector(ctxCopyPath(_:)))
            menu.addItem(.separator())
            add(L.ctxTrash, #selector(ctxTrash(_:)))
            menu.addItem(.separator())
        }
        add(L.ctxNewFolder, #selector(ctxNewFolder(_:)))
        add(L.ctxNewFile, #selector(ctxNewFile(_:)))
        return menu
    }

    /// Apps that can open the file, the default one first.
    private func openWithMenu(for url: URL) -> NSMenu {
        let menu = NSMenu()
        let ws = NSWorkspace.shared
        var apps = ws.urlsForApplications(toOpen: url)
        if let preferred = ws.urlForApplication(toOpen: url) {
            apps.removeAll { $0 == preferred }
            apps.insert(preferred, at: 0)
        }
        for app in apps.prefix(16) {
            let i = NSMenuItem(title: FileManager.default.displayName(atPath: app.path), action: #selector(ctxOpenWith(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = app
            let icon = ws.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            i.image = icon
            menu.addItem(i)
        }
        return menu
    }

    @objc private func ctxOpen(_ sender: Any?) { perform(.activate) }
    @objc private func ctxOpenWith(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL, let file = selectedRow?.item.url else { return }
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
    @objc private func ctxReveal(_ sender: Any?) { perform(.revealInFinder) }
    @objc private func ctxRename(_ sender: Any?) { perform(.rename) }
    @objc private func ctxDuplicate(_ sender: Any?) { perform(.duplicate) }
    @objc private func ctxShelve(_ sender: Any?) {
        guard let item = selectedRow?.item else { return }
        shelfStore.update { $0.toggle(Shelf.Item(item)) }
    }
    @objc private func ctxCopyPath(_ sender: Any?) { perform(.copyPath) }
    @objc private func ctxTrash(_ sender: Any?) { perform(.trash(1)) }
    @objc private func ctxNewFolder(_ sender: Any?) { perform(.newFolder) }
    @objc private func ctxNewFile(_ sender: Any?) { perform(.create) }
}
