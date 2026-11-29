import Foundation

/// "What kind of folder is this?" — answered from the names directly inside it (a sub-millisecond
/// listing, hidden entries included). Only *certain* signals become badges: marker files,
/// folder-of-folders, empty. Statistical guesses (e.g. "documents folder") are left to the
/// composition bar rather than asserted as a label.
public struct FolderProfile: Sendable, Equatable {
    public enum Badge: String, Sendable, CaseIterable, Equatable {
        case git, swiftPackage, xcode, node, python, rust, go, ruby, docker
    }
    public enum Shape: Sendable, Equatable {
        case empty
        case folderOfFolders   // only folders, or ≥ 3 folders with ≤ 2 stray files (not a project)
        case regular
    }

    public let badges: [Badge]
    public let shape: Shape
    /// Direct children as the list shows them (hidden ones excluded unless shown).
    public let folders: Int
    public let files: Int

    public static func detect(_ allEntries: [FileItem], includeHidden: Bool) -> FolderProfile {
        let names = Set(allEntries.map(\.name))
        var badges: [Badge] = []
        if names.contains(".git") { badges.append(.git) }
        if names.contains("Package.swift") { badges.append(.swiftPackage) }
        if allEntries.contains(where: { $0.ext == "xcodeproj" || $0.ext == "xcworkspace" }) || names.contains("project.yml") {
            badges.append(.xcode)
        }
        if names.contains("package.json") { badges.append(.node) }
        if !names.isDisjoint(with: ["pyproject.toml", "setup.py", "requirements.txt", "Pipfile", "uv.lock"]) { badges.append(.python) }
        if names.contains("Cargo.toml") { badges.append(.rust) }
        if names.contains("go.mod") { badges.append(.go) }
        if names.contains("Gemfile") { badges.append(.ruby) }
        if !names.isDisjoint(with: ["Dockerfile", "compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml"]) {
            badges.append(.docker)
        }
        let visible = includeHidden ? allEntries : allEntries.filter { !$0.isHidden }
        let folders = visible.filter { $0.isDirectory && !$0.isPackage }.count
        let files = visible.count - folders
        // Folder of folders: nothing but folders, or many folders with a stray file or two —
        // but never a project (a package with Sources/ + 2 files is a project, not a container).
        let isProject = badges.contains { $0 != .git }
        let shape: Shape
        if visible.isEmpty { shape = .empty }
        else if folders > 0 && (files == 0 || (files <= 2 && folders >= 3 && !isProject)) { shape = .folderOfFolders }
        else { shape = .regular }
        return FolderProfile(badges: badges, shape: shape, folders: folders, files: files)
    }
}

/// Current branch without running git: reads `.git/HEAD` (or follows a worktree's `.git` file).
public enum GitInfo {
    public static func branch(inFolder folder: String) -> String? {
        let dotGit = folder + "/.git"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir) else { return nil }
        var gitDir = dotGit
        if !isDir.boolValue {
            // Worktree / submodule: ".git" is a file containing "gitdir: <path>".
            guard let s = readSmall(dotGit), let line = s.split(separator: "\n").first, line.hasPrefix("gitdir:") else { return nil }
            let p = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            gitDir = p.hasPrefix("/") ? p : (folder as NSString).appendingPathComponent(p)
        }
        guard let head = readSmall(gitDir + "/HEAD")?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if head.hasPrefix("ref: refs/heads/") { return String(head.dropFirst("ref: refs/heads/".count)) }
        if head.count >= 7, head.allSatisfy(\.isHexDigit) { return String(head.prefix(7)) } // detached
        return nil
    }

    /// Reads at most 4 KB, never a symlink target or a cloud-only (dataless) file.
    static func readSmall(_ path: String) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= 4096,
              (st.st_flags & UInt32(SF_DATALESS)) == 0,
              let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        return (try? fh.read(upToCount: 4096)).flatMap { String(data: $0, encoding: .utf8) }
    }
}
