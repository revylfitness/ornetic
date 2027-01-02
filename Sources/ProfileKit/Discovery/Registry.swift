import Foundation

/// The app's list of known profiles. Slugs are assigned once and never change.
public struct Registry: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        /// nil = the tool's default account (`~/.claude.json` or `~/.codex`).
        public var path: String?
        public var slug: String
        public var displayName: String?
        public var colorIndex: Int
        public var hidden: Bool
        /// Registered by hand (outside the `~/.claude*` / `~/.codex*` scan patterns).
        public var manual: Bool
        /// Which app the account belongs to. Missing in older files, meaning Claude.
        public var tool: Identity.Tool

        public init(path: String?, slug: String, displayName: String? = nil, colorIndex: Int = 0, hidden: Bool = false, manual: Bool = false,
                    tool: Identity.Tool = .claude) {
            self.path = path; self.slug = slug; self.displayName = displayName; self.colorIndex = colorIndex; self.hidden = hidden; self.manual = manual
            self.tool = tool
        }

        enum CodingKeys: String, CodingKey { case path, slug, displayName, colorIndex, hidden, manual, tool }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decodeIfPresent(String.self, forKey: .path)
            slug = try c.decode(String.self, forKey: .slug)
            displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
            colorIndex = try c.decodeIfPresent(Int.self, forKey: .colorIndex) ?? 0
            hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
            manual = try c.decodeIfPresent(Bool.self, forKey: .manual) ?? false
            tool = try c.decodeIfPresent(Identity.Tool.self, forKey: .tool) ?? .claude
        }
    }

    public var version: Int = 1
    public var entries: [Entry] = []

    public init() {}

    public static func load(_ env: PDEnvironment) -> Registry {
        (try? FileOps.readJSON(Registry.self, from: env.registryFile)) ?? Registry()
    }

    /// The list read exactly, for a login. A missing, unreadable or unparseable file is an error here, never an
    /// empty list, and so is a list written in a form this build doesn't know.
    public static func loadStrict(_ env: PDEnvironment) throws -> Registry {
        let registry = try FileOps.readJSON(Registry.self, from: env.registryFile)
        guard registry.version == Registry().version else {
            throw PDError.refused("The list of accounts was written by another version of Ornetic.")
        }
        return registry
    }

    public func save(_ env: PDEnvironment) throws { try FileOps.writeJSON(self, to: env.registryFile) }

    /// The entry for a folder of one kind (nil path = that tool's default account).
    public func entry(forPath path: String?, tool: Identity.Tool = .claude) -> Entry? {
        entries.first { $0.path == path && $0.tool == tool }
    }

    public var slugs: Set<String> { Set(entries.map(\.slug)) }
}

/// Finds account folders on disk and merges them with the registry.
public enum ProfileScanner {
    /// Folders matching `~/.claude*` that look like profiles. Files never count.
    public static func candidateFolders(home: URL) -> [URL] {
        guard let names = HomeListing.shared.dotNames(home) else { return [] }
        var out: [URL] = []
        for n in names where n.hasPrefix(".claude") {
            let u = home.appendingPathComponent(n)
            guard FileOps.isDirectory(u), !FileOps.isSymlink(u) else { continue }
            let hasConfig = FileOps.exists(u.appendingPathComponent(".claude.json"))
            let hasSettings = FileOps.exists(u.appendingPathComponent("settings.json"))
            if n == ".claude" {
                // ~/.claude is the default identity's folder; it's a separate identity only
                // if something ran with CLAUDE_CONFIG_DIR=~/.claude (it then has its own .claude.json).
                if hasConfig { out.append(u) }
            } else if hasConfig || hasSettings {
                out.append(u)
            }
        }
        return out
    }

