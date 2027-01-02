import Foundation

/// Stand-in for `claude` used by screenshots and the demo home. It edits `.claude.json` the way
/// `claude mcp add-json/remove -s user` does and never runs anything else.
public final class DemoClaude: ClaudeRunning, @unchecked Sendable {
    public let home: URL
    public init(home: URL) { self.home = home }

    public func version() -> String? { PluginCtl.demoCLIVersion }

    public func runPlugin(_ args: [String], target: ConfigTarget, timeout: TimeInterval, lockFD: Int32?, onSpawn: ((Int32) -> Void)?) throws -> ProcessResult {
        try DemoPluginCLI(home: home).run(args, target: target)
    }

    public func run(_ args: [String], target: ConfigTarget, allowCreate: Bool, timeout: TimeInterval) throws -> ProcessResult {
        let url: URL = {
            switch target {
            case .defaultProfile: return home.appendingPathComponent(".claude.json")
            case .dir(let u): return u.appendingPathComponent(".claude.json")
            }
        }()
        if !allowCreate && !FileOps.exists(url) { throw PDError.precondition("No .claude.json at \(url.path)") }
        var root = (try? JSONValue.parse(Data(contentsOf: url)))?.objectValue ?? [:]
        var servers = root["mcpServers"]?.objectValue ?? [:]
        func finish(_ status: Int32, _ err: String = "") throws -> ProcessResult {
            if status == 0 {
                root["mcpServers"] = .object(servers)
                try FileOps.atomicWrite(Data(JSONValue.object(root).canonicalString.utf8), to: url)
            }
            return ProcessResult(status: status, stdout: "", stderr: err, timedOut: false)
        }
        switch Array(args.prefix(2)) {
        case ["mcp", "add-json"] where args.count >= 4:
            if servers[args[2]] != nil { return try finish(1, "MCP server \(args[2]) already exists in user config") }
            guard var def = (try? JSONValue.parse(args[3]))?.objectValue else { return try finish(1, "Invalid JSON") }
            if def["type"] == nil, def["command"] != nil { def["type"] = "stdio" }
            if def["command"] == nil && def["url"] == nil { return try finish(1, "Invalid configuration") }
            servers[args[2]] = .object(def)
            return try finish(0)
        case ["mcp", "remove"] where args.count >= 3:
            guard servers[args[2]] != nil else { return try finish(1, "No MCP server found with name: \(args[2])") }
            servers[args[2]] = nil
            return try finish(0)
        default:
            return ProcessResult(status: 0, stdout: "", stderr: "", timedOut: false)
        }
    }
}

/// A made-up home folder with four profiles, for screenshots and for trying the app safely.
public enum DemoHome {
    public static func stdio(_ c: String, _ args: [String] = [], env: [String: String] = [:]) -> JSONValue {
        var o: [String: JSONValue] = ["type": "stdio", "command": .string(c)]
        if !args.isEmpty { o["args"] = .array(args.map { .string($0) }) }
        if !env.isEmpty { o["env"] = .object(env.mapValues { .string($0) }) }
        return .object(o)
    }

    public static func http(_ url: String, headers: [String: String] = [:]) -> JSONValue {
        var o: [String: JSONValue] = ["type": "http", "url": .string(url)]
        if !headers.isEmpty { o["headers"] = .object(headers.mapValues { .string($0) }) }
        return .object(o)
    }

    /// Builds the demo under `root` and returns an environment pointing at it.
    @discardableResult
    public static func build(root: URL, withCatalog: Bool = true) throws -> PDEnvironment {
        let fm = FileManager.default
        try? fm.removeItem(at: root)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var env = PDEnvironment(home: root, appSupport: root.appendingPathComponent("AppSupport"), claudePath: URL(fileURLWithPath: "/usr/bin/true"))
        env.codexSystemConfig = root.appendingPathComponent("etc/codex/config.toml")
        env.grokSystemConfig = root.appendingPathComponent("etc/grok/config.toml")
        try env.ensureAppDirs()

        let github = http("https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer ${GITHUB_TOKEN}"])
        let linear = http("https://mcp.linear.app/mcp")
        let fsys = stdio("npx", ["-y", "@modelcontextprotocol/server-filesystem", "~/Developer"])
        let playwright = stdio("npx", ["@playwright/mcp@latest"])
        let sentry = http("https://mcp.sentry.dev/mcp")
        let context7 = stdio("npx", ["-y", "@upstash/context7-mcp"], env: ["CONTEXT7_API_KEY": "${CONTEXT7_API_KEY}"])

