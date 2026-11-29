import Foundation

/// A `yaf://open?path=…` / `yaf://reveal?path=…` request (sent by the `yaf` command).
public struct LaunchRequest: Equatable, Sendable {
    public enum Action: String, Sendable { case open, reveal }
    public let action: Action
    public let path: String

    public init(action: Action, path: String) {
        self.action = action
        self.path = path
    }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == "yaf",
              let host = url.host(), let action = Action(rawValue: host.lowercased()),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = comps.queryItems?.first(where: { $0.name == "path" })?.value,
              path.hasPrefix("/") else { return nil }
        self.action = action
        self.path = (path as NSString).standardizingPath
    }

    /// Folder to show and the item to select in it.
    public var target: (folder: String, select: String?) {
        switch action {
        case .open: return (path, nil)
        case .reveal:
            let parent = (path as NSString).deletingLastPathComponent
            return (parent.isEmpty ? "/" : parent, (path as NSString).lastPathComponent)
        }
    }
}
