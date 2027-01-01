import Foundation

/// Things worth telling the user about a profile (§6.8). Read-only.
public struct Finding: Sendable, Equatable, Identifiable {
    public enum Severity: Int, Sendable, Comparable { case info, notice, warning
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }
    public enum Kind: String, Sendable { case sameAccount, notLoggedIn, apiKeyInSettings, secretBackups, unreadableConfig, neverOpened, orgManaged, linkedSettings, emptyServers, plainSecrets
        case pluginsMissing, pluginNeedsSetup, pluginBlocked, pluginUpdateAvailable, pluginSyncHalted
    }
    public var kind: Kind
    public var identitySlug: String
    public var severity: Severity
    public var title: String
    public var detail: String
    /// Files involved (e.g. backups that may hold tokens).
    public var paths: [String] = []
    public var id: String { "\(identitySlug)/\(kind.rawValue)" }
}

public enum Findings {
    public static func compute(scan: MachineScan, env: PDEnvironment) -> [Finding] {
        var out: [Finding] = []
        // Same account in more than one identity.
        var byAccount: [String: [String]] = [:]
        for i in scan.identities {
            if let a = scan.status(i.slug)?.config.account, let key = a.accountUuid ?? a.email { byAccount[key, default: []].append(i.slug) }
        }
        for i in scan.identities {
            guard let st = scan.status(i.slug) else { continue }
            let name = i.displayName
            // The file holding this account's servers, and the app that writes it.
            let file = i.tool.configFileName, app = i.isClaude ? "Claude Code" : i.tool.appName
            switch st.config.status {
            case .missing:
                out.append(Finding(kind: .neverOpened, identitySlug: i.slug, severity: .notice, title: "Never opened",
                                   detail: "\(name) has no \(file) yet. Open \(app) with it once; until then Ornetic won't change it."))
            case .unreadable(let why):
                out.append(Finding(kind: .unreadableConfig, identitySlug: i.slug, severity: .warning, title: "\(file) can't be read",
                                   detail: "\(why). Ornetic leaves this profile alone until it's fixed."))
            case .ok: break
            }
            if let a = st.config.account, let key = a.accountUuid ?? a.email, let peers = byAccount[key], peers.count > 1 {
                let others = peers.filter { $0 != i.slug }
                out.append(Finding(kind: .sameAccount, identitySlug: i.slug, severity: .notice, title: "Same account as \(others.joined(separator: ", "))",
                                   detail: "\(a.email ?? "This account") is logged in here and in \(others.count) other profile\(others.count == 1 ? "" : "s"). That's fine if intended (e.g. separate histories)."))
            }
            if i.isCodex {
                // Codex keeps a login in the Keychain or in its folder; only whether one exists is checked.
                if st.loginNeed != .notNeeded && !st.keychainItem && !st.loginFile, case .ok = st.config.status {
                    out.append(Finding(kind: .notLoggedIn, identitySlug: i.slug, severity: .notice, title: "Not logged in",
                                       detail: "No saved Codex login found for \(name). Use Log In to log in."))
                }
            } else if i.isGrok {
                if st.loginNeed != .notNeeded && !st.loginFile, case .ok = st.config.status {
                    out.append(Finding(kind: .notLoggedIn, identitySlug: i.slug, severity: .notice, title: "Not logged in",
                                       detail: "No saved Grok Build login found for \(name). Use Log In to log in."))
                }
            } else if i.isAntigravity {
                if !st.keychainItem && !st.loginFile, case .ok = st.config.status {
                    out.append(Finding(kind: .notLoggedIn, identitySlug: i.slug, severity: .notice, title: "Not logged in",
                                       detail: "No saved Antigravity login found for \(name). Use Log In to log in."))
                }
            } else if !st.keychainItem && st.config.account == nil && !st.settings.usesAPIKey, case .ok = st.config.status {
                out.append(Finding(kind: .notLoggedIn, identitySlug: i.slug, severity: .notice, title: "Not logged in",
                                   detail: "No saved login found. Run /login in Claude Code with this profile."))
            }
            if st.settings.usesAPIKey {
                let peers = scan.groups.settingsPeers(of: i).filter { $0 != i.slug }
                let shared = peers.isEmpty ? "" : " This settings.json is shared with \(peers.joined(separator: ", "))."
                if st.settings.customBaseURL {
                    out.append(Finding(kind: .apiKeyInSettings, identitySlug: i.slug, severity: .info, title: "Uses a custom endpoint",
                                       detail: "settings.json sets ANTHROPIC_BASE_URL and a token, so requests go through that endpoint rather than this profile's own login.\(shared)"))
                } else {
                    out.append(Finding(kind: .apiKeyInSettings, identitySlug: i.slug, severity: .info, title: "Uses an API key",
                                       detail: "settings.json sets an API key, token or apiKeyHelper, so this profile doesn't use its subscription login.\(shared)"))
                }
            }
            if st.settings.orgManaged {
                out.append(Finding(kind: .orgManaged, identitySlug: i.slug, severity: .info, title: "Login forced by settings",
                                   detail: "settings.json pins the login method or organization."))
            }
            let backups = secretBearingBackups(i, env: env)
            if !backups.isEmpty {
                out.append(Finding(kind: .secretBackups, identitySlug: i.slug, severity: .notice, title: "\(backups.count) old config cop\(backups.count == 1 ? "y" : "ies")",
                                   detail: "\(app) left backups of \(file). They can contain MCP tokens. Review and delete them if you don't need them.",
                                   paths: backups))
            }
            let plain = plainSecretServers(st.config.mcpServers)
            if !plain.isEmpty {
                out.append(Finding(kind: .plainSecrets, identitySlug: i.slug, severity: .info, title: "Tokens stored in plain text",
                                   detail: "\(plain.joined(separator: ", ")) keep\(plain.count == 1 ? "s" : "") what looks like a token directly in \(file). Use a variable to keep it in the Keychain instead."))
            }
            if case .ok = st.config.status, st.config.mcpServers.isEmpty, scan.identities.count > 1 {
                out.append(Finding(kind: .emptyServers, identitySlug: i.slug, severity: .info, title: "No MCP servers",
                                   detail: "This profile has no user MCP servers."))
            }
        }
        return out.sorted { ($0.severity, $1.identitySlug) > ($1.severity, $0.identitySlug) }
    }

