import AppKit
import YAFCore

/// Bookmarks (`m` / `'`) and the visit history behind the jump list (`z`), shared by every
/// window and kept across launches.
@MainActor
final class PlacesStore {
    /// Self-tests never read or write the saved places.
    static let shared = PlacesStore(persist: !CommandLine.arguments.contains { $0.hasPrefix("--selftest") })
    static let marksKey = "YAFMarks"
    static let visitsKey = "YAFVisits"

    private let persist: Bool
    private(set) var marks: [Character: String] = [:]
    private(set) var visits = VisitLog()
    private var saveScheduled = false

    /// - Parameter persist: false → memory only, and the jump list offers no real places or
    ///   volumes of this Mac (tests).
    init(persist: Bool) {
        self.persist = persist
        guard persist else { return }
        let d = UserDefaults.standard
        for (k, v) in d.dictionary(forKey: Self.marksKey) as? [String: String] ?? [:] {
            if let c = k.first, k.count == 1 { marks[c] = v }
        }
        if let data = d.data(forKey: Self.visitsKey), let log = try? JSONDecoder().decode(VisitLog.self, from: data) { visits = log }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveVisits() }
        }
    }

    func setMark(_ c: Character, _ path: String) {
        marks[c] = path
        guard persist else { return }
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: marks.map { (String($0.key), $0.value) }), forKey: Self.marksKey)
    }

    func visit(_ path: String) {
        visits.visit(path, now: Int64(Date().timeIntervalSince1970))
        scheduleSave()
    }

    /// A visited folder no longer exists.
    func forget(_ path: String) {
        visits.forget(path)
        scheduleSave()
    }

    /// Saved a moment later, off the navigation path (and at quit).
    private func scheduleSave() {
        guard persist, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated { self?.saveVisits() }
        }
    }

    private func saveVisits() {
        guard persist, saveScheduled else { return }
        saveScheduled = false
        if let data = try? JSONEncoder().encode(visits) { UserDefaults.standard.set(data, forKey: Self.visitsKey) }
    }

    /// Home and the usual folders, then mounted volumes.
    var systemPlaces: (standard: [String], volumes: [String]) {
        guard persist else { return ([], []) }
        let home = NSHomeDirectory()
        let standard = [home, home + "/Desktop", home + "/Documents", home + "/Downloads", "/Applications"]
        let volumes = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []).map(\.path)
        return (standard, volumes)
    }
}
