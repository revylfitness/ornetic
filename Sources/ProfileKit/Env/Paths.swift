import Foundation

/// Where everything lives. Injected everywhere so tests can run against a temp root.
public struct PDEnvironment: Sendable, Equatable {
    public var home: URL
    public var appSupport: URL
    /// Directory holding Claude Code's versioned binaries (used to recognise sessions).
    public var claudeVersionsDir: URL
    /// Path to the claude executable, once known.
    public var claudePath: URL?
    /// PATH to give child processes.
    public var childPATH: String
    /// Codex's command-line build, the ChatGPT app's Codex service and the ChatGPT app, once found.
    /// Always nil in the demo and in tests, which use a stand-in check instead.
    public var codexCommand: URL?
    public var codexService: URL?
    public var chatGPTApp: URL?
    /// Codex's machine-wide settings (`/etc/codex/config.toml`), read before a write to spot a clash. The demo points
    /// it inside its own folder.
    public var codexSystemConfig = URL(fileURLWithPath: "/etc/codex/config.toml")
    /// Grok Build's command-line build (`grok`) and desktop app, once found. Nil in the demo and in tests.
    public var grokCommand: URL?
    public var grokApp: URL?
    /// Grok Build's machine-wide settings (`/etc/grok/config.toml`). The demo points it inside its own folder.
    public var grokSystemConfig = URL(fileURLWithPath: "/etc/grok/config.toml")
    /// Antigravity's command-line build (`agy`) and desktop app, once found. Nil in the demo and in tests.
    public var antigravityCommand: URL?
    public var antigravityApp: URL?

    public init(home: URL, appSupport: URL? = nil, claudePath: URL? = nil, childPATH: String? = nil) {
        self.home = home.standardizedFileURL
        self.appSupport = appSupport ?? home.appendingPathComponent("Library/Application Support/ProfileDeck")
        self.claudeVersionsDir = home.appendingPathComponent(".local/share/claude/versions")
        self.claudePath = claudePath
        self.childPATH = childPATH ?? [
            home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ].joined(separator: ":")
    }

    /// The real machine.
    public static func live() -> PDEnvironment {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        var env = PDEnvironment(home: home)
        let settings = AppSettings.load(env)
        if let p = settings.claudePathOverride, FileManager.default.isExecutableFile(atPath: p) {
            env.claudePath = URL(fileURLWithPath: p)
            if let path = settings.cachedPATH { env.childPATH = path }
        } else if let found = ClaudeLocator.locate(home: home, cached: settings) {
            env.claudePath = found.claude
            env.childPATH = found.path
            if settings.cachedClaudePath != found.claude.path || settings.cachedPATH != found.path {
                var s = settings
                s.cachedClaudePath = found.claude.path
                s.cachedPATH = found.path
                try? s.save(env)
            }
        }
        let codex = CodexLocator.locate(home: home, path: env.childPATH)
        env.codexCommand = codex.command
        env.codexService = codex.service
        env.chatGPTApp = codex.chatGPTApp
        let grok = GrokLocator.locate(home: home, path: env.childPATH)
        env.grokCommand = grok.command
        env.grokApp = grok.app
        let agy = AntigravityLocator.locate(home: home, path: env.childPATH)
        env.antigravityCommand = agy.command
        env.antigravityApp = agy.app
        return env
    }

    /// The real machine for `pdctl` plugin commands (plan §2.11): no login shell, nothing saved, no Codex lookup.
    /// `claude` comes from the override, then the cached path, then `processPATH` (absolute entries only).
    public static func liveNoScan(home: URL = URL(fileURLWithPath: NSHomeDirectory()), appSupport: URL? = nil,
                                  processPATH: String? = ProcessInfo.processInfo.environment["PATH"]) -> PDEnvironment {
        var env = PDEnvironment(home: home, appSupport: appSupport)
        let settings = AppSettings.load(env)
        func runnable(_ p: String) -> Bool {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue
                && FileManager.default.isExecutableFile(atPath: p)
        }
        if let p = settings.claudePathOverride, runnable(p) {
            env.claudePath = URL(fileURLWithPath: p)
            if let path = settings.cachedPATH { env.childPATH = path }
        } else if let p = settings.cachedClaudePath, runnable(p) {
            env.claudePath = URL(fileURLWithPath: p)
            if let path = settings.cachedPATH { env.childPATH = path }
        } else if let path = processPATH {
            for dir in path.split(separator: ":").map(String.init) where dir.hasPrefix("/") {
                let candidate = (dir as NSString).appendingPathComponent("claude")
                if runnable(candidate) {
                    env.claudePath = URL(fileURLWithPath: candidate)
                    env.childPATH = path
                    break
                }
            }
        }
        return env
    }