        func account(_ email: String, _ org: String) -> JSONValue {
            ["emailAddress": .string(email), "displayName": "Alex", "organizationName": .string(org), "billingType": "stripe_subscription"]
        }
        func write(_ v: JSONValue, _ url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileOps.atomicWrite(Data(v.canonicalString.utf8), to: url)
        }

        // Default: ~/.claude.json + ~/.claude/
        try write(["mcpServers": ["github": github, "linear": linear, "filesystem": fsys, "playwright": playwright, "context7": context7],
                   "oauthAccount": account("alex@work.example", "Acme Inc"),
                   "claudeAiMcpEverConnected": ["Gmail", "Google Drive", "Slack"]], root.appendingPathComponent(".claude.json"))
        try write(["model": "opus", "permissions": ["allow": ["Bash(git status)"]]], root.appendingPathComponent(".claude/settings.json"))
        try write(["title": "Shared instructions"], root.appendingPathComponent(".claude/agents/reviewer.json"))
        try Data("# Shared memory\nPrefer small diffs.\n".utf8).write(to: root.appendingPathComponent(".claude/CLAUDE.md"))

        // Personal: same servers, GitHub edited outside the app.
        let personal = root.appendingPathComponent(".claude_personal")
        try write(["mcpServers": ["github": http("https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer ${GH_PERSONAL}"]),
                                  "linear": linear, "filesystem": fsys, "playwright": playwright, "context7": context7],
                   "oauthAccount": account("alex@personal.example", "Personal"),
                   "claudeAiMcpEverConnected": ["Gmail"]], personal.appendingPathComponent(".claude.json"))
        try fm.createSymbolicLink(at: personal.appendingPathComponent("CLAUDE.md"), withDestinationURL: root.appendingPathComponent(".claude/CLAUDE.md"))
        try write(["model": "sonnet"], personal.appendingPathComponent("settings.json"))

        // Client: missing two servers, has its own extra.
        let client = root.appendingPathComponent(".claude_client")
        try write(["mcpServers": ["github": github, "filesystem": fsys, "sentry": sentry],
                   "oauthAccount": account("alex@client.example", "Client Co"),
                   "mcpNeedsAuthNoticed": ["sentry"]], client.appendingPathComponent(".claude.json"))
        try write(["enabledPlugins": ["code-review@claude-plugins": true]], client.appendingPathComponent("settings.json"))
        try write(["version": 2, "plugins": ["code-review@claude-plugins": [["scope": "user", "version": "1.2.0",
                   "installPath": .string(client.appendingPathComponent("plugins/cache/code-review").path)]]]],
                  client.appendingPathComponent("plugins/installed_plugins.json"))
        try write(["claude-plugins": ["source": ["source": "github", "repo": "anthropics/claude-plugins"]]],
                  client.appendingPathComponent("plugins/known_marketplaces.json"))
        try write(["mcpServers": ["review-bot": stdio("node", ["server.js"])]], client.appendingPathComponent("plugins/cache/code-review/.mcp.json"))

        // API: never logged in, uses a key from settings.
        let api = root.appendingPathComponent(".claude_api")
        try write([:], api.appendingPathComponent(".claude.json"))
        try write(["env": ["ANTHROPIC_API_KEY": "sk-ant-demo-not-a-real-key-000000"]], api.appendingPathComponent("settings.json"))

        if withCatalog {
            var reg = Registry.load(env)
            let scan = MachineScan.run(env, registry: &reg, probes: demoProbes)
            var cat = Importer.propose(scan: scan).catalog
            if let gh = cat.serverID(named: "github") {
                cat.profiles["personal"]?.overrides = [Catalog.Override(serverId: gh, pointer: "/headers/Authorization", op: .set, value: "Bearer ${GH_PERSONAL}")]
            }
            try cat.save(env)
            var s = AppSettings(); s.firstRunDone = true; try s.save(env)
        }
        return env
    }

    /// No Keychain or process lookups.
    public static let demoProbes = Probes(keychainItemExists: { _, _ in true }, sessions: { [] })
}