    /// Folders matching `~/.codex_<x>` / `~/.codex-<x>` that hold Codex's settings or login. Files never count.
    public static func codexCandidateFolders(home: URL) -> [URL] {
        guard let names = HomeListing.shared.dotNames(home) else { return [] }
        var out: [URL] = []
        for n in names where (n.hasPrefix(".codex_") || n.hasPrefix(".codex-")) && n.count > ".codex_".count {
            let u = home.appendingPathComponent(n)
            guard FileOps.isDirectory(u), !FileOps.isSymlink(u) else { continue }
            if looksLikeCodexHome(u) { out.append(u) }
        }
        return out
    }

    /// Folders matching `~/.grok_<x>` / `~/.grok-<x>` that hold Grok Build's files. Files never count.
    public static func grokCandidateFolders(home: URL) -> [URL] {
        guard let names = HomeListing.shared.dotNames(home) else { return [] }
        var out: [URL] = []
        for n in names where (n.hasPrefix(".grok_") || n.hasPrefix(".grok-")) && n.count > ".grok_".count {
            let u = home.appendingPathComponent(n)
            guard FileOps.isDirectory(u), !FileOps.isSymlink(u) else { continue }
            if looksLikeGrokHome(u) { out.append(u) }
        }
        return out
    }

    /// Whether a folder holds Codex's settings or its login file (existence only).
    public static func looksLikeCodexHome(_ u: URL) -> Bool {
        FileOps.exists(u.appendingPathComponent("config.toml")) || CodexLoginFile.exists(home: u)
    }

    /// Whether a folder holds Grok Build's settings, login file, plugins or identity marker (existence only).
    public static func looksLikeGrokHome(_ u: URL) -> Bool {
        FileOps.exists(u.appendingPathComponent("config.toml")) || CodexLoginFile.exists(home: u)
            || FileOps.isDirectory(u.appendingPathComponent("installed-plugins"))
            || FileOps.exists(u.appendingPathComponent("agent_id"))
    }

    /// Whether a folder holds Antigravity's global config (`mcp_config.json` or `config.json`).
    public static func looksLikeAntigravityHome(_ u: URL) -> Bool {
        FileOps.exists(u.appendingPathComponent("mcp_config.json"))
            || (FileOps.exists(u.appendingPathComponent("config.json")) && FileOps.isDirectory(u.appendingPathComponent("plugins")))
    }

    /// The unmistakable app a folder belongs to, or nil when its contents alone don't say.
    public static func detectedKind(ofFolder u: URL) -> Identity.Tool? {
        let base = u.lastPathComponent
        if base.hasPrefix(".claude") { return .claude }
        if base.hasPrefix(".codex") { return .codex }
        if base.hasPrefix(".grok") { return .grok }
        if FileOps.exists(u.appendingPathComponent(".claude.json")) || FileOps.exists(u.appendingPathComponent("settings.json")) {
            return .claude
        }
        if FileOps.isDirectory(u.appendingPathComponent("installed-plugins"))
            || FileOps.exists(u.appendingPathComponent("agent_id"))
            || FileOps.isDirectory(u.appendingPathComponent("build-desktop"))
            || FileOps.isDirectory(u.appendingPathComponent("marketplace-cache")) {
            return .grok
        }
        if FileOps.isDirectory(u.appendingPathComponent("skills/.system"))
            || FileOps.isDirectory(u.appendingPathComponent("packages/standalone"))
            || FileOps.exists(u.appendingPathComponent("cloud-config-bundle-cache.json")) {
            return .codex
        }
        if let keys = configRootKeys(u.appendingPathComponent("config.toml")) {
            let grokOnly: Set<String> = ["marketplace", "compat", "cli", "ui", "subagents", "memory_v2", "endpoints", "grok_com_config"]
            let codexOnly: Set<String> = ["model_provider", "model_providers", "cli_auth_credentials_store", "chatgpt_base_url", "openai_base_url", "projects"]
            if !keys.isDisjoint(with: grokOnly) { return .grok }
            if !keys.isDisjoint(with: codexOnly) { return .codex }
        }
        if looksLikeAntigravityHome(u) { return .antigravity }
        return nil
    }