    // MARK: App data paths

    public var registryFile: URL { appSupport.appendingPathComponent("registry.json") }
    public var catalogFile: URL { appSupport.appendingPathComponent("catalog.json") }
    public var linksFile: URL { appSupport.appendingPathComponent("links.json") }
    public var pluginSetsFile: URL { appSupport.appendingPathComponent("plugin-sets.json") }
    public var settingsFile: URL { appSupport.appendingPathComponent("settings.json") }
    public var connectorChecklistFile: URL { appSupport.appendingPathComponent("connectors.json") }
    public var secretFingerprintsFile: URL { appSupport.appendingPathComponent("secret-fingerprints.json") }
    public var journalFile: URL { appSupport.appendingPathComponent("journal.jsonl") }
    public var stateDir: URL { appSupport.appendingPathComponent("state") }
    public var plansDir: URL { appSupport.appendingPathComponent("plans") }
    public var backupsDir: URL { appSupport.appendingPathComponent("backups") }
    public var overlaysDir: URL { appSupport.appendingPathComponent("overlays") }
    public var tmpDir: URL { appSupport.appendingPathComponent("tmp") }
    public var canonCacheFile: URL { appSupport.appendingPathComponent("canon-cache.json") }

    // Plugin sync (plan §2.7). Old builds never read any of these.
    public var pluginPlansDir: URL { appSupport.appendingPathComponent("plugin-plans") }
    public var pluginJournalFile: URL { appSupport.appendingPathComponent("plugin-journal.jsonl") }
    public var pluginPrefsFile: URL { appSupport.appendingPathComponent("plugin-prefs.json") }
    public var pluginPrefsLock: URL { appSupport.appendingPathComponent("plugin-prefs.lock") }
    public var pluginFingerprintKey: URL { appSupport.appendingPathComponent("plugin-fingerprint.key") }
    public var grokPluginFingerprintKey: URL { appSupport.appendingPathComponent("grok-plugin-fingerprint.key") }
    /// The one working folder plugin commands run from. It must stay empty.
    public var pluginCwd: URL { appSupport.appendingPathComponent("plugin-cwd") }

    public func ensureAppDirs() throws {
        for d in [appSupport, stateDir, plansDir, backupsDir, overlaysDir, tmpDir] {
            try FileOps.ensureDirectory(d, mode: 0o700)
        }
    }

    // MARK: Claude Code paths

    public var defaultConfigFile: URL { home.appendingPathComponent(".claude.json") }
    public var defaultFolder: URL { home.appendingPathComponent(".claude") }
    public var localBin: URL { home.appendingPathComponent(".local/bin") }

    // MARK: Codex paths

    /// The default Codex home, `~/.codex`.
    public var defaultCodexHome: URL { home.appendingPathComponent(".codex") }

    // MARK: Grok Build paths

    /// The default Grok Build home, `~/.grok`.
    public var defaultGrokHome: URL { home.appendingPathComponent(".grok") }

    // MARK: Antigravity paths

    /// The default Antigravity global configuration folder, `~/.gemini/config`.
    public var defaultAntigravityHome: URL { home.appendingPathComponent(".gemini/config") }

    /// Whether every external tool path is either unset or inside `root` (the demo and tests).
    public func codexPathsAreInside(_ root: String) -> Bool {
        [codexCommand, codexService, chatGPTApp, codexSystemConfig, grokCommand, grokApp, grokSystemConfig,
         antigravityCommand, antigravityApp].allSatisfy { u in
            guard let u else { return true }
            return u.resolvingSymlinksInPath().path.hasPrefix(root)
        }
    }
}

