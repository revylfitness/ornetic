import Foundation

/// One account: a Claude Code identity (`.claude.json` plus a folder), a Codex home (`config.toml` plus a folder),
/// a Grok Build home (`config.toml` plus a folder), or an Antigravity config (`mcp_config.json` plus `~/.gemini/config`).
/// The default Claude identity is "CLAUDE_CONFIG_DIR unset": `~/.claude.json` + `~/.claude/`.
/// The default Codex home is "CODEX_HOME unset": `~/.codex`.
/// The default Grok Build home is "GROK_HOME unset": `~/.grok`.
/// The default Antigravity config is `~/.gemini/config`.
public struct Identity: Hashable, Sendable, Identifiable, Codable {
    /// Which app an account belongs to. It always comes from the registry, never from the slug.
    public enum Tool: String, Codable, Sendable, Hashable, CaseIterable {
        case claude, codex, grok, antigravity
        /// "Claude", "Codex", "Grok Build" or "Antigravity", for sentences.
        public var appName: String {
            switch self {
            case .claude: "Claude"
            case .codex: "Codex"
            case .grok: "Grok Build"
            case .antigravity: "Antigravity"
            }
        }
        /// The file name holding this app's user MCP servers.
        public var configFileName: String {
            switch self {
            case .claude: ".claude.json"
            case .codex: "config.toml"
            case .grok: "config.toml"
            case .antigravity: "mcp_config.json"
            }
        }
    }

    public var slug: String
    /// The folder (`CLAUDE_CONFIG_DIR` or `CODEX_HOME`). For the default Claude identity, `~/.claude`.
    public var dir: URL
    /// The tool's default account (no environment variable set).
    public var isDefault: Bool
    public var displayName: String
    public var colorIndex: Int
    public var tool: Tool

    public var id: String { slug }
    public var isClaude: Bool { tool == .claude }
    public var isCodex: Bool { tool == .codex }
    public var isGrok: Bool { tool == .grok }
    public var isAntigravity: Bool { tool == .antigravity }
    /// The default Claude identity (`~/.claude.json`).
    public var isClaudeDefault: Bool { isDefault && tool == .claude }

    public init(slug: String, dir: URL, isDefault: Bool, displayName: String, colorIndex: Int = 0, tool: Tool = .claude) {
        self.slug = slug
        self.dir = dir.standardizedFileURL
        self.isDefault = isDefault
        self.displayName = displayName
        self.colorIndex = colorIndex
        self.tool = tool
    }

    enum CodingKeys: String, CodingKey { case slug, dir, isDefault, displayName, colorIndex, tool }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slug = try c.decode(String.self, forKey: .slug)
        dir = try c.decode(URL.self, forKey: .dir)
        isDefault = try c.decode(Bool.self, forKey: .isDefault)
        displayName = try c.decode(String.self, forKey: .displayName)
        colorIndex = try c.decodeIfPresent(Int.self, forKey: .colorIndex) ?? 0
        tool = try c.decodeIfPresent(Tool.self, forKey: .tool) ?? .claude
    }

    /// The file holding this account's servers: `.claude.json`, Codex/Grok's `config.toml`, or Antigravity's `mcp_config.json`.
    public func configFile(home: URL) -> URL {
        switch tool {
        case .claude: isDefault ? home.appendingPathComponent(".claude.json") : dir.appendingPathComponent(".claude.json")
        case .codex, .grok: dir.appendingPathComponent("config.toml")
        case .antigravity: dir.appendingPathComponent("mcp_config.json")
        }
    }

    /// Value for `CLAUDE_CONFIG_DIR`, or nil meaning "unset" (always nil for other tools).
    public var configDirEnv: String? { tool == .claude && !isDefault ? dir.path : nil }

    /// Value for `CODEX_HOME`, or nil meaning "unset" (always nil for other tools).
    public var codexHomeEnv: String? { tool == .codex && !isDefault ? dir.path : nil }

    /// Value for `GROK_HOME`, or nil meaning "unset" (always nil for other tools).
    public var grokHomeEnv: String? { tool == .grok && !isDefault ? dir.path : nil }

    /// The Keychain service the tool keeps this account's login under. Grok Build keeps none in Keychain.
    public var keychainService: String {
        switch tool {
        case .claude:
            isDefault ? "Claude Code-credentials" : "Claude Code-credentials-" + String(Hashing.sha256Hex(dir.path).prefix(8))
        case .codex: "Codex Auth"
        case .grok: ""
        case .antigravity: "Antigravity Safe Storage"
        }
    }

    /// The Keychain account, when the service alone doesn't pick the item (Codex: `cli|` + the first 16 hex
    /// digits of the sha256 of the home's real path). Only ever used to check that the item exists.
    public var keychainAccount: String? {
        switch tool {
        case .claude, .grok, .antigravity: nil
        case .codex: "cli|" + String(Hashing.sha256Hex(FileOps.realPath(dir)).prefix(16))
        }
    }

    /// Folder group key: identities whose folder resolves to the same place share folder-level files.
    public var folderKey: String { FileOps.realPath(dir) }

    /// Settings group key: folders whose settings.json resolves to the same file share plugin enablement.
    public var settingsKey: String {
        let s = dir.appendingPathComponent("settings.json")
        return FileOps.entryExists(s) ? FileOps.realPath(s) : FileOps.realPath(dir) + "/settings.json"
    }
}

