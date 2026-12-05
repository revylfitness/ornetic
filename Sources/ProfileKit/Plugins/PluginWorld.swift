import Foundation

// Plugin sync's view of the machine: which Claude folders read which settings file, what each physical plugin store
// has installed, and where each marketplace comes from. Reads files only; never writes and never starts a process.

// MARK: - Plugin IDs

/// `name@marketplace`. The marketplace is everything after the last "@".
public struct PluginID: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public var name: String
    public var marketplace: String

    public init(name: String, marketplace: String) { self.name = name; self.marketplace = marketplace }

    public init?(_ s: String) {
        guard let at = s.lastIndex(of: "@") else { return nil }
        let n = String(s[..<at]), m = String(s[s.index(after: at)...])
        guard !n.isEmpty, !m.isEmpty else { return nil }
        name = n; marketplace = m
    }

    public var description: String { "\(name)@\(marketplace)" }
    public static func < (a: PluginID, b: PluginID) -> Bool { a.description < b.description }

    /// Names Ornetic accepts in dependency lists and passes to the CLI.
    public static func isSafeName(_ s: String) -> Bool {
        guard let f = s.unicodeScalars.first, s.count <= 128 else { return false }
        let alnum = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let rest = alnum.union(CharacterSet(charactersIn: "._-"))
        return alnum.contains(f) && s.unicodeScalars.allSatisfy { rest.contains($0) }
    }

    public var isSafe: Bool { Self.isSafeName(name) && Self.isSafeName(marketplace) }

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let id = PluginID(s) else { throw PDError.invalidDefinition("Not a plugin ID: \(s)") }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

/// Claude's built-in plugin directory. It has no clone; Ornetic never installs from it or checks it.
public let builtInDirectoryMarketplace = "anthropic-plugin-directory"

// MARK: - Store snapshot

/// How one of Claude's plugin files read.
public enum PluginFileState: Hashable, Sendable, Codable {
    case ok, absent, unreadable(String), malformed, unsupportedVersion
    /// Absent counts as known-empty; anything else that isn't ok means the contents can't be known.
    public var isKnown: Bool { self == .ok || self == .absent }
}

/// One user-scope record from `installed_plugins.json`. Fields can be missing.
public struct PluginRecord: Hashable, Sendable, Codable {
    public var version: String?
    public var gitCommitSha: String?
    public var installPath: String?
    public var installedAt: String?
    public var lastUpdated: String?

    public init(version: String? = nil, gitCommitSha: String? = nil, installPath: String? = nil, installedAt: String? = nil, lastUpdated: String? = nil) {
        self.version = version; self.gitCommitSha = gitCommitSha; self.installPath = installPath
        self.installedAt = installedAt; self.lastUpdated = lastUpdated
    }
}

/// A project or local record: never counted as installed for the account, and shown as a label only while the
/// account has no user-scope record.
public struct ProjectLabel: Hashable, Sendable, Codable {
    public var scope: String
    public var projectPath: String?
    /// The project is the home folder, so only sessions started there get it.
    public var atHome: Bool

    public var text: String {
        atHome ? "Installed only for sessions started in your home folder" : "Installed only for one project"
    }
}

/// A marketplace's source, as Claude records it. `autoUpdate` is never part of it.
public struct MarketplaceSource: Hashable, Sendable {
    /// The source object without `autoUpdate`.
    public let raw: JSONValue

    public init?(_ v: JSONValue?) {
        guard var o = v?.objectValue else { return nil }
        o.removeValue(forKey: "autoUpdate")
        raw = .object(o)
    }

    public var kind: String { raw["source"]?.stringValue ?? "unknown" }
    /// Stable text used for comparing sources. Never stored: it can hold a URL.
    public var canonical: String { raw.canonicalString }
    /// Safe to store: a hash of the canonical text.
    public var digest: String { Hashing.sha256Hex(canonical) }

    /// `owner/repo` for GitHub; otherwise the URL without user name, password or query, or the path.
    public var display: String {
        switch kind {
        case "github": return raw["repo"]?.stringValue ?? "GitHub"
        case "directory", "file": return raw["path"]?.stringValue ?? kind
        default:
            if let u = raw["url"]?.stringValue { return Self.strippedURL(u) }
            if let r = raw["repo"]?.stringValue { return r }
            if let p = raw["path"]?.stringValue { return p }
            return kind
        }
    }