/// Finds Codex's command-line build, the ChatGPT app's Codex service and the ChatGPT app.
public enum CodexLocator {
    public struct Found: Sendable, Equatable {
        public var command: URL?
        public var service: URL?
        public var chatGPTApp: URL?
    }

    public static func locate(home: URL, path: String) -> Found {
        let fm = FileManager.default
        var command: URL?
        var tried = Set<String>()
        let candidates = path.split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent("codex").path }
            + [home.appendingPathComponent(".local/bin/codex").path, "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        for c in candidates where tried.insert(c).inserted {
            if fm.isExecutableFile(atPath: c) && !FileOps.isDirectory(URL(fileURLWithPath: c)) {
                command = URL(fileURLWithPath: c); break
            }
        }
        let svc = home.appendingPathComponent(".codex/packages/app-server-daemon/current/codex")
        let service = fm.isExecutableFile(atPath: svc.path) ? svc : nil
        let apps = ["/Applications/ChatGPT.app", home.appendingPathComponent("Applications/ChatGPT.app").path]
        let app = apps.first { FileOps.isDirectory(URL(fileURLWithPath: $0)) }.map { URL(fileURLWithPath: $0) }
        return Found(command: command, service: service, chatGPTApp: app)
    }
}

/// Finds Grok Build's command-line build (`grok`, never `grok-build`) and desktop app.
public enum GrokLocator {
    public struct Found: Sendable, Equatable {
        public var command: URL?
        public var app: URL?
    }

    public static func locate(home: URL, path: String) -> Found {
        let fm = FileManager.default
        var command: URL?
        var tried = Set<String>()
        let candidates = path.split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent("grok").path }
            + [home.appendingPathComponent(".grok/bin/grok").path,
               home.appendingPathComponent(".local/bin/grok").path,
               "/opt/homebrew/bin/grok", "/usr/local/bin/grok"]
        for c in candidates where tried.insert(c).inserted {
            if fm.isExecutableFile(atPath: c) && !FileOps.isDirectory(URL(fileURLWithPath: c)) {
                command = URL(fileURLWithPath: c); break
            }
        }
        let apps = ["/Applications/Grok Build.app", home.appendingPathComponent("Applications/Grok Build.app").path]
        let app = apps.first { FileOps.isDirectory(URL(fileURLWithPath: $0)) }.map { URL(fileURLWithPath: $0) }
        return Found(command: command, app: app)
    }
}

/// Finds Antigravity's command-line build (`agy`) and desktop app.
public enum AntigravityLocator {
    public struct Found: Sendable, Equatable {
        public var command: URL?
        public var app: URL?
    }

    public static func locate(home: URL, path: String) -> Found {
        let fm = FileManager.default
        var command: URL?
        var tried = Set<String>()
        let candidates = path.split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent("agy").path }
            + [home.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        for c in candidates where tried.insert(c).inserted {
            if fm.isExecutableFile(atPath: c) && !FileOps.isDirectory(URL(fileURLWithPath: c)) {
                command = URL(fileURLWithPath: c); break
            }
        }
        let apps = ["/Applications/Antigravity.app", home.appendingPathComponent("Applications/Antigravity.app").path]
        let app = apps.first { FileOps.isDirectory(URL(fileURLWithPath: $0)) }.map { URL(fileURLWithPath: $0) }
        return Found(command: command, app: app)
    }
}