public enum Slug {
    /// Slugs no other folder may take: the default Claude identity, the default Codex home (`codex` / `codex-default`),
    /// the default Grok Build home (`grok` / `grok-default`), and the default Antigravity home (`antigravity` / `agy-default`).
    public static let reserved: Set<String> = ["default", "codex", "codex-default", "grok", "grok-default", "antigravity", "agy-default"]

    /// Slug for an account folder. Claude: default → "default", explicit ~/.claude → "claude-explicit".
    /// Codex: default → "codex", `~/.codex_work` → "codex-work".
    /// Grok Build: default → "grok", `~/.grok_work` → "grok-work".
    /// Antigravity: default → "antigravity", custom folder → "antigravity-<name>".
    public static func make(forFolder dir: URL, home: URL, isDefault: Bool, tool: Identity.Tool = .claude) -> String {
        switch tool {
        case .claude:
            if isDefault { return "default" }
            if dir.standardizedFileURL.path == home.appendingPathComponent(".claude").standardizedFileURL.path { return "claude-explicit" }
            return sanitize(stripped(dir.lastPathComponent, prefixes: [".claude_", ".claude-"]))
        case .codex:
            if isDefault { return "codex" }
            let base = sanitize(stripped(dir.lastPathComponent, prefixes: [".codex_", ".codex-"]))
            return base.hasPrefix("codex-") ? base : "codex-" + base
        case .grok:
            if isDefault { return "grok" }
            let base = sanitize(stripped(dir.lastPathComponent, prefixes: [".grok_", ".grok-"]))
            return base.hasPrefix("grok-") ? base : "grok-" + base
        case .antigravity:
            if isDefault { return "antigravity" }
            let base = sanitize(stripped(dir.lastPathComponent, prefixes: [".antigravity_", ".antigravity-", ".gemini_", ".gemini-"]))
            return base.hasPrefix("antigravity-") ? base : "antigravity-" + base
        }
    }

    static func stripped(_ name: String, prefixes: [String]) -> String {
        for p in prefixes where name.hasPrefix(p) { return String(name.dropFirst(p.count)) }
        return name.hasPrefix(".") ? String(name.dropFirst()) : name
    }

    public static func sanitize(_ s: String) -> String {
        let lowered = s.lowercased().replacingOccurrences(of: "_", with: "-")
        var out = ""
        for ch in lowered.unicodeScalars {
            if CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-").contains(ch) { out.unicodeScalars.append(ch) }
            else if ch == " " || ch == "." { out += "-" }
        }
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return out.isEmpty ? "profile" : out
    }

    public static func unique(_ base: String, taken: Set<String>) -> String {
        if !taken.contains(base) { return base }
        var i = 2
        while taken.contains("\(base)-\(i)") { i += 1 }
        return "\(base)-\(i)"
    }
}
