import Foundation

public enum LoginKind: String, Codable, Sendable {
    case subscription, apiViaSettings, orgManaged, notLoggedIn
    /// Codex: a login is saved (in its login file or the keyring).
    case loggedIn
    /// Codex: no login, and the chosen model provider never asks for one.
    case notNeeded

    public var label: String {
        switch self {
        case .subscription: return "Subscription"
        case .apiViaSettings: return "API key via settings"
        case .orgManaged: return "Org-managed"
        case .notLoggedIn: return "Not logged in"
        case .loggedIn: return "Logged in"
        case .notNeeded: return "Not needed"
        }
    }
}

public struct ProfileStatus: Sendable, Equatable, Identifiable {
    public var identity: Identity
    public var config: ClaudeConfig
    public var settings: SettingsInfo
    public var keychainItem: Bool
    public var sessions: [ClaudeSession]
    /// Codex: the login is kept in the home's login file (existence only).
    public var loginFile: Bool = false
    /// Codex: whether Codex would ask for a login at all.
    public var loginNeed: CodexLoginNeed = .needed
    public var id: String { identity.slug }

    public init(identity: Identity, config: ClaudeConfig, settings: SettingsInfo, keychainItem: Bool, sessions: [ClaudeSession],
                loginFile: Bool = false, loginNeed: CodexLoginNeed = .needed) {
        self.identity = identity; self.config = config; self.settings = settings; self.keychainItem = keychainItem
        self.sessions = sessions; self.loginFile = loginFile; self.loginNeed = loginNeed
    }

    public var kind: LoginKind {
        if identity.isCodex {
            if keychainItem || loginFile { return .loggedIn }
            return loginNeed == .notNeeded ? .notNeeded : .notLoggedIn
        }
        if identity.isGrok {
            if loginFile { return .loggedIn }
            return loginNeed == .notNeeded ? .notNeeded : .notLoggedIn
        }
        if identity.isAntigravity {
            return (keychainItem || loginFile) ? .loggedIn : .notLoggedIn
        }
        if settings.usesAPIKey { return .apiViaSettings }
        if keychainItem { return settings.orgManaged ? .orgManaged : .subscription }
        return .notLoggedIn
    }

    public var email: String? { config.account?.email }
}

/// Probes that touch the system, injectable for tests.
public struct Probes: Sendable {
    /// Whether a Keychain item exists for (service, account). Attributes only; never a secret.
    public var keychainItemExists: @Sendable (String, String?) -> Bool
    public var sessions: @Sendable () -> [ClaudeSession]

    public init(keychainItemExists: @escaping @Sendable (String, String?) -> Bool, sessions: @escaping @Sendable () -> [ClaudeSession]) {
        self.keychainItemExists = keychainItemExists; self.sessions = sessions
    }

    public static func live(_ env: PDEnvironment) -> Probes {
        let codex = CodexSessionPaths(standaloneDir: env.defaultCodexHome.appendingPathComponent("packages/standalone"), command: env.codexCommand)
        let grok = GrokSessionPaths(binDir: env.defaultGrokHome.appendingPathComponent("bin"),
                                    downloadsDir: env.defaultGrokHome.appendingPathComponent("downloads"),
                                    command: env.grokCommand)
        return Probes(keychainItemExists: { KeychainProbe.itemExists(service: $0, account: $1) },
                      sessions: { SessionProbe.sessions(versionsDir: env.claudeVersionsDir, claudePath: env.claudePath, codex: codex, grok: grok, antigravityCommand: env.antigravityCommand) })
    }

    public static let none = Probes(keychainItemExists: { _, _ in false }, sessions: { [] })
}

/// Everything known about the machine at one point in time. Read-only.
public struct MachineScan: Sendable, Equatable {
    public var identities: [Identity]
    public var statuses: [String: ProfileStatus]
    public var groups: Groups
    public var sessions: [ClaudeSession]
    public var scannedAt: Date

    public static func run(_ env: PDEnvironment, registry: inout Registry, probes: Probes) -> MachineScan {
        let identities = ProfileScanner.scan(env, registry: &registry)
        let sessions = probes.sessions()
        var statuses: [String: ProfileStatus] = [:]
        for i in identities {
            let keychain = i.isGrok ? false : probes.keychainItemExists(i.keychainService, i.keychainAccount)
            let mine = sessions.filter { $0.matches(i) }
            switch i.tool {
            case .claude:
                let cfg = ClaudeConfig.read(i.configFile(home: env.home))
                let settings = SettingsInfo.read(i.dir.appendingPathComponent("settings.json"))
                statuses[i.slug] = ProfileStatus(identity: i, config: cfg, settings: settings, keychainItem: keychain, sessions: mine)
            case .codex:
                // Reading only: the check is never run here, so a read never starts Codex.
                let cfg = CodexBackend(env: env, check: NoCodexCheck(), identity: i).read()
                statuses[i.slug] = ProfileStatus(identity: i, config: cfg, settings: .none, keychainItem: keychain, sessions: mine,
                                                 loginFile: CodexLoginFile.exists(home: i.dir), loginNeed: CodexLoginNeed.read(home: i.dir))
            case .grok:
                let cfg = ClaudeConfig(status: FileOps.exists(i.configFile(home: env.home)) ? .ok : .missing, mcpServers: [:],
                                       account: nil, connectorsEverConnected: [], needsAuth: [], projectServerCount: 0, fileHash: nil)
                statuses[i.slug] = ProfileStatus(identity: i, config: cfg, settings: .none, keychainItem: false, sessions: mine,
                                                 loginFile: CodexLoginFile.exists(home: i.dir), loginNeed: .needed)
            case .antigravity:
                let cfg = AntigravityBackend(env: env, identity: i).read()
                statuses[i.slug] = ProfileStatus(identity: i, config: cfg, settings: .none, keychainItem: keychain, sessions: mine,
                                                 loginFile: AntigravityLogin.exists(home: env.home, dir: i.dir, isDefault: i.isDefault))
            }
        }
        return MachineScan(identities: identities, statuses: statuses, groups: Groups(identities: identities), sessions: sessions, scannedAt: Date())
    }

    public func status(_ slug: String) -> ProfileStatus? { statuses[slug] }

    public func identity(_ slug: String) -> Identity? { identities.first { $0.slug == slug } }

    /// Identities that are duplicates (same account as another identity that has servers or a login),
    /// or empty (no servers) — excluded from the default import proposal.
    public func importExclusions() -> [String: String] {
        var out: [String: String] = [:]
        for i in identities {
            guard let s = statuses[i.slug] else { continue }
            if case .ok = s.config.status {} else { out[i.slug] = "no readable \(i.tool.configFileName)"; continue }
            if s.config.mcpServers.isEmpty { out[i.slug] = "has no MCP servers" }
        }
        return out
    }
}