    /// Which kind a folder the user picked is, from what's inside it. An ambiguous TOML/login-file folder keeps
    /// Codex compatibility unless the caller asked for Grok Build.
    public static func kind(ofFolder u: URL, fallback: Identity.Tool = .claude) -> Identity.Tool {
        if let detected = detectedKind(ofFolder: u) { return detected }
        if FileOps.exists(u.appendingPathComponent("config.toml")) || CodexLoginFile.exists(home: u) {
            return fallback == .grok ? .grok : .codex
        }
        return fallback
    }

    private static func configRootKeys(_ url: URL) -> Set<String>? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        let maxBytes = 1 << 20
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= maxBytes else { return nil }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > maxBytes { return nil }
        }
        guard let doc = try? TOMLDocument(data: data) else { return nil }
        return Set(doc.root.keys)
    }

    /// Discover identities and update the registry (assigning slugs to new ones). Returns visible + hidden identities.
    /// With `save` false the new slugs stay in `registry` and nothing is written (the watcher's check).
    public static func scan(_ env: PDEnvironment, registry: inout Registry, save: Bool = true) -> [Identity] {
        let home = env.home
        var changed = false
        var identities: [Identity] = []

        func add(path: String?, dir: URL, isDefault: Bool, tool: Identity.Tool) {
            var entry = registry.entry(forPath: path, tool: tool)
            if entry == nil {
                // "default" and "codex" belong to the two default accounts.
                let taken = isDefault ? registry.slugs : registry.slugs.union(Slug.reserved)
                let slug = Slug.unique(Slug.make(forFolder: dir, home: home, isDefault: isDefault, tool: tool), taken: taken)
                let e = Registry.Entry(path: path, slug: slug, colorIndex: registry.entries.count % 8, tool: tool)
                registry.entries.append(e)
                entry = e
                changed = true
            }
            guard let entry, !entry.hidden else { return }
            let name = entry.displayName ?? defaultDisplayName(dir: dir, home: home, isDefault: isDefault, tool: tool)
            identities.append(Identity(slug: entry.slug, dir: dir, isDefault: isDefault, displayName: name, colorIndex: entry.colorIndex, tool: tool))
        }

        add(path: nil, dir: env.defaultFolder, isDefault: true, tool: .claude)
        var seen = Set<String>()
        for f in candidateFolders(home: home) {
            seen.insert(f.path)
            add(path: f.path, dir: f, isDefault: false, tool: .claude)
        }
        if FileOps.isDirectory(env.defaultCodexHome) {
            add(path: nil, dir: env.defaultCodexHome, isDefault: true, tool: .codex)
        }
        var seenCodex = Set<String>()
        for f in codexCandidateFolders(home: home) {
            seenCodex.insert(f.path)
            add(path: f.path, dir: f, isDefault: false, tool: .codex)
        }
        if FileOps.isDirectory(env.defaultGrokHome) {
            add(path: nil, dir: env.defaultGrokHome, isDefault: true, tool: .grok)
        }
        var seenGrok = Set<String>()
        for f in grokCandidateFolders(home: home) {
            seenGrok.insert(f.path)
            add(path: f.path, dir: f, isDefault: false, tool: .grok)
        }
        if FileOps.isDirectory(env.defaultAntigravityHome) {
            add(path: nil, dir: env.defaultAntigravityHome, isDefault: true, tool: .antigravity)
        }
        var seenAntigravity = Set<String>()
        if FileOps.isDirectory(env.defaultAntigravityHome) {
            seenAntigravity.insert(env.defaultAntigravityHome.path)
        }
        for e in registry.entries where e.manual {
            let bucket: Set<String> = switch e.tool {
            case .claude: seen
            case .codex: seenCodex
            case .grok: seenGrok
            case .antigravity: seenAntigravity
            }
            guard let p = e.path, !bucket.contains(p) else { continue }
            let u = URL(fileURLWithPath: p)
            if FileOps.isDirectory(u) { add(path: p, dir: u, isDefault: false, tool: e.tool) }
        }
        if changed && save { try? registry.save(env) }
        return identities
    }

    public static func defaultDisplayName(dir: URL, home: URL, isDefault: Bool, tool: Identity.Tool = .claude) -> String {
        if isDefault {
            switch tool {
            case .claude: return "Default"
            case .codex: return "Codex"
            case .grok: return "Grok Build"
            case .antigravity: return "Antigravity"
            }
        }
        if tool == .claude, dir.standardizedFileURL.path == home.appendingPathComponent(".claude").standardizedFileURL.path { return "~/.claude (explicit)" }
        // ~/.claude_work or ~/.claude-work (~/.codex_work for Codex, ~/.grok_work for Grok Build) -> "work".
        if dir.deletingLastPathComponent().standardizedFileURL.path == home.standardizedFileURL.path {
            let n = dir.lastPathComponent
            let prefixes: [String] = switch tool {
            case .claude: [".claude_", ".claude-"]
            case .codex: [".codex_", ".codex-"]
            case .grok: [".grok_", ".grok-"]
            case .antigravity: [".antigravity_", ".antigravity-", ".gemini_", ".gemini-"]
            }
            for p in prefixes where n.hasPrefix(p) && n.count > p.count { return String(n.dropFirst(p.count)) }
        }
        return dir.tildePath(home: home)
    }
}