    /// A URL with any credentials, query and fragment removed. scp-style `user@host:path` loses the user.
    public static func strippedURL(_ s: String) -> String {
        if s.contains("://"), var c = URLComponents(string: s) {
            c.user = nil; c.password = nil; c.query = nil; c.fragment = nil
            if let out = c.string { return out }
        }
        if !s.contains("://"), let at = s.firstIndex(of: "@"), s[at...].contains(":") {
            return String(s[s.index(after: at)...])
        }
        if s.contains("://") { return "(a URL Ornetic can't show safely)" }
        return s
    }
}

/// One entry of `known_marketplaces.json`.
public struct KnownMarketplace: Hashable, Sendable {
    public var name: String
    public var source: MarketplaceSource?
    public var installLocation: String?
    /// The clone's strict real path, when it resolves to a folder.
    public var clonePath: String?
    public var autoUpdate: Bool
}

public struct PluginStoreSnapshot: Hashable, Sendable {
    public var registry: PluginFileState = .absent
    public var user: [PluginID: PluginRecord] = [:]
    /// IDs with more than one user-scope record.
    public var duplicateUser: Set<PluginID> = []
    public var labels: [PluginID: [ProjectLabel]] = [:]
    public var marketplacesState: PluginFileState = .absent
    public var marketplaces: [String: KnownMarketplace] = [:]

    public init() {}
}

public enum PluginStore {
    /// Reads `<plugins>/installed_plugins.json` and `<plugins>/known_marketplaces.json`. `pluginsDir` nil = no folder yet.
    public static func read(pluginsDir: String?, home: URL) -> PluginStoreSnapshot {
        var s = PluginStoreSnapshot()
        guard let pluginsDir else { return s }
        let dir = URL(fileURLWithPath: pluginsDir)
        readRegistry(dir.appendingPathComponent("installed_plugins.json"), home: home, into: &s)
        readKnown(dir.appendingPathComponent("known_marketplaces.json"), into: &s)
        return s
    }

    static func load(_ url: URL) -> (PluginFileState, JSONValue?) {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError { return (.absent, nil) }
            if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError, u.domain == NSPOSIXErrorDomain, u.code == Int(ENOENT) { return (.absent, nil) }
            return (.unreadable("Can't read \(url.lastPathComponent)"), nil)
        }
        guard let v = try? JSONValue.parse(data), v.objectValue != nil else { return (.malformed, nil) }
        return (.ok, v)
    }

    static func readRegistry(_ url: URL, home: URL, into s: inout PluginStoreSnapshot) {
        let (state, value) = load(url)
        guard state == .ok, let obj = value?.objectValue else { s.registry = state; return }
        guard case .int(let version)? = obj["version"] else { s.registry = obj["version"] == nil ? .malformed : .unsupportedVersion; return }
        guard version == 2 else { s.registry = .unsupportedVersion; return }
        guard let plugins = obj["plugins"]?.objectValue else { s.registry = .malformed; return }
        let homeReal = (try? FileOps.strictRealPath(home)) ?? home.standardizedFileURL.path
        var user: [PluginID: PluginRecord] = [:]
        var dup = Set<PluginID>()
        var labels: [PluginID: [ProjectLabel]] = [:]
        for (key, list) in plugins {
            guard let entries = list.arrayValue else { s.registry = .malformed; return }
            for e in entries {
                guard e.objectValue != nil, let scope = e["scope"]?.stringValue else { s.registry = .malformed; return }
                guard let id = PluginID(key) else { continue }
                if scope == "user" {
                    if user[id] != nil { dup.insert(id) }
                    user[id] = PluginRecord(version: e["version"]?.stringValue, gitCommitSha: e["gitCommitSha"]?.stringValue,
                                            installPath: e["installPath"]?.stringValue, installedAt: e["installedAt"]?.stringValue,
                                            lastUpdated: e["lastUpdated"]?.stringValue)
                } else {
                    let p = e["projectPath"]?.stringValue
                    let atHome = p.map { path -> Bool in
                        let real = (try? FileOps.strictRealPath(URL(fileURLWithPath: path))) ?? URL(fileURLWithPath: path).standardizedFileURL.path
                        return real == homeReal
                    } ?? false
                    labels[id, default: []].append(ProjectLabel(scope: scope, projectPath: p, atHome: atHome))
                }
            }
        }
        s.registry = .ok
        s.user = user
        s.duplicateUser = dup
        s.labels = labels
    }

    static func readKnown(_ url: URL, into s: inout PluginStoreSnapshot) {
        let (state, value) = load(url)
        guard state == .ok, let obj = value?.objectValue else { s.marketplacesState = state; return }
        var out: [String: KnownMarketplace] = [:]
        for (name, e) in obj {
            guard e.objectValue != nil else { s.marketplacesState = .malformed; return }
            let loc = e["installLocation"]?.stringValue
            var clone: String?
            if let loc, let real = try? FileOps.strictRealPath(URL(fileURLWithPath: loc)), FileOps.isDirectory(URL(fileURLWithPath: real)) { clone = real }
            out[name] = KnownMarketplace(name: name, source: MarketplaceSource(e["source"]), installLocation: loc, clonePath: clone,
                                         autoUpdate: e["autoUpdate"]?.boolValue ?? false)
        }
        s.marketplacesState = .ok
        s.marketplaces = out
    }
}

