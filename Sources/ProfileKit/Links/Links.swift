import Foundation

/// Folder-level files that can be shared between profiles by symlink (§6.7).
public struct LinkItem: Sendable, Hashable, Identifiable {
    public var name: String
    public var isDirectory: Bool
    public var standard: Bool
    public var id: String { name }

    public static let all: [LinkItem] = [
        LinkItem(name: "settings.json", isDirectory: false, standard: true),
        LinkItem(name: "CLAUDE.md", isDirectory: false, standard: true),
        LinkItem(name: "skills", isDirectory: true, standard: true),
        LinkItem(name: "agents", isDirectory: true, standard: true),
        LinkItem(name: "commands", isDirectory: true, standard: true),
        LinkItem(name: "output-styles", isDirectory: true, standard: false),
        LinkItem(name: "hooks", isDirectory: true, standard: false),
        LinkItem(name: "keybindings.json", isDirectory: false, standard: false),
    ]

    /// Never linked, whatever the user picks.
    public static let forbidden: Set<String> = [".claude.json", ".credentials.json", "projects", "sessions", "history.jsonl", "plugins", "statsig", "todos", "shell-snapshots", "ide", "backups"]

    public static func named(_ n: String) -> LinkItem? { all.first { $0.name == n } }
}

/// Claude Code's login file in one account folder. `Links.swift` is the only file that names
/// `.credentials.json`, and this only ever checks whether the file is there: it never opens it.
public enum ClaudeLoginFile {
    /// The file's name, for a check that must refuse any other file carrying it.
    public static let fileName = ".credentials.json"

    public static func url(in folder: URL) -> URL { folder.appendingPathComponent(".credentials.json") }

    /// Whether the folder holds a login file, so Remove can say that it goes to the Trash with the folder.
    public static func exists(in folder: URL) -> Bool { FileOps.entryExists(url(in: folder)) }
}

public enum LinkStatus: Sendable, Equatable {
    case source
    case shared
    case sharedElsewhere(String)
    case broken(String)
    case ownIdentical
    case ownDifferent
    case missing
    /// The source folder doesn't have this item either.
    case notInSource

    public var label: String {
        switch self {
        case .source: return "Source"
        case .shared: return "Shared"
        case .sharedElsewhere: return "Shared from elsewhere"
        case .broken: return "Broken link"
        case .ownIdentical: return "Own copy (identical)"
        case .ownDifferent: return "Own copy (different)"
        case .missing: return "Missing"
        case .notInSource: return "Not in source"
        }
    }

    public var explanation: String {
        switch self {
        case .source: return "This folder is where shared files live."
        case .shared: return "A link to the shared file. Changes anywhere apply everywhere."
        case .sharedElsewhere(let t): return "A link, but to \(t) rather than the shared source."
        case .broken(let t): return "A link to \(t), which doesn't exist."
        case .ownIdentical: return "A separate copy that currently matches the shared one."
        case .ownDifferent: return "A separate copy with different contents."
        case .missing: return "This profile doesn't have it; the shared one exists."
        case .notInSource: return "The shared source doesn't have this item."
        }
    }
}

/// App configuration for shared links.
public struct LinkConfig: Codable, Sendable, Equatable {
    public var sourcePath: String
    /// Items that new profiles get linked by default.
    public var enabledItems: [String]

    public static func defaults(_ env: PDEnvironment) -> LinkConfig {
        LinkConfig(sourcePath: env.defaultFolder.path, enabledItems: LinkItem.all.filter(\.standard).map(\.name))
    }

    public static func load(_ env: PDEnvironment) -> LinkConfig {
        (try? FileOps.readJSON(LinkConfig.self, from: env.linksFile)) ?? defaults(env)
    }

    public func save(_ env: PDEnvironment) throws { try FileOps.writeJSON(self, to: env.linksFile) }

    public var source: URL { URL(fileURLWithPath: sourcePath) }
}

public enum LinkInspector {
    public static func isSource(folder: URL, source: URL) -> Bool {
        FileOps.realPath(folder) == FileOps.realPath(source)
    }

    public static func status(item: LinkItem, folder: URL, source: URL) -> LinkStatus {
        status(name: item.name, folder: folder, source: source)
    }

