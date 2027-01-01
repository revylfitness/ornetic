import Foundation

/// What Ornetic reads from an identity's `.claude.json`. Read-only, tolerant of unknown keys.
public struct ClaudeConfig: Sendable, Equatable {
    public enum Status: Sendable, Equatable { case ok, missing, unreadable(String) }

    public struct Account: Sendable, Equatable, Codable {
        public var email: String?
        public var displayName: String?
        public var organizationName: String?
        public var organizationUuid: String?
        public var accountUuid: String?
        public var billingType: String?
    }

    public var status: Status
    public var mcpServers: [String: JSONValue]
    public var account: Account?
    /// claude.ai connectors this identity has connected (cached by Claude Code).
    public var connectorsEverConnected: [String]
    /// Server names Claude Code has flagged as needing `/mcp` authentication.
    public var needsAuth: Set<String>
    /// Number of project-scoped MCP servers across projects (read-only).
    public var projectServerCount: Int
    /// File content hash (for change detection).
    public var fileHash: String?
    /// For a Codex home: what the app needs to know about each server beyond its compared form. Empty for Claude.
    public var codex: [String: CodexServerFacts] = [:]
    /// For a Grok Build home: per-server facts beyond the compared form. Empty for other tools.
    public var grok: [String: GrokServerFacts] = [:]
    /// For a Grok Build home: read-only view of `[compat.*]` inheritance flags. Nil for other tools.
    public var grokCompat: GrokCompat? = nil

    public static let missing = ClaudeConfig(status: .missing, mcpServers: [:], account: nil, connectorsEverConnected: [], needsAuth: [], projectServerCount: 0, fileHash: nil)

    public static func read(_ url: URL) -> ClaudeConfig {
        guard FileOps.exists(url) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return unreadable("Can't read file") }
        guard let root = try? JSONValue.parse(data), let obj = root.objectValue else { return unreadable("Not valid JSON") }
        var servers: [String: JSONValue] = [:]
        if let m = obj["mcpServers"]?.objectValue { servers = m }
        var account: Account?
        if let oa = obj["oauthAccount"]?.objectValue, !oa.isEmpty {
            account = Account(
                email: oa["emailAddress"]?.stringValue, displayName: oa["displayName"]?.stringValue,
                organizationName: oa["organizationName"]?.stringValue, organizationUuid: oa["organizationUuid"]?.stringValue,
                accountUuid: oa["accountUuid"]?.stringValue, billingType: oa["billingType"]?.stringValue)
        }
        let connectors = (obj["claudeAiMcpEverConnected"]?.arrayValue ?? []).compactMap(\.stringValue)
        let needsAuth = Set((obj["mcpNeedsAuthNoticed"]?.arrayValue ?? []).compactMap(\.stringValue))
        var projectCount = 0
        if let projects = obj["projects"]?.objectValue {
            for (_, p) in projects { projectCount += p["mcpServers"]?.objectValue?.count ?? 0 }
        }
        return ClaudeConfig(status: .ok, mcpServers: servers, account: account, connectorsEverConnected: connectors,
                            needsAuth: needsAuth, projectServerCount: projectCount, fileHash: Hashing.sha256Hex(data))
    }

    static func unreadable(_ why: String) -> ClaudeConfig {
        var c = ClaudeConfig.missing
        c.status = .unreadable(why)
        return c
    }
}

/// What a Codex server is, beyond its compared (Claude) form. Never holds a value.
public struct CodexServerFacts: Sendable, Equatable {
    /// The ChatGPT app's own server (`node_repl`): never compared, offered, removed or turned on for all.
    public var chatGPTApp: Bool = false
    /// `enabled = false`: still counts as present ("Turned off in Codex").
    public var enabled: Bool = true
    /// `${NAME}` references Codex sends as written instead of filling in. Names only.
    public var literalVariables: [String] = []
    /// Why Claude can't use this server as Codex has it (untranslatable, or a form Ornetic can't change).
    public var unsupported: String?
    public init(chatGPTApp: Bool = false, enabled: Bool = true, literalVariables: [String] = [], unsupported: String? = nil) {
        self.chatGPTApp = chatGPTApp; self.enabled = enabled; self.literalVariables = literalVariables; self.unsupported = unsupported
    }
}

extension ClaudeConfig {
    /// Why Ornetic leaves this server alone (Codex or Grok Build): ChatGPT-app server, unsupported option,
    /// unsafe TOML span, or literal `${NAME}` on Codex. Never compared, written or offered.
    public func leftAlone(_ name: String) -> String? {
        if let f = codex[name] {
            if f.chatGPTApp { return CodexWords.chatGPTAppServer }
            if let why = f.unsupported { return why }
            if !f.literalVariables.isEmpty { return CodexWords.sentAsWritten(f.literalVariables) }
        }
        if let g = grok[name], let why = g.unsupported { return why }
        return nil
    }