// MARK: - Shared settings

/// The plugin keys of one `settings.json`. Nothing else in the file is kept.
public struct PluginSettings: Hashable, Sendable {
    public struct Declaration: Hashable, Sendable {
        public var source: MarketplaceSource?
        public var autoUpdate: Bool
    }

    public var state: PluginFileState = .absent
    /// `enabledPlugins` entries with a boolean value (`@builtin` left out).
    public var entries: [PluginID: Bool] = [:]
    /// Entries whose value isn't a boolean: their state can't be known.
    public var nonBoolean: Set<PluginID> = []
    /// `extraKnownMarketplaces`.
    public var declared: [String: Declaration] = [:]

    public init() {}

    /// The shared list: entries set to `true`, sorted.
    public var listed: [PluginID] { entries.filter(\.value).map(\.key).sorted() }

    public enum ListState: String, Hashable, Sendable, Codable { case absent, on, off }

    public func listState(_ id: PluginID) -> ListState {
        switch entries[id] { case true?: .on; case false?: .off; case nil: .absent }
    }

    public static func read(_ url: URL) -> PluginSettings {
        var s = PluginSettings()
        let (state, value) = PluginStore.load(url)
        guard state == .ok, let obj = value?.objectValue else {
            s.state = state == .ok ? .malformed : state
            return s
        }
        if let ep = obj["enabledPlugins"] {
            guard let o = ep.objectValue else { s.state = .malformed; return s }
            for (k, v) in o {
                guard let id = PluginID(k), id.marketplace != "builtin" else { continue }
                if let b = v.boolValue { s.entries[id] = b } else { s.nonBoolean.insert(id) }
            }
        }
        if let ek = obj["extraKnownMarketplaces"] {
            guard let o = ek.objectValue else { s.state = .malformed; return s }
            for (name, d) in o {
                s.declared[name] = Declaration(source: MarketplaceSource(d["source"]), autoUpdate: d["autoUpdate"]?.boolValue ?? false)
            }
        }
        s.state = .ok
        return s
    }
}

// MARK: - Accounts, members and groups

/// One Claude account as plugin sync sees it.
public struct PluginAccount: Hashable, Sendable {
    public var slug: String
    public var displayName: String
    /// Hidden for plugin sync: hidden in the registry, or listed in `AppSettings.hiddenAccounts`. `showHidden` plays no part.
    public var hidden: Bool
    public var isDefault: Bool
    public var dir: URL
    public var configFile: URL

    public init(slug: String, displayName: String, hidden: Bool, isDefault: Bool, dir: URL, configFile: URL) {
        self.slug = slug; self.displayName = displayName; self.hidden = hidden; self.isDefault = isDefault
        self.dir = dir.standardizedFileURL; self.configFile = configFile
    }

    public init(identity i: Identity, home: URL, hidden: Bool) {
        self.init(slug: i.slug, displayName: i.displayName, hidden: hidden, isDefault: i.isDefault, dir: i.dir, configFile: i.configFile(home: home))
    }

    public var target: ConfigTarget { isDefault ? .defaultProfile : .dir(dir) }
    public var label: String { hidden ? "\(displayName) (hidden)" : displayName }
}