    /// `folder/name` against `source/(sourceName ?? name)`: Codex's `AGENTS.md` is checked against the shared `CLAUDE.md`.
    public static func status(name: String, folder: URL, source: URL, sourceName: String? = nil) -> LinkStatus {
        if isSource(folder: folder, source: source) { return .source }
        let p = folder.appendingPathComponent(name)
        let s = source.appendingPathComponent(sourceName ?? name)
        if FileOps.isSymlink(p) {
            let target = FileOps.readLink(p) ?? "?"
            let resolved = URL(fileURLWithPath: target, relativeTo: folder).standardizedFileURL
            if !FileOps.exists(resolved) { return .broken(target) }
            if FileOps.realPath(p) == FileOps.realPath(s) { return .shared }
            return .sharedElsewhere(target)
        }
        let sourceExists = FileOps.exists(s)
        if !FileOps.entryExists(p) { return sourceExists ? .missing : .notInSource }
        guard sourceExists else { return .notInSource }
        return TreeHashCache.shared.hash(p) == TreeHashCache.shared.hash(s) ? .ownIdentical : .ownDifferent
    }

    /// Line-based diff summary for "Own copy (different)" files (text only).
    public static func diffSummary(item: LinkItem, folder: URL, source: URL) -> String? {
        guard !item.isDirectory,
              let a = try? String(contentsOf: folder.appendingPathComponent(item.name), encoding: .utf8),
              let b = try? String(contentsOf: source.appendingPathComponent(item.name), encoding: .utf8) else { return nil }
        let la = Set(a.split(separator: "\n")), lb = Set(b.split(separator: "\n"))
        return "\(la.subtracting(lb).count) line(s) only here, \(lb.subtracting(la).count) only in the shared copy"
    }
}

/// Performs link operations. Originals are moved into the plan's backup folder, never deleted.
public enum LinkExecutor {
    /// Whether `item` may be linked to `source/(sourceName ?? item)`: one of Claude's shared items under its own
    /// name, or Codex's `AGENTS.md` to the shared `CLAUDE.md`.
    public static func canLink(_ item: String, sourceName: String?) -> Bool {
        if LinkItem.forbidden.contains(item) { return false }
        if let sourceName { return item == CodexSkills.instructions && sourceName == CodexSkills.sharedInstructions }
        return LinkItem.named(item) != nil
    }

    /// Replace `folder/item` with a symlink to `source/(sourceName ?? item)`. Returns the backup marker for undo:
    /// a path the original was moved to, "symlink:<old target>", or nil if nothing was there.
    public static func link(item: String, folder: URL, source: URL, backupDir: URL, sourceName: String? = nil) throws -> String? {
        guard canLink(item, sourceName: sourceName) else { throw PDError.refused("\(item) can't be shared") }
        guard !LinkInspector.isSource(folder: folder, source: source) else { throw PDError.refused("That folder is the shared source; it can't link to itself") }
        let p = folder.appendingPathComponent(item)
        let s = source.appendingPathComponent(sourceName ?? item)
        guard FileOps.exists(s) else { throw PDError.precondition("The shared source has no \(sourceName ?? item)") }
        var marker: String?
        if FileOps.isSymlink(p) {
            marker = "symlink:" + (FileOps.readLink(p) ?? "")
            try FileManager.default.removeItem(at: p)
        } else if FileOps.entryExists(p) {
            try FileOps.ensureDirectory(backupDir)
            let dst = backupDir.appendingPathComponent(item)
            if FileOps.entryExists(dst) { try FileManager.default.removeItem(at: dst) }
            try FileManager.default.moveItem(at: p, to: dst)
            marker = dst.path
        }
        try FileManager.default.createSymbolicLink(atPath: p.path, withDestinationPath: s.path)
        return marker
    }

    /// Undo of `link`: remove the symlink and put back whatever was there.
    public static func restore(item: String, folder: URL, marker: String?) throws {
        let p = folder.appendingPathComponent(item)
        guard FileOps.isSymlink(p) || !FileOps.entryExists(p) else {
            throw PDError.precondition("\(p.path) is no longer a link; not touching it")
        }
        if FileOps.isSymlink(p) { try FileManager.default.removeItem(at: p) }
        guard let marker else { return }
        if marker.hasPrefix("symlink:") {
            try FileManager.default.createSymbolicLink(atPath: p.path, withDestinationPath: String(marker.dropFirst("symlink:".count)))
        } else {
            try FileManager.default.moveItem(at: URL(fileURLWithPath: marker), to: p)
        }
    }

    /// Replace a symlink with a real copy of what it points at. Returns the old link target.
    public static func makeOwnCopy(item: String, folder: URL) throws -> String {
        let p = folder.appendingPathComponent(item)
        guard FileOps.isSymlink(p) else { throw PDError.precondition("\(item) isn't a link") }
        let target = FileOps.readLink(p) ?? ""
        let resolved = URL(fileURLWithPath: FileOps.realPath(p))
        let tmp = folder.appendingPathComponent(".\(item).pd-copy-\(Catalog.newID())")
        try FileManager.default.copyItem(at: resolved, to: tmp)
        try FileManager.default.removeItem(at: p)
        try FileManager.default.moveItem(at: tmp, to: p)
        return target
    }
}
