import Foundation

/// Copies of Claude Code files taken before the app changes anything.
public enum BackupStore {
    public struct Manifest: Codable, Sendable {
        public struct Item: Codable, Sendable {
            public var original: String
            public var copy: String?
            public var sha256: String?
            public var symlinkTo: String?
        }
        public var createdAt: Date
        public var reason: String
        public var items: [Item]
    }

    /// Backs up one identity's server config file (its real target, if symlinked) for a plan.
    @discardableResult
    public static func backupConfig(_ env: PDEnvironment, identity: Identity, planId: String) throws -> URL {
        let src = URL(fileURLWithPath: FileOps.realPath(identity.configFile(home: env.home)))
        let suffix = identity.isClaude ? ".claude.json" : ".\(identity.tool.configFileName)"
        let dst = env.backupsDir.appendingPathComponent(planId).appendingPathComponent("\(identity.slug)\(suffix)")
        if FileOps.exists(dst) { return dst }
        try FileOps.ensureDirectory(dst.deletingLastPathComponent())
        try FileOps.copySecure(src, to: dst)
        return dst
    }

    public static func initialSnapshotExists(_ env: PDEnvironment) -> URL? {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: env.backupsDir.path)) ?? []
        return items.sorted().first { $0.hasPrefix("initial-") }.map { env.backupsDir.appendingPathComponent($0) }
    }

    /// Full snapshot of every identity's `.claude.json`, `settings.json` and link layout, once,
    /// before the first real write (§4).
    @discardableResult
    public static func ensureInitialSnapshot(_ env: PDEnvironment, identities: [Identity]) throws -> URL {
        if let existing = initialSnapshotExists(env) { return existing }
        let root = env.backupsDir.appendingPathComponent("initial-\(Clock.stamp())")
        try FileOps.ensureDirectory(root)
        var items: [Manifest.Item] = []
        var doneFolders = Set<String>()
        // A Codex or Grok Build account's config.toml gets its own first-write copy (`first-<slug>-…`); AGENTS.md is kept here.
        for i in identities where i.isCodex || i.isGrok {
            let p = i.dir.appendingPathComponent(CodexSkills.instructions)
            guard FileOps.entryExists(p) else { continue }
            if FileOps.isSymlink(p) {
                items.append(.init(original: p.path, copy: nil, sha256: nil, symlinkTo: FileOps.readLink(p)))
            } else if !FileOps.isDirectory(p) {
                let dir = root.appendingPathComponent(i.slug)
                try FileOps.ensureDirectory(dir)
                let copy = dir.appendingPathComponent(CodexSkills.instructions)
                try FileOps.copySecure(p, to: copy)
                items.append(.init(original: p.path, copy: copy.path, sha256: Hashing.fileSHA256(copy), symlinkTo: nil))
            }
        }
        for i in identities where i.isAntigravity {
            let cfg = i.configFile(home: env.home)
            guard FileOps.exists(cfg) else { continue }
            let dir = root.appendingPathComponent(i.slug)
            try FileOps.ensureDirectory(dir)
            let copy = dir.appendingPathComponent("mcp_config.json")
            try FileOps.copySecure(URL(fileURLWithPath: FileOps.realPath(cfg)), to: copy)
            items.append(.init(original: cfg.path, copy: copy.path, sha256: Hashing.fileSHA256(copy),
                               symlinkTo: FileOps.isSymlink(cfg) ? FileOps.readLink(cfg) : nil))
        }
        for i in identities where i.isClaude {
            let dir = root.appendingPathComponent(i.slug)
            try FileOps.ensureDirectory(dir)
            let cfg = i.configFile(home: env.home)
            if FileOps.exists(cfg) {
                let copy = dir.appendingPathComponent(".claude.json")
                try FileOps.copySecure(URL(fileURLWithPath: FileOps.realPath(cfg)), to: copy)
                items.append(.init(original: cfg.path, copy: copy.path, sha256: Hashing.fileSHA256(copy),
                                   symlinkTo: FileOps.isSymlink(cfg) ? FileOps.readLink(cfg) : nil))
            }
            guard doneFolders.insert(i.folderKey).inserted else { continue }
            for item in LinkItem.all {
                let p = i.dir.appendingPathComponent(item.name)
                guard FileOps.entryExists(p) else { continue }
                if FileOps.isSymlink(p) {
                    items.append(.init(original: p.path, copy: nil, sha256: nil, symlinkTo: FileOps.readLink(p)))
                } else if !FileOps.isDirectory(p) {
                    let copy = dir.appendingPathComponent(item.name)
                    try FileOps.copySecure(p, to: copy)
                    items.append(.init(original: p.path, copy: copy.path, sha256: Hashing.fileSHA256(copy), symlinkTo: nil))
                } else {
                    items.append(.init(original: p.path, copy: nil, sha256: FileOps.treeHash(p), symlinkTo: nil))
                }
            }
        }
        let manifest = Manifest(createdAt: Date(), reason: "Snapshot before Ornetic's first change", items: items)
        try FileOps.writeJSON(manifest, to: root.appendingPathComponent("manifest.json"))
        return root
    }

    /// Backups older than `days`, excluding the initial snapshot and each Codex account's first-write copy
    /// (both kept until the user deletes them).
    public static func expired(_ env: PDEnvironment, days: Int = 30) -> [URL] {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let items = (try? FileManager.default.contentsOfDirectory(at: env.backupsDir, includingPropertiesForKeys: nil)) ?? []
        return items.filter {
            let n = $0.lastPathComponent
            return !n.hasPrefix("initial-") && !n.hasPrefix("first-") && (FileOps.modificationDate($0) ?? Date()) < cutoff
        }
    }

    /// The copy of a Codex account's `config.toml` taken before Ornetic first changed it, if there is one.
    public static func firstWriteBackup(_ env: PDEnvironment, slug: String) -> URL? {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: env.backupsDir.path)) ?? []
        // `first-<slug>-yyyyMMdd-HHmmss`, so slug `a` never matches `a-b`'s copy.
        let prefix = "first-\(slug)-"
        return items.sorted().first { n in
            guard n.hasPrefix(prefix) else { return false }
            let stamp = n.dropFirst(prefix.count)
            return stamp.count == 15 && stamp.enumerated().allSatisfy { i, c in i == 8 ? c == "-" : c.isASCII && c.isNumber }
        }.map { env.backupsDir.appendingPathComponent($0) }
    }
}