public enum PluginAccounts {
    /// Every Claude account, hidden ones included, in scanner order. Reads the registry; writes nothing.
    public static func all(_ env: PDEnvironment) -> [PluginAccount] {
        let original = Registry.load(env)
        var reg = original
        for i in reg.entries.indices { reg.entries[i].hidden = false }
        let ids = ProfileScanner.scan(env, registry: &reg, save: false)
        let hiddenSlugs = AppSettings.load(env).hiddenAccounts
        // The scanner always lists the default account; with neither `~/.claude` nor `~/.claude.json` there is none.
        let present = ids.filter { i in
            i.isClaude && (!i.isDefault || FileOps.entryExists(i.dir) || FileOps.exists(i.configFile(home: env.home)))
        }
        return present.map { i in
            let regHidden = original.entries.first { $0.slug == i.slug && $0.tool == .claude }?.hidden ?? false
            return PluginAccount(identity: i, home: env.home, hidden: regHidden || hiddenSlugs.contains(i.slug))
        }
    }
}

/// A physical plugin store (`<folder>/plugins`, resolved) and every account that uses it.
public struct PluginMember: Hashable, Sendable {
    /// `m-` + a hash of the key. Safe to show and store.
    public var id: String
    /// Strict real path of `<folder>/plugins` (or where it will be, if it doesn't exist yet).
    public var key: String
    public var folderReal: String
    public var folderID: DirIdentity
    /// nil when `plugins/` doesn't exist yet.
    public var pluginsID: DirIdentity?
    public var accounts: [PluginAccount]
    public var store: PluginStoreSnapshot

    /// The account steps run as: the first non-hidden one. nil = read-only (`hiddenOnly`).
    public var representative: PluginAccount? { accounts.first { !$0.hidden } }
    public var hiddenOnly: Bool { representative == nil }
    /// The representative account's config file exists (Claude has run there once).
    public var isSetUp: Bool { representative.map { FileOps.exists($0.configFile) } ?? false }
    public var name: String { accounts.filter { !$0.hidden }.map(\.displayName).joined(separator: ", ").nonEmpty ?? accounts.map(\.label).joined(separator: ", ") }
    public var cacheDir: String { key + "/cache" }

    public static func id(forKey key: String) -> String { "m-" + String(Hashing.sha256Hex(key).prefix(12)) }
}

public struct PluginGroup: Hashable, Sendable {
    /// `g-` + a hash of the settings file's strict real path.
    public var id: String
    public var settingsPath: String
    public var settings: PluginSettings
    public var members: [PluginMember]
    /// Every account that reads this settings file, hidden ones included.
    public var readers: [PluginAccount]
    /// Member keys another group also resolves to.
    public var sharedStoreKeys: Set<String>

    public static func id(forSettingsPath p: String) -> String { "g-" + String(Hashing.sha256Hex(p).prefix(12)) }

    public func member(_ key: String) -> PluginMember? { members.first { $0.key == key } }
}

public struct UnreadableAccount: Hashable, Sendable {
    public var account: PluginAccount
    public var reason: String
}

/// Where a marketplace comes from, within one group.
public enum MarketplaceResolution: Hashable, Sendable {
    case builtIn
    case declared(MarketplaceSource)
    /// Not declared; every member that knows it agrees.
    case agreed(MarketplaceSource)
    case conflict
    case none

    public var source: MarketplaceSource? {
        switch self { case .declared(let s), .agreed(let s): s; default: nil }
    }
}

public struct PluginWorld: Sendable {
    public var home: URL
    public var groups: [PluginGroup]
    public var unreadableAccounts: [UnreadableAccount]

    public func group(_ id: String) -> PluginGroup? { groups.first { $0.id == id } }

    public func group(containing memberKey: String) -> PluginGroup? { groups.first { g in g.members.contains { $0.key == memberKey } } }