/// Small app preferences file.
public struct AppSettings: Codable, Sendable, Equatable {
    public var claudePathOverride: String?
    public var cachedClaudePath: String?
    public var cachedPATH: String?
    public var terminalApp: String = "Terminal"
    public var recentFolders: [String] = []
    public var firstRunDone: Bool = false
    public var loginItemEnabled: Bool = false
    /// Spike S4 outcome: "pass" once a GUI-launched claude was seen with a launchctl variable, "fail" if not.
    public var s4Result: String?
    /// Whether this install created the claude-<slug> shims.
    public var shimsInstalled: Bool = false
    /// Accounts left off the main screen and out of "every account" (the separate `~/.claude` login by default).
    public var hiddenAccounts: [String] = ["claude-explicit"]
    /// Settings ▸ General ▸ Show hidden accounts.
    public var showHidden: Bool = false
    /// "slug/name" pairs the user chose to ignore in Review ("foo is only on 3").
    public var ignored: [String] = []
    /// The account opened most recently, selected when the window opens.
    public var lastAccount: String?
    /// Whether the default Codex home has been added to the shared list once ("Add Codex"). Never re-runs, even after Undo.
    public var codexAdded: Bool = false
    /// Settings ▸ General ▸ "codex-<name> commands". Off by default.
    public var codexCommands: Bool = false
    /// Whether the default Grok Build home has been added to the shared list once. Never re-runs, even after Undo.
    public var grokAdded: Bool = false
    /// Settings ▸ General ▸ "grok-<name> commands". Off by default.
    public var grokCommands: Bool = false
    /// Accounts the menu bar's "Keep Separate" was chosen for, or whose "Use shared servers" switch was turned off:
    /// the menu doesn't offer to share their servers again until that switch changes.
    public var keptSeparate: [String] = []
    /// Settings ▸ General ▸ "Show in menu bar". On by default: closing the window leaves Ornetic running there.
    public var showInMenuBar: Bool = true
    /// Settings ▸ General ▸ "Notify me about changes made outside Ornetic". Only while in the menu bar.
    public var notifyOutside: Bool = true
    /// Settings ▸ General ▸ "Log in inside Ornetic". On by default, and on when the file doesn't say. It chooses
    /// only where a first login happens: in Ornetic's own window, or in Terminal as before.
    public var inAppLogin: Bool = true

    public init() {}

    public func isHidden(_ slug: String) -> Bool { !showHidden && hiddenAccounts.contains(slug) }

    public static func load(_ env: PDEnvironment) -> AppSettings {
        (try? FileOps.readJSON(AppSettings.self, from: env.settingsFile)) ?? AppSettings()
    }

    public func save(_ env: PDEnvironment) throws {
        try FileOps.writeJSON(self, to: env.settingsFile)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        claudePathOverride = try c.decodeIfPresent(String.self, forKey: .claudePathOverride)
        cachedClaudePath = try c.decodeIfPresent(String.self, forKey: .cachedClaudePath)
        cachedPATH = try c.decodeIfPresent(String.self, forKey: .cachedPATH)
        terminalApp = try c.decodeIfPresent(String.self, forKey: .terminalApp) ?? "Terminal"
        recentFolders = try c.decodeIfPresent([String].self, forKey: .recentFolders) ?? []
        firstRunDone = try c.decodeIfPresent(Bool.self, forKey: .firstRunDone) ?? false
        loginItemEnabled = try c.decodeIfPresent(Bool.self, forKey: .loginItemEnabled) ?? false
        s4Result = try c.decodeIfPresent(String.self, forKey: .s4Result)
        shimsInstalled = try c.decodeIfPresent(Bool.self, forKey: .shimsInstalled) ?? false
        hiddenAccounts = try c.decodeIfPresent([String].self, forKey: .hiddenAccounts) ?? ["claude-explicit"]
        showHidden = try c.decodeIfPresent(Bool.self, forKey: .showHidden) ?? false
        ignored = try c.decodeIfPresent([String].self, forKey: .ignored) ?? []
        lastAccount = try c.decodeIfPresent(String.self, forKey: .lastAccount)
        codexAdded = try c.decodeIfPresent(Bool.self, forKey: .codexAdded) ?? false
        codexCommands = try c.decodeIfPresent(Bool.self, forKey: .codexCommands) ?? false
        grokAdded = try c.decodeIfPresent(Bool.self, forKey: .grokAdded) ?? false
        grokCommands = try c.decodeIfPresent(Bool.self, forKey: .grokCommands) ?? false
        keptSeparate = try c.decodeIfPresent([String].self, forKey: .keptSeparate) ?? []
        showInMenuBar = try c.decodeIfPresent(Bool.self, forKey: .showInMenuBar) ?? true
        notifyOutside = try c.decodeIfPresent(Bool.self, forKey: .notifyOutside) ?? true
        inAppLogin = try c.decodeIfPresent(Bool.self, forKey: .inAppLogin) ?? true
    }
}