    /// Whether this server can join the shared list from here. Always true for Claude.
    public func canJoinList(_ name: String) -> Bool {
        if let f = codex[name] { return !f.chatGPTApp && f.unsupported == nil }
        if let g = grok[name] { return g.unsupported == nil }
        return true
    }
}

/// What Ornetic reads from a folder's `settings.json`. Values other than plugin
/// fields and permission rule names are never kept.
public struct SettingsInfo: Sendable, Equatable {
    public var exists: Bool
    public var parseError: Bool
    public var keys: [String]
    public var enabledPlugins: [String: Bool]
    public var marketplaces: [String]
    public var permissionRules: [String]
    /// API key configured via settings (env.ANTHROPIC_API_KEY or apiKeyHelper) — presence only.
    public var usesAPIKey: Bool
    /// Has `forceLoginMethod`/org restrictions (managed by an org).
    public var orgManaged: Bool
    /// env.ANTHROPIC_BASE_URL is set (a gateway or proxy).
    public var customBaseURL: Bool = false

    public static let none = SettingsInfo(exists: false, parseError: false, keys: [], enabledPlugins: [:], marketplaces: [], permissionRules: [], usesAPIKey: false, orgManaged: false)

    public static func read(_ url: URL) -> SettingsInfo {
        guard FileOps.exists(url) else { return .none }
        guard let data = try? Data(contentsOf: url), let obj = (try? JSONValue.parse(data))?.objectValue else {
            var s = SettingsInfo.none; s.exists = true; s.parseError = true; return s
        }
        var plugins: [String: Bool] = [:]
        for (k, v) in obj["enabledPlugins"]?.objectValue ?? [:] { plugins[k] = v.boolValue ?? false }
        let markets = (obj["extraKnownMarketplaces"]?.objectValue ?? [:]).keys.sorted()
        var rules: [String] = []
        if let p = obj["permissions"]?.objectValue {
            for key in ["allow", "deny", "ask"] { rules += (p[key]?.arrayValue ?? []).compactMap(\.stringValue) }
        }
        let env = obj["env"]?.objectValue ?? [:]
        let usesAPIKey = env["ANTHROPIC_API_KEY"] != nil || obj["apiKeyHelper"] != nil || env["ANTHROPIC_AUTH_TOKEN"] != nil
        let orgManaged = obj["forceLoginMethod"] != nil || obj["forceLoginOrgUUID"] != nil
        var info = SettingsInfo(exists: true, parseError: false, keys: obj.keys.sorted(), enabledPlugins: plugins, marketplaces: markets,
                                permissionRules: rules, usesAPIKey: usesAPIKey, orgManaged: orgManaged)
        info.customBaseURL = env["ANTHROPIC_BASE_URL"] != nil
        return info
    }
}

/// Plugins as reported by `claude plugin list --json` and `marketplace list --json`.
public struct PluginInfo: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var version: String?
    public var scope: String?
    public var enabled: Bool
    public var mcpServers: [String: JSONValue]
    public var plugin: String { String(id.split(separator: "@").first ?? Substring(id)) }
    public var marketplace: String? { id.contains("@") ? String(id.split(separator: "@").last!) : nil }

    public static func parseList(_ json: String) throws -> [PluginInfo] {
        guard let arr = try JSONValue.parse(json).arrayValue else { throw PDError.invalidJSON("plugin list is not an array") }
        return arr.compactMap { v in
            guard let o = v.objectValue, let id = o["id"]?.stringValue else { return nil }
            return PluginInfo(id: id, version: o["version"]?.stringValue, scope: o["scope"]?.stringValue,
                              enabled: o["enabled"]?.boolValue ?? false, mcpServers: o["mcpServers"]?.objectValue ?? [:])
        }
    }
}

public struct MarketplaceInfo: Sendable, Equatable, Codable, Identifiable {
    public var name: String
    public var source: String?
    public var repo: String?
    public var url: String?
    public var path: String?
    public var id: String { name }

    /// The argument to `claude plugin marketplace add`.
    public var addArgument: String? { repo ?? url ?? path }

    public static func parseList(_ json: String) throws -> [MarketplaceInfo] {
        guard let arr = try JSONValue.parse(json).arrayValue else { throw PDError.invalidJSON("marketplace list is not an array") }
        return arr.compactMap { v in
            guard let o = v.objectValue, let n = o["name"]?.stringValue else { return nil }
            return MarketplaceInfo(name: n, source: o["source"]?.stringValue, repo: o["repo"]?.stringValue,
                                   url: o["url"]?.stringValue, path: o["path"]?.stringValue)
        }
    }
}

/// A server provided by an enabled plugin, as Claude Code names it.
public struct PluginServer: Sendable, Equatable, Hashable {
    public var plugin: String
    public var server: String
    public var definition: JSONValue
    public var namespacedName: String { "plugin:\(plugin):\(server)" }
}
