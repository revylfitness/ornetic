import Foundation

/// Made-up homes for every situation the main screen can be in. Used by the presenter tests, the off-screen
/// UI test, snapshots and `pdctl status --demo`. Everything lives under the given temporary root.
public enum DemoScenario: String, CaseIterable, Sendable {
    case allSame, realClone, firstRun, removedOutside, editedOutside, invalid, onlyOnOne, missingKey, failedChange, openSessions, hiddenAccount, thirtyServers
    /// The four Claude accounts plus the default Codex home (`DemoCodex`), added the way the app adds it at launch.
    case codex
    /// The four Claude accounts plus the default Grok Build home (`DemoGrok`), added the way the app adds it at launch.
    case grok

    public struct World: Sendable {
        public var env: PDEnvironment
        public var secrets: [String: String]
        public var probes: Probes
        public var runner: ClaudeRunning { DemoClaude(home: env.home) }
    }

    typealias S = DemoHome

    static let github = S.http("https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer ${GITHUB_TOKEN}"])
    static let linear = S.http("https://mcp.linear.app/mcp")
    static let filesystem = S.stdio("npx", ["-y", "@modelcontextprotocol/server-filesystem", "~/Developer"])
    static let context7 = S.stdio("npx", ["-y", "@upstash/context7-mcp"], env: ["CONTEXT7_API_KEY": "${CONTEXT7_API_KEY}"])
    static var four: [String: JSONValue] { ["github": github, "linear": linear, "filesystem": filesystem, "context7": context7] }
    static let keys = ["GITHUB_TOKEN": "demo", "CONTEXT7_API_KEY": "demo"]

    struct Account {
        var folder: String? // nil = default (~/.claude.json)
        var email: String?
        var servers: [String: JSONValue]
        var loggedIn = true
        var apiKey = false
    }

    public static func build(_ s: DemoScenario, root: URL) throws -> World {
        let fm = FileManager.default
        try? fm.removeItem(at: root)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var env = PDEnvironment(home: root, appSupport: root.appendingPathComponent("AppSupport"), claudePath: URL(fileURLWithPath: "/usr/bin/true"))
        env.codexSystemConfig = root.appendingPathComponent("etc/codex/config.toml")
        env.grokSystemConfig = root.appendingPathComponent("etc/grok/config.toml")
        try env.ensureAppDirs()

        var accounts: [Account] = [
            Account(folder: nil, email: "alex@work.example", servers: four),
            Account(folder: "work", email: "alex@client.example", servers: four),
            Account(folder: "personal", email: "alex@home.example", servers: four),
            Account(folder: "api", email: nil, servers: four, loggedIn: false, apiKey: true),
        ]
        var secrets = keys
        var sessions: [ClaudeSession] = []
        var withList = true
        var tracked = true

        switch s {
        case .realClone:
            let names = ["context7", "github", "linear", "filesystem", "playwright", "sentry", "supabase", "stripe", "vercel", "figma",
                         "notion", "slack", "posthog", "cloudflare", "browserbase", "exa", "firecrawl", "zoo-mcp"]
            var all: [String: JSONValue] = [:]
            for n in names { all[n] = n == "github" ? github : (n == "context7" ? context7 : S.http("https://mcp.\(n).example/mcp")) }
            var noZoo = all; noZoo["zoo-mcp"] = nil
            accounts = [
                Account(folder: nil, email: "alex@work.example", servers: noZoo),
                Account(folder: "2", email: "alex@client.example", servers: all),
                Account(folder: "2_api", email: nil, servers: all, loggedIn: false),
                Account(folder: "3", email: "alex@home.example", servers: all),
                Account(folder: "api", email: nil, servers: all, apiKey: true),
                Account(folder: "personal_home", email: nil, servers: all, loggedIn: false),
            ]
            tracked = false
        case .firstRun:
            accounts[1].servers["sentry"] = S.http("https://mcp.sentry.dev/mcp")
            accounts[2].servers["linear"] = nil
            withList = false
        case .openSessions:
            sessions = [ClaudeSession(pid: 4101, configDir: nil, bundleID: "com.apple.Terminal", cwd: root.path),
                        ClaudeSession(pid: 4102, configDir: root.appendingPathComponent(".claude_work").path, bundleID: "com.apple.Terminal", cwd: root.path)]
        case .missingKey:
            secrets["CONTEXT7_API_KEY"] = nil
        case .thirtyServers:
            for i in 1...26 { for k in accounts.indices { accounts[k].servers[String(format: "tool-%02d", i)] = S.stdio("tool\(i)") } }
        case .codex:
            // The ChatGPT app is installed; a Codex session runs in a home the UI test makes later (so removing it is
            // refused); and one shared server needs a key whose name is a word the app itself never uses.
            let app = root.appendingPathComponent("Apps/ChatGPT.app")
            try fm.createDirectory(at: app, withIntermediateDirectories: true)
            env.chatGPTApp = app
            sessions = [ClaudeSession(pid: 4201, configDir: nil, bundleID: "com.apple.Terminal", cwd: root.path, tool: .codex,
                                      codexHome: root.appendingPathComponent(".codex_uitest").path)]
            for k in accounts.indices { accounts[k].servers["search"] = S.stdio("npx", ["-y", "@demo/search-mcp"], env: ["SOURCE": "${SOURCE}"]) }
            secrets["SOURCE"] = "demo"
        case .grok:
            let app = root.appendingPathComponent("Apps/Grok Build.app")
            try fm.createDirectory(at: app, withIntermediateDirectories: true)
            env.grokApp = app
            sessions = [ClaudeSession(pid: 4301, configDir: nil, bundleID: "com.apple.Terminal", cwd: root.path, tool: .grok,
                                      grokHome: root.appendingPathComponent(".grok_uitest").path)]
            for k in accounts.indices { accounts[k].servers["search"] = S.stdio("npx", ["-y", "@demo/search-mcp"], env: ["SEARCH_TOKEN": "${SEARCH_TOKEN}"]) }
            secrets["SEARCH_TOKEN"] = "demo"
        default: break
        }

        for a in accounts { try write(a, root: root) }
        try writeSharedFiles(root, folders: accounts.compactMap(\.folder))
        if s == .hiddenAccount { try writeJSON([:], root.appendingPathComponent(".claude/.claude.json")) }
        let loggedOut = Set(accounts.filter { !$0.loggedIn }.map { a -> String in
            "Claude Code-credentials-" + String(Hashing.sha256Hex(root.appendingPathComponent(".claude_\(a.folder ?? "")").path).prefix(8))
        })
        let fixedSessions = sessions
        let probes = Probes(keychainItemExists: { s, _ in !loggedOut.contains(s) }, sessions: { fixedSessions })
        let world = World(env: env, secrets: secrets, probes: probes)
        guard withList else { return world }

        // Every account uses one list, as if "Use all on every account" had been chosen.
        var reg = Registry.load(env)
        let scan = MachineScan.run(env, registry: &reg, probes: probes)
        let imp = Deck.simpleImport(scan: scan, settings: AppSettings())
        if tracked {
            let report = PlanBuilder.driftReport(env: env, scan: scan, catalog: imp.catalog, canonicalizer: nil)
            var plan = Deck.changePlan(scan: scan, old: nil, new: report, title: "Use all on every account")
            PlanExecutor(env: env, runner: world.runner, identities: scan.identities).apply(&plan, newCatalog: imp.catalog)
        } else {
            try imp.catalog.save(env)
        }
        let after = { () -> MachineScan in var r = Registry.load(env); return MachineScan.run(env, registry: &r, probes: probes) }

        switch s {
        case .removedOutside:
            try setServers(root, "work") { $0["linear"] = nil }
        case .editedOutside:
            try setServers(root, "personal") { $0["context7"] = S.stdio("npx", ["-y", "@upstash/context7-mcp@beta"]) }
        case .onlyOnOne:
            try setServers(root, "work") { $0["foo"] = S.stdio("foo-mcp") }
        case .invalid:
            var c = Catalog.load(env)!
            Deck.addServer(name: "broken", def: .object(["type": "stdio"]), catalog: &c)
            try c.save(env)
        case .failedChange:
            var c = Catalog.load(env)!
            let old = PlanBuilder.driftReport(env: env, scan: after(), catalog: c, canonicalizer: nil)
            Deck.addServer(name: "sentry", def: S.http("https://mcp.sentry.dev/mcp"), catalog: &c)
            let new = PlanBuilder.driftReport(env: env, scan: after(), catalog: c, canonicalizer: nil)
            var plan = Deck.changePlan(scan: after(), old: old, new: new, title: "Add sentry")
            let failing = FailingClaude(home: root, failDirs: ["work", "personal"])
            PlanExecutor(env: env, runner: failing, identities: after().identities).apply(&plan, newCatalog: c)
        case .codex:
            // As at first launch: Codex is added once, and nothing is written to its file.
            try DemoCodex.write(root: root)
            try DemoCodex.writeSkills(root: root)
            let scan = after()
            let c = Catalog.load(env)!
            let report = { (cat: Catalog) in PlanBuilder.driftReport(env: env, scan: scan, catalog: cat, canonicalizer: nil) }
            if let new = Deck.adoptCodex("codex", scan: scan, catalog: c, report: report) {
                var plan = Deck.changePlan(scan: scan, old: report(c), new: report(new), title: "Add Codex")
                PlanExecutor(env: env, runner: world.runner, identities: scan.identities).apply(&plan, newCatalog: new)
            }
            var settings = AppSettings.load(env)
            settings.codexAdded = true
            try settings.save(env)
        case .grok:
            try DemoGrok.write(root: root)
            try DemoGrok.writeSkillsAndAgents(root: root)
            let scan = after()
            let c = Catalog.load(env)!
            let report = { (cat: Catalog) in PlanBuilder.driftReport(env: env, scan: scan, catalog: cat, canonicalizer: nil) }
            if let new = Deck.adoptGrok("grok", scan: scan, catalog: c, report: report) {
                var plan = Deck.changePlan(scan: scan, old: report(c), new: report(new), title: "Add Grok Build")
                PlanExecutor(env: env, runner: world.runner, identities: scan.identities).apply(&plan, newCatalog: new)
            }
            var settings = AppSettings.load(env)
            settings.grokAdded = true
            try settings.save(env)
        default: break
        }
        return world
    }

    /// Shared settings, instructions, skills, agents and commands in ~/.claude, linked into every other account,
    /// except that the API account keeps the settings holding its key and "personal" has its own settings.
    static func writeSharedFiles(_ root: URL, folders: [String]) throws {
        let fm = FileManager.default
        let src = root.appendingPathComponent(".claude")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try writeJSON(["model": "opus", "permissions": ["allow": ["Bash(git status)", "Bash(swift test)"]], "includeCoAuthoredBy": true],
                      src.appendingPathComponent("settings.json"))
        try Data("# How we work\n\n- Keep changes small and focused.\n- Explain trade-offs before large edits.\n- Run the tests before calling something done.\n".utf8)
            .write(to: src.appendingPathComponent("CLAUDE.md"))
        for (dir, files) in [("skills", ["code-review/SKILL.md", "release-notes/SKILL.md"]), ("agents", ["reviewer.md", "researcher.md"]),
                             ("commands", ["ship.md", "test.md"])] {
            for f in files {
                let url = src.appendingPathComponent(dir).appendingPathComponent(f)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("# \(f)\nDemo content.\n".utf8).write(to: url)
            }
        }
        for f in folders {
            let dir = root.appendingPathComponent(".claude_\(f)")
            for item in ["settings.json", "CLAUDE.md", "skills", "agents", "commands"] {
                let p = dir.appendingPathComponent(item)
                if FileOps.entryExists(p) { continue }
                if item == "settings.json" && f == "personal" { try writeJSON(["model": "sonnet"], p); continue }
                try fm.createSymbolicLink(at: p, withDestinationURL: src.appendingPathComponent(item))
            }
        }
    }

    static func writeJSON(_ v: JSONValue, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileOps.atomicWrite(Data(v.canonicalString.utf8), to: url)
    }

    static func configURL(_ root: URL, _ folder: String?) -> URL {
        folder.map { root.appendingPathComponent(".claude_\($0)/.claude.json") } ?? root.appendingPathComponent(".claude.json")
    }

    static func write(_ a: Account, root: URL) throws {
        var o: [String: JSONValue] = ["mcpServers": .object(a.servers)]
        if let e = a.email {
            o["oauthAccount"] = ["emailAddress": .string(e), "displayName": "Alex", "organizationName": "Acme", "billingType": "stripe_subscription"]
            o["claudeAiMcpEverConnected"] = ["Gmail", "Slack"]
        }
        try writeJSON(.object(o), configURL(root, a.folder))
        if a.folder == nil { try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true) }
        if a.apiKey, let f = a.folder {
            try writeJSON(["env": ["ANTHROPIC_API_KEY": "sk-ant-demo-not-a-real-key-000000"]], root.appendingPathComponent(".claude_\(f)/settings.json"))
        }
    }

    static func setServers(_ root: URL, _ folder: String?, _ edit: (inout [String: JSONValue]) -> Void) throws {
        let url = configURL(root, folder)
        var o = (try JSONValue.parse(Data(contentsOf: url))).objectValue ?? [:]
        var s = o["mcpServers"]?.objectValue ?? [:]
        edit(&s)
        o["mcpServers"] = .object(s)
        try writeJSON(.object(o), url)
    }
}

/// DemoClaude that refuses to add servers in some folders (for the "Couldn't update" scenario).
public final class FailingClaude: ClaudeRunning, @unchecked Sendable {
    let inner: DemoClaude
    let failDirs: Set<String>
    public init(home: URL, failDirs: Set<String>) { inner = DemoClaude(home: home); self.failDirs = failDirs }
    public func version() -> String? { PluginCtl.demoCLIVersion }
    public func run(_ args: [String], target: ConfigTarget, allowCreate: Bool, timeout: TimeInterval) throws -> ProcessResult {
        if case .dir(let u) = target, args.first == "mcp", args.dropFirst().first == "add-json",
           failDirs.contains(where: { u.lastPathComponent == ".claude_\($0)" }) {
            return ProcessResult(status: 1, stdout: "", stderr: "Couldn't write the config file (demo)", timedOut: false)
        }
        return try inner.run(args, target: target, allowCreate: allowCreate, timeout: timeout)
    }
}
