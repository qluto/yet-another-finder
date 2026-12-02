import AppKit
import YAFCore

extension SelfTest {
    /// Timing only: how long opening folders takes (same code runs against the old build to compare).
    static func navTiming() -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-nav-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        try? fm.createDirectory(atPath: root + "/many", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/few/a/b/c/d/e/f", withIntermediateDirectories: true)
        for i in 0..<5_000 { fm.createFile(atPath: root + "/many/file-\(i).dat", contents: Data(count: i % 97)) }
        for i in 0..<40 { fm.createFile(atPath: root + "/few/a/b/c/d/e/f/n\(i).txt", contents: Data(count: 3)) }
        let c = BrowserWindowController(path: root, shelf: ShelfStore(defaultsKey: nil))
        c.window!.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        let end = Date().addingTimeInterval(2)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        func time(_ path: String) -> (Double, Double) {
            var ts: [Double] = []
            for _ in 0..<15 {
                c.navigate(to: root, select: nil)
                let t0 = DispatchTime.now().uptimeNanoseconds
                c.navigate(to: path, select: nil)
                ts.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            }
            ts.sort()
            return (ts[0], ts[ts.count / 2])
        }
        let many = time(root + "/many"), few = time(root + "/few/a/b/c/d/e/f")
        print(String(format: "nav-timing: 5,000 files min %.2f ms median %.2f ms · 40 files, 7 levels down min %.3f ms median %.3f ms", many.0, many.1, few.0, few.1))
        c.window!.close()
        return true
    }
}
