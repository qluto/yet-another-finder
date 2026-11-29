import AppKit
import YAFCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [BrowserWindowController] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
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
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About YAF", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide YAF", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit YAF", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "n")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu

        // Standard Edit menu so the search field gets ⌘V/⌘A/undo and the IME behaves.
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        let viewItem = NSMenuItem()
        main.addItem(viewItem)
        let viewMenu = NSMenu(title: "表示")
        viewMenu.addItem(withTitle: "タイルを拡大", action: #selector(BrowserWindowController.zoomTilesIn(_:)), keyEquivalent: "+")
        // ⌘= is the unshifted key on US layouts; keep it working without cluttering the menu.
        let alt = viewMenu.addItem(withTitle: "タイルを拡大", action: #selector(BrowserWindowController.zoomTilesIn(_:)), keyEquivalent: "=")
        alt.isHidden = true
        alt.allowsKeyEquivalentWhenHidden = true
        viewMenu.addItem(withTitle: "タイルを縮小", action: #selector(BrowserWindowController.zoomTilesOut(_:)), keyEquivalent: "-")
        viewMenu.addItem(withTitle: "タイルを標準サイズに", action: #selector(BrowserWindowController.zoomTilesReset(_:)), keyEquivalent: "0")
        viewItem.submenu = viewMenu
        return main
    }
}