    /// Builds the world from a list of accounts (scanner order). Reads files only.
    public static func read(accounts: [PluginAccount], home: URL) -> PluginWorld {
        struct Pending { var folderReal: String; var folderID: DirIdentity; var pluginsKey: String; var pluginsID: DirIdentity?; var account: PluginAccount }
        var unreadable: [UnreadableAccount] = []
        var bySettings: [(path: String, items: [Pending])] = []

        for a in accounts {
            let folderReal: String, folderID: DirIdentity
            do {
                folderReal = try FileOps.strictRealPath(a.dir)
                folderID = try FileOps.directoryIdentity(folderReal)
            } catch {
                unreadable.append(UnreadableAccount(account: a, reason: "The account's folder can't be found."))
                continue
            }
            let settingsURL = a.dir.appendingPathComponent("settings.json")
            let settingsPath: String
            if FileOps.entryExists(settingsURL) {
                guard let p = try? FileOps.strictRealPath(settingsURL) else {
                    unreadable.append(UnreadableAccount(account: a, reason: "The account's settings.json link doesn't lead anywhere."))
                    continue
                }
                settingsPath = p
            } else {
                settingsPath = folderReal + "/settings.json"
            }
            let pluginsURL = a.dir.appendingPathComponent("plugins")
            var pluginsKey = folderReal + "/plugins"
            var pluginsID: DirIdentity?
            if FileOps.entryExists(pluginsURL) {
                guard let p = try? FileOps.strictRealPath(pluginsURL), let pid = try? FileOps.directoryIdentity(p) else {
                    unreadable.append(UnreadableAccount(account: a, reason: "The account's plugins folder can't be read."))
                    continue
                }
                pluginsKey = p
                pluginsID = pid
            }
            let p = Pending(folderReal: folderReal, folderID: folderID, pluginsKey: pluginsKey, pluginsID: pluginsID, account: a)
            if let i = bySettings.firstIndex(where: { $0.path == settingsPath }) { bySettings[i].items.append(p) }
            else { bySettings.append((settingsPath, [p])) }
        }

        var groups: [PluginGroup] = []
        for (path, items) in bySettings {
            var members: [PluginMember] = []
            for p in items {
                if let i = members.firstIndex(where: { $0.key == p.pluginsKey }) {
                    members[i].accounts.append(p.account)
                } else {
                    members.append(PluginMember(id: PluginMember.id(forKey: p.pluginsKey), key: p.pluginsKey, folderReal: p.folderReal,
                                                folderID: p.folderID, pluginsID: p.pluginsID, accounts: [p.account],
                                                store: PluginStore.read(pluginsDir: p.pluginsID == nil ? nil : p.pluginsKey, home: home)))
                }
            }
            groups.append(PluginGroup(id: PluginGroup.id(forSettingsPath: path), settingsPath: path,
                                      settings: PluginSettings.read(URL(fileURLWithPath: path)), members: members,
                                      readers: items.map(\.account), sharedStoreKeys: []))
        }
        // A store two groups resolve to can't be synced from either.
        var owners: [String: Int] = [:]
        for g in groups { for m in g.members { owners[m.key, default: 0] += 1 } }
        for i in groups.indices { groups[i].sharedStoreKeys = Set(groups[i].members.map(\.key).filter { (owners[$0] ?? 0) > 1 }) }
        return PluginWorld(home: home, groups: groups, unreadableAccounts: unreadable)
    }

    public static func read(_ env: PDEnvironment) -> PluginWorld { read(accounts: PluginAccounts.all(env), home: env.home) }
}

// MARK: - Marketplace sources

/// Why a marketplace can't be used in one folder, with what to do about it.
public enum MarketplaceHint: Hashable, Sendable, Codable {
    case declared
    case undeclared(source: String)
}

extension PluginGroup {
    /// Where `m` comes from, using only this group's settings and members.
    public func resolveMarketplace(_ m: String) -> MarketplaceResolution {
        if m == builtInDirectoryMarketplace { return .builtIn }
        if let d = settings.declared[m] {
            guard let s = d.source else { return .none }
            return .declared(s)
        }
        let known = members.compactMap { $0.store.marketplaces[m]?.source }
        guard let first = known.first else { return .none }
        return known.allSatisfy({ $0.canonical == first.canonical }) ? .agreed(first) : .conflict
    }

    /// The clone to use for `m` in `member`, or why there isn't one.
    public func marketplaceClone(_ m: String, in member: PluginMember) -> Result<String, BlockReason> {
        let r = resolveMarketplace(m)
        switch r {
        case .builtIn: return .failure(.artifactUnproven)
        case .conflict: return .failure(.sourceConflict)
        case .none: return .failure(.noSource)
        case .declared(let src), .agreed(let src):
            guard member.store.marketplacesState.isKnown else { return .failure(.registryUnreadable) }
            let hint: MarketplaceHint = { if case .declared = r { return .declared } else { return .undeclared(source: src.display) } }()
            guard let k = member.store.marketplaces[m] else { return .failure(.marketplaceNotKnown(hint)) }
            if let ks = k.source, ks.canonical != src.canonical { return .failure(.sourceConflict) }
            guard k.source != nil, let clone = k.clonePath else { return .failure(.marketplaceNotKnown(hint)) }
            return .success(clone)
        }
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
