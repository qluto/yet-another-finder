import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [BrowserWindowController] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        // Keep the on-disk thumbnail cache bounded (oldest first), off the launch path.
        let thumbs = Thumbnails.shared
        DispatchQueue.global(qos: .background).async { thumbs.trimDisk(maxBytes: 1 << 30) }
        let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
        let start = args.first.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
        openWindow(at: start)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @objc func newWindow(_ sender: Any?) {
        openWindow(at: controllers.last?.currentPath ?? NSHomeDirectory())
    }

    private func openWindow(at path: String) {
        let c = BrowserWindowController(path: path)
        controllers.append(c)
        c.showWindow(nil)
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
