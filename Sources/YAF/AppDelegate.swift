import AppKit
import YAFCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [BrowserWindowController] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        NotificationCenter.default.addObserver(forName: L.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { NSApp.mainMenu = self?.makeMenu() }
        }
        // Keep the on-disk thumbnail cache bounded (oldest first), off the launch path.
        let thumbs = Thumbnails.shared
        DispatchQueue.global(qos: .background).async { thumbs.trimDisk(maxBytes: 1 << 30) }
        let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
        if let path = args.first {
            // Dev path: binary run directly (`YAF ~/dev`), not through Launch Services.
            openWindow(at: (path as NSString).expandingTildeInPath)
            NSApp.activate()
            return
        }
        // Launched to handle yaf:// URLs (the `yaf` command): those open their own windows.
        let isDefaultLaunch = notification.userInfo?["NSApplicationLaunchIsDefaultLaunchKey"] as? Bool ?? true
        if isDefaultLaunch && controllers.isEmpty {
            openWindow(at: NSHomeDirectory())
        }
    }

    /// `yaf <path>` → yaf://open|reveal?path=… (works whether or not YAF was already running).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let req = LaunchRequest(url: url) else { continue }
            let (folder, select) = req.target
            if let existing = controllers.first(where: { $0.currentPath == folder && $0.window?.isVisible == true }) {
                existing.show(folder: folder, select: select)
                existing.showWindow(nil)
            } else {
                openWindow(at: folder, select: select)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Never quit in the middle of a copy/move: wait for it (its journal must reach the undo stack).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ShelfStore.shared.busy else { return .terminateNow }
        ShelfStore.shared.onIdle { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    @objc func newWindow(_ sender: Any?) {
        openWindow(at: controllers.last?.currentPath ?? NSHomeDirectory())
    }

    private func openWindow(at path: String, select: String? = nil) {
        let c = BrowserWindowController(path: path, select: select)
        controllers.append(c)
        c.showWindow(nil)
        // Forget closed windows so they are neither reused nor kept alive.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: c.window, queue: .main) { [weak self, weak c] _ in
            MainActor.assumeIsolated { self?.controllers.removeAll { $0 === c } }
        }
    }

    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem()
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            holder.submenu = m
            main.addItem(holder)
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = target
            return i
        }
        submenu("YAF", [
            item(L.menuAbout, #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item(L.menuHide, #selector(NSApplication.hide(_:)), "h"),
            item(L.menuQuit, #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu(L.menuFile, [
            item(L.menuNewWindow, #selector(newWindow(_:)), "n", target: self),
            item(L.menuCloseWindow, #selector(NSWindow.performClose(_:)), "w"),
        ])
        // Standard Edit menu so the search field gets ⌘V/⌘A/undo and the IME behaves.
        submenu(L.menuEdit, [
            item(L.menuUndo, Selector(("undo:")), "z"),
            item(L.menuCut, #selector(NSText.cut(_:)), "x"),
            item(L.menuCopy, #selector(NSText.copy(_:)), "c"),
            item(L.menuPaste, #selector(NSText.paste(_:)), "v"),
            item(L.menuSelectAll, #selector(NSText.selectAll(_:)), "a"),
        ])
        // ⌘= is the unshifted key on US layouts; keep it working without cluttering the menu.
        let zoomAlt = item(L.menuZoomIn, #selector(BrowserWindowController.zoomTilesIn(_:)), "=")
        zoomAlt.isHidden = true
        zoomAlt.allowsKeyEquivalentWhenHidden = true
        let language = NSMenuItem(title: L.menuLanguage, action: nil, keyEquivalent: "")
        let langMenu = NSMenu(title: L.menuLanguage)
        for (title, value) in [(L.menuLanguageSystem, AppLanguage.system), (L.languageNameJA, .ja), (L.languageNameEN, .en)] {
            let i = item(title, #selector(chooseLanguage(_:)), target: self)
            i.representedObject = value.rawValue
            i.state = L.setting == value ? .on : .off
            langMenu.addItem(i)
        }
        language.submenu = langMenu
        submenu(L.menuView, [
            item(L.menuZoomIn, #selector(BrowserWindowController.zoomTilesIn(_:)), "+"),
            zoomAlt,
            item(L.menuZoomOut, #selector(BrowserWindowController.zoomTilesOut(_:)), "-"),
            item(L.menuZoomReset, #selector(BrowserWindowController.zoomTilesReset(_:)), "0"),
            .separator(),
            language,
        ])
        return main
    }

    /// Self-test hook.
    func menuForTesting() -> NSMenu { makeMenu() }

    @objc func chooseLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let lang = AppLanguage(rawValue: raw) else { return }
        // Also steer AppKit's own strings (context menus, panels) on the next launch.
        switch lang {
        case .system: UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .ja, .en: UserDefaults.standard.set([lang.rawValue], forKey: "AppleLanguages")
        }
        L.set(lang) // windows re-label themselves via L.didChange
    }
}