/// Groupings that decide which resources are shared. Claude accounts only: Codex homes share no folder files
/// or plugin settings with them.
public struct Groups: Sendable, Equatable {
    /// realpath(folder) → identity slugs (folder-level files are per group).
    public var folderGroups: [String: [String]]
    /// realpath(settings.json) → folder keys (plugin enablement is per group).
    public var settingsGroups: [String: [String]]

    public init(identities: [Identity]) {
        var fg: [String: [String]] = [:]
        var sg: [String: Set<String>] = [:]
        for i in identities where i.isClaude {
            fg[i.folderKey, default: []].append(i.slug)
            sg[i.settingsKey, default: []].insert(i.folderKey)
        }
        folderGroups = fg
        settingsGroups = sg.mapValues { $0.sorted() }
    }

    public func folderPeers(of i: Identity) -> [String] { folderGroups[i.folderKey] ?? [i.slug] }

    /// All identity slugs whose settings.json is the same file as `i`'s.
    public func settingsPeers(of i: Identity) -> [String] {
        let folders = settingsGroups[i.settingsKey] ?? [i.folderKey]
        return folders.flatMap { folderGroups[$0] ?? [] }.sorted()
    }
}

/// The home folder's `.claude*` and `.codex*` names, listed again only when the folder itself changes (an entry
/// added, removed or renamed). The watcher looks for new accounts every check, and listing a busy home each time was
/// most of what a check cost. What's inside each candidate is still looked at every time.
final class HomeListing: @unchecked Sendable {
    static let shared = HomeListing()
    private let lock = NSLock()
    private var cache: [String: (stamp: [Int64], names: [String])] = [:]

    /// Sorted, or nil when the home folder can't be read.
    func dotNames(_ home: URL) -> [String]? {
        let path = home.path
        guard let stamp = Self.stamp(path) else { return Self.list(path) }
        if let hit = lock.withLock({ cache[path] }), hit.stamp == stamp { return hit.names }
        guard let names = Self.list(path) else { return nil }
        lock.withLock {
            if cache.count > 64 { cache.removeAll() }
            cache[path] = (stamp, names)
        }
        return names
    }

    private static func list(_ path: String) -> [String]? {
        (try? FileManager.default.contentsOfDirectory(atPath: path))?
            .filter { $0.hasPrefix(".claude") || $0.hasPrefix(".codex") || $0.hasPrefix(".grok") }
            .sorted()
    }

    /// The folder's own times, size and link count (following a linked home), which change whenever an entry does.
    private static func stamp(_ path: String) -> [Int64]? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return [Int64(st.st_mtimespec.tv_sec), Int64(st.st_mtimespec.tv_nsec), Int64(st.st_ctimespec.tv_sec), Int64(st.st_ctimespec.tv_nsec),
                Int64(st.st_size), Int64(st.st_nlink), Int64(st.st_ino)]
    }
}