    /// `.claude.json.bak*`, `backups/.claude.json.backup.*`, `*.corrupted*`, leftover `.tmp` copies; for Codex,
    /// the same kinds of copies of `config.toml` in its home (names only; none is opened).
    public static func secretBearingBackups(_ i: Identity, env: PDEnvironment) -> [String] {
        let cfg = i.configFile(home: env.home)
        let parent = cfg.deletingLastPathComponent()
        var out: [String] = []
        let base = cfg.lastPathComponent
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [] where name != base && name.hasPrefix(base) {
            if name.contains(".bak") || name.contains(".backup") || name.contains("corrupted") || name.hasSuffix(".tmp") || name.contains(".tmp.") {
                out.append(parent.appendingPathComponent(name).path)
            }
        }
        let bdir = i.dir.appendingPathComponent("backups")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: bdir.path)) ?? [] where (i.isCodex || i.isGrok) && name.hasPrefix("config.toml") {
            out.append(bdir.appendingPathComponent(name).path)
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: bdir.path)) ?? [] where i.isClaude && name.hasPrefix(".claude.json") {
            out.append(bdir.appendingPathComponent(name).path)
        }
        return Array(Set(out)).sorted()
    }

    static func plainSecretServers(_ servers: [String: JSONValue]) -> [String] {
        servers.filter { plainSecret(in: $0.value) }.keys.sorted()
    }

    /// Whether a server's environment or headers hold a value that looks like a key, written out rather than
    /// named with `${…}`.
    static func plainSecret(in def: JSONValue) -> Bool {
        let o = def.objectValue ?? [:]
        let vals = (o["env"]?.objectValue?.values.map { $0 } ?? []) + (o["headers"]?.objectValue?.values.map { $0 } ?? [])
        return vals.contains { v in
            guard let s = v.stringValue, !s.contains("${") else { return false }
            return Masking.looksSecret(s) || s.lowercased().hasPrefix("bearer ")
        }
    }

    /// Whether anything in a server's settings looks like a key: its environment, headers, arguments or address.
    /// Sharing such a server would copy the key to every account, so the menu bar sends it to the window instead.
    public static func looksLikeKey(_ def: JSONValue) -> Bool {
        if plainSecret(in: def) { return true }
        let o = def.objectValue ?? [:]
        let args = o["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if args.contains(where: { !$0.contains("${") && Masking.looksSecret($0) }) { return true }
        if let u = o["url"]?.stringValue, let c = URLComponents(string: u) {
            if c.password != nil { return true }
            let secretNames = ["key", "token", "secret", "password", "auth", "apikey", "api_key", "access_token"]
            for q in c.queryItems ?? [] {
                guard let v = q.value, !v.isEmpty, !v.contains("${") else { continue }
                if secretNames.contains(where: { q.name.lowercased().contains($0) }) || Masking.looksSecret(v) { return true }
            }
        }
        return false
    }
}

/// Create and remove profiles (§6.8).
public enum ProfileManager {
    /// New folder `~/.claude_<name>`, private, with an empty `.claude.json` so the CLI can write to it,
    /// standard items linked to the shared source, and the catalog's new-profile defaults.
    public static func create(name: String, env: PDEnvironment, registry: inout Registry, catalog: inout Catalog,
                              linkItems: [String], linkSource: URL) throws -> Identity {
        let slug = Slug.unique(Slug.sanitize(name), taken: registry.slugs.union(Slug.reserved).union(["claude-explicit"]))
        let dir = env.home.appendingPathComponent(".claude_\(slug.replacingOccurrences(of: "-", with: "_"))")
        guard !FileOps.entryExists(dir) else { throw PDError.precondition("\(dir.path) already exists") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileOps.atomicWrite(Data("{}\n".utf8), to: dir.appendingPathComponent(".claude.json"))
        for item in linkItems where FileOps.exists(linkSource.appendingPathComponent(item)) {
            _ = try LinkExecutor.link(item: item, folder: dir, source: linkSource, backupDir: env.backupsDir.appendingPathComponent("create-\(slug)"))
        }
        registry.entries.append(Registry.Entry(path: dir.path, slug: slug, displayName: name, colorIndex: registry.entries.count % 8, manual: false))
        try registry.save(env)
        catalog.profiles[slug] = catalog.newProfileDefaults
        return Identity(slug: slug, dir: dir, isDefault: false, displayName: name, colorIndex: (registry.entries.count - 1) % 8)
    }

    public struct RemovalPlan: Sendable {
        public var folder: URL?
        public var keychainService: String
        public var keychainItemExists: Bool
        public var runningSessions: Int
        public var sharesFolderWith: [String]
        /// The Keychain account that picks the login item (Codex only).
        public var keychainAccount: String? = nil
        /// The folder holds the account's login file (Codex or Claude Code), so it goes to the Trash with it.
        public var loginInFolder: Bool = false
        public var tool: Identity.Tool = .claude
        /// The login file leaves with the folder: there is one, and the folder moves. The Remove sheet and the
        /// notes after Remove both say so from this, and only from this.
        public var loginGoesToTrash: Bool { loginInFolder && folder != nil }
    }

    public static func removalPlan(_ i: Identity, scan: MachineScan) -> RemovalPlan {
        // Folder peers are Claude's idea (shared folder-level files); a Codex home is its own.
        let peers = i.isClaude ? scan.groups.folderPeers(of: i).filter { $0 != i.slug } : []
        let st = scan.status(i.slug)
        // The scan records a login file for Codex and Grok Build, so Claude Code's is looked for here (presence only).
        let loginInFolder = (i.isCodex || i.isGrok) ? (st?.loginFile ?? false) : (i.isClaude && ClaudeLoginFile.exists(in: i.dir))
        return RemovalPlan(folder: (i.isDefault || !peers.isEmpty) ? nil : i.dir, keychainService: i.keychainService,
                           keychainItemExists: (i.isAntigravity || i.isGrok) ? false : (st?.keychainItem ?? false),
                           runningSessions: st?.sessions.count ?? 0, sharesFolderWith: peers,
                           keychainAccount: i.keychainAccount, loginInFolder: loginInFolder, tool: i.tool)
    }

    /// The refusal while sessions use the account.
    public static func quitFirst(_ plan: RemovalPlan) -> String {
        let n = plan.runningSessions
        let what: String = switch plan.tool {
        case .claude: "Claude Code session"
        case .codex: "Codex session"
        case .grok: "Grok Build session"
        case .antigravity: "Antigravity session"
        }
        return "Quit the \(n) \(what)\(n == 1 ? "" : "s") open in it first."
    }

    /// What Remove says instead of moving a folder that Ornetic's own data lives in.
    public static let holdsAppData = "Ornetic keeps its own data in this folder, so it can't go to the Trash."
    /// What Remove says when it can't tell whether the folder is safe to move.
    public static let cannotCheckFolder = "Ornetic couldn't check this folder, so nothing was moved."

    /// Remove never moves Ornetic's data folder. This refuses a folder that is the data folder, holds it, or is
    /// either of those under another name: a link, another spelling, or a second route to the same folder.
    /// Both sides are compared by fully resolved path and by device and inode.
    /// A folder inside the data folder is not covered here: moving it leaves the data folder where it is.
    static func refuseAppData(in folder: URL, env: PDEnvironment) throws {
        guard FileOps.entryExists(folder) else { return }  // Nothing to move; the Trash reports that itself.
        guard let real = try? FileOps.strictRealPath(folder),
              let identity = try? FileOps.directoryIdentity(real)
        else { throw PDError.refused(cannotCheckFolder) }
        // The data folder may not exist yet: resolve the deepest part that does and keep the rest of its name.
        var existing = env.appSupport.standardizedFileURL.path
        var missing: [String] = []
        while !FileOps.exists(URL(fileURLWithPath: existing)), existing != "/" {
            missing.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard let base = try? FileOps.strictRealPath(URL(fileURLWithPath: existing)) else { throw PDError.refused(cannotCheckFolder) }
        var at = missing.reduce(base) { ($0 as NSString).appendingPathComponent($1) }
        // The data folder, then each folder above it up to the top.
        while true {
            if at == real || (try? FileOps.directoryIdentity(at)) == identity { throw PDError.refused(holdsAppData) }
            if at == "/" { return }
            at = (at as NSString).deletingLastPathComponent
        }
    }

    /// The one place a folder goes to the Trash.
    public static func moveToTrash(_ folder: URL) throws {
        var trashed: NSURL?
        try FileManager.default.trashItem(at: folder, resultingItemURL: &trashed)
    }

    /// Moves the folder to the Trash and (optionally) deletes the login item via `/usr/bin/security`,
    /// the same tool Claude Code uses, so macOS doesn't prompt (spike S5).
    /// `trash` is the step that moves the folder. Tests pass a stand-in, so no test folder reaches the real Trash.
    public static func remove(_ i: Identity, plan: RemovalPlan, deleteLogin: Bool, env: PDEnvironment,
                              registry: inout Registry, catalog: inout Catalog,
                              trash: (URL) throws -> Void = ProfileManager.moveToTrash) throws -> [String] {
        guard !i.isDefault else { throw PDError.refused("The default profile can't be removed") }
        guard plan.runningSessions == 0 else { throw PDError.precondition(quitFirst(plan)) }
        var notes: [String] = []
        if let folder = plan.folder {
            try refuseAppData(in: folder, env: env)
            try trash(folder)
            notes.append("Moved \(folder.path) to the Trash")
        }
        if deleteLogin && plan.keychainItemExists {
            // Codex keeps every home's login under one service, so the account picks this home's item.
            let pick = ["-s", plan.keychainService] + (plan.keychainAccount.map { ["-a", $0] } ?? [])
            let r = try Subprocess.run("/usr/bin/security", ["delete-generic-password"] + pick,
                                       environment: ["PATH": "/usr/bin:/bin"], timeout: 20)
            if r.ok { notes.append("Deleted the saved login (\(plan.keychainService))") }
            else { notes.append("Couldn't delete the saved login: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
        }
        if plan.loginGoesToTrash { notes.append(CodexLoginFile.goesToTrash.trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
        Launcher.removeShim(i, env: env)
        registry.entries.removeAll { $0.slug == i.slug }
        try registry.save(env)
        catalog.profiles[i.slug] = nil
        try? FileManager.default.removeItem(at: ManagedState.file(env, slug: i.slug))
        if i.isCodex || i.isGrok || i.isAntigravity {
            try? FileManager.default.removeItem(at: CodexSkills.recordFile(env, slug: i.slug, tool: i.tool))
            try? FileManager.default.removeItem(at: CodexSkills.dir(env, tool: i.tool).appendingPathComponent("\(i.slug).steps.jsonl"))
        }
        if i.isGrok {
            try? FileManager.default.removeItem(at: GrokAgents.recordFile(env, slug: i.slug))
            try? FileManager.default.removeItem(at: GrokAgents.stepsFile(env, slug: i.slug))
        }
        return notes
    }
}
