import Foundation

/// Builds plugin-sync scenes in a throwaway home: account folders, a shared `settings.json`, plugin stores,
/// marketplace clones with catalogs, and install records shaped like Claude Code's (plan F1–F3). Used by tests, the demo
/// home and screenshots. Never touches a real home: every path is under `home`.
public final class PluginFixture {
    public let home: URL
    public let env: PDEnvironment
    /// Created accounts, in creation order. `nil` name = the default account (`~/.claude`, config at `~/.claude.json`).
    public private(set) var accountNames: [String?] = []
    public var hidden: Set<String> = []

    public init(home: URL) throws {
        self.home = home
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var env = PDEnvironment(home: home, appSupport: home.appendingPathComponent("AppSupport"), claudePath: URL(fileURLWithPath: "/usr/bin/true"))
        env.codexSystemConfig = home.appendingPathComponent("etc/codex/config.toml")
        env.grokSystemConfig = home.appendingPathComponent("etc/grok/config.toml")
        self.env = env
        try env.ensureAppDirs()
    }

    // MARK: Accounts

    public func folder(_ name: String?) -> URL { home.appendingPathComponent(name.map { ".claude_\($0)" } ?? ".claude") }
    public func configFile(_ name: String?) -> URL {
        name == nil ? home.appendingPathComponent(".claude.json") : folder(name).appendingPathComponent(".claude.json")
    }
    public func pluginsDir(_ name: String?) -> URL { folder(name).appendingPathComponent("plugins") }
    public func settingsFile(_ name: String?) -> URL { folder(name).appendingPathComponent("settings.json") }
    /// The default account's `settings.json`; other accounts link to it with `.shared`.
    public var sharedSettings: URL { settingsFile(nil) }

    public enum SettingsLink { case shared, own, linkedTo(String?), none }
    public enum PluginsLink { case own, linkedTo(String?), none }

    /// Creates an account folder. `setUp` writes its `.claude.json`; settings and plugins can be links to another account's.
    @discardableResult
    public func addAccount(_ name: String?, setUp: Bool = true, settings: SettingsLink = .shared, plugins: PluginsLink = .own) throws -> URL {
        let dir = folder(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if setUp { try write(.object([:]), to: configFile(name)) }
        let s = settingsFile(name)
        switch settings {
        case .shared where name != nil:
            try FileManager.default.createDirectory(at: folder(nil), withIntermediateDirectories: true)
            if !FileOps.entryExists(sharedSettings) { try write(.object([:]), to: sharedSettings) }
            try FileManager.default.createSymbolicLink(at: s, withDestinationURL: sharedSettings)
        case .shared, .own:
            if !FileOps.entryExists(s) { try write(.object([:]), to: s) }
        case .linkedTo(let other):
            try FileManager.default.createSymbolicLink(at: s, withDestinationURL: settingsFile(other))
        case .none:
            break
        }
        switch plugins {
        case .own: try FileManager.default.createDirectory(at: pluginsDir(name), withIntermediateDirectories: true)
        case .linkedTo(let other):
            try FileManager.default.createDirectory(at: pluginsDir(other), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: pluginsDir(name), withDestinationURL: pluginsDir(other))
        case .none: break
        }
        if !accountNames.contains(name) { accountNames.append(name) }
        return dir
    }

    public func account(_ name: String?) -> PluginAccount {
        let slug = name.map { Slug.sanitize($0) } ?? "default"
        return PluginAccount(slug: slug, displayName: name.map { "Account \($0)" } ?? "Default", hidden: hidden.contains(slug),
                             isDefault: name == nil, dir: folder(name), configFile: configFile(name))
    }

    public var accounts: [PluginAccount] { accountNames.map(account) }

    public func world() -> PluginWorld { PluginWorld.read(accounts: accounts, home: home) }

    // MARK: Settings

    /// Writes `enabledPlugins` and `extraKnownMarketplaces` (plus any other keys) to a settings file.
    public func setSettings(enabled: [String: JSONValue] = [:], declared: [String: JSONValue] = [:],
                            extra: [String: JSONValue] = [:], at url: URL? = nil) throws {
        var o = extra
        if !enabled.isEmpty { o["enabledPlugins"] = .object(enabled) }
        if !declared.isEmpty { o["extraKnownMarketplaces"] = .object(declared) }
        try write(.object(o), to: url ?? sharedSettings)
    }

    /// An `extraKnownMarketplaces` entry.
    public static func declaration(_ source: JSONValue, autoUpdate: Bool? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["source": source]
        if let autoUpdate { o["autoUpdate"] = .bool(autoUpdate) }
        return .object(o)
    }

    public static func github(_ repo: String) -> JSONValue { ["source": "github", "repo": .string(repo)] }
    public static func directory(_ path: String) -> JSONValue { ["source": "directory", "path": .string(path)] }
    public static func git(_ url: String) -> JSONValue { ["source": "git", "url": .string(url)] }

    // MARK: Marketplaces

    public struct CatalogPlugin: Sendable {
        public var name: String
        /// The manifest's version. nil writes no `version`.
        public var version: String?
        /// The catalog entry's version (Claude prefers the manifest's).
        public var catalogVersion: String?
        public var dependencies: [String]?
        public var catalogDependencies: [String]?
        /// Relative path → contents, written under the plugin folder.
        public var files: [String: String]
        /// A source object (pinned plugins) instead of `./plugins/<name>`.
        public var source: JSONValue?
        public var writeManifest: Bool

        public init(_ name: String, version: String? = "1.0.0", catalogVersion: String? = nil, dependencies: [String]? = nil,
                    catalogDependencies: [String]? = nil, files: [String: String]? = nil, source: JSONValue? = nil, writeManifest: Bool = true) {
            self.name = name; self.version = version; self.catalogVersion = catalogVersion
            self.dependencies = dependencies; self.catalogDependencies = catalogDependencies
            self.files = files ?? ["skills/\(name)/SKILL.md": "# \(name)\n"]
            self.source = source; self.writeManifest = writeManifest
        }
    }

    public enum Revision {
        case looseRef(String), packedRef(String), detached(String), gcs(String), none
    }

    public static let commitA = String(repeating: "a1", count: 20)
    public static let commitB = String(repeating: "b2", count: 20)

    /// Writes a catalog clone at `at` (its `.git` holds only what Ornetic reads: HEAD and refs).
    public func writeClone(at dir: URL, marketplace: String, plugins: [CatalogPlugin], pluginRoot: String? = nil,
                           revision: Revision = .looseRef(PluginFixture.commitA)) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        var entries: [JSONValue] = []
        for p in plugins {
            var e: [String: JSONValue] = ["name": .string(p.name)]
            if let s = p.source { e["source"] = s } else {
                e["source"] = .string("./plugins/\(p.name)")
                let pdir = dir.appendingPathComponent("plugins/\(p.name)")
                if p.writeManifest {
                    var m: [String: JSONValue] = ["name": .string(p.name)]
                    if let v = p.version { m["version"] = .string(v) }
                    if let d = p.dependencies { m["dependencies"] = .array(d.map { .string($0) }) }
                    try write(.object(m), to: pdir.appendingPathComponent(".claude-plugin/plugin.json"))
                }
                for (rel, text) in p.files { try writeText(text, to: pdir.appendingPathComponent(rel)) }
                try fm.createDirectory(at: pdir, withIntermediateDirectories: true)
            }
            if let v = p.catalogVersion { e["version"] = .string(v) }
            if let d = p.catalogDependencies { e["dependencies"] = .array(d.map { .string($0) }) }
            entries.append(.object(e))
        }
        var catalog: [String: JSONValue] = ["name": .string(marketplace), "owner": ["name": "Fixture"], "plugins": .array(entries)]
        if let pluginRoot { catalog["metadata"] = ["pluginRoot": .string(pluginRoot)] }
        try write(.object(catalog), to: dir.appendingPathComponent(".claude-plugin/marketplace.json"))
        try setRevision(revision, clone: dir)
    }

    public func setRevision(_ revision: Revision, clone dir: URL) throws {
        let git = dir.appendingPathComponent(".git")
        try? FileManager.default.removeItem(at: git)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(".gcs-sha"))
        switch revision {
        case .looseRef(let sha):
            try writeText("ref: refs/heads/main\n", to: git.appendingPathComponent("HEAD"))
            try writeText(sha + "\n", to: git.appendingPathComponent("refs/heads/main"))
        case .packedRef(let sha):
            try writeText("ref: refs/heads/main\n", to: git.appendingPathComponent("HEAD"))
            try writeText("# pack-refs with: peeled fully-peeled sorted\n\(sha) refs/heads/main\n", to: git.appendingPathComponent("packed-refs"))
        case .detached(let sha):
            try writeText(sha + "\n", to: git.appendingPathComponent("HEAD"))
        case .gcs(let v):
            try writeText(v + "\n", to: dir.appendingPathComponent(".gcs-sha"))
        case .none:
            break
        }
    }

    /// Where Claude keeps an account's clone of `m`.
    public func clonePath(_ m: String, in name: String?) -> URL { pluginsDir(name).appendingPathComponent("marketplaces/\(m)") }

    /// Gives each listed account its own clone of `m` and registers it in `known_marketplaces.json`.
    public func addMarketplace(_ m: String, source: JSONValue, plugins: [CatalogPlugin], to names: [String?], pluginRoot: String? = nil,
                               revision: Revision = .looseRef(PluginFixture.commitA), autoUpdate: Bool? = nil) throws {
        for n in names {
            let clone = clonePath(m, in: n)
            try? FileManager.default.removeItem(at: clone)
            try writeClone(at: clone, marketplace: m, plugins: plugins, pluginRoot: pluginRoot, revision: revision)
            try know(m, in: n, source: source, installLocation: clone.path, autoUpdate: autoUpdate)
        }
    }

    /// Adds or replaces one `known_marketplaces.json` entry.
    public func know(_ m: String, in name: String?, source: JSONValue, installLocation: String?, autoUpdate: Bool? = nil) throws {
        let url = pluginsDir(name).appendingPathComponent("known_marketplaces.json")
        var o = (try? JSONValue.parse(Data(contentsOf: url)))?.objectValue ?? [:]
        var e: [String: JSONValue] = ["source": source, "lastUpdated": "2026-12-01T00:00:00.000Z"]
        if let installLocation { e["installLocation"] = .string(installLocation) }
        if let autoUpdate { e["autoUpdate"] = .bool(autoUpdate) }
        o[m] = .object(e)
        try write(.object(o), to: url)
    }

    // MARK: Install records

    /// Adds a record to `installed_plugins.json` (version 2) and, for user scope, a copy of the plugin under
    /// `plugins/cache/<m>/<name>/<version>` holding `manifest` (when given).
    @discardableResult
    public func install(_ id: String, in name: String?, version: String?, sha: String? = nil, scope: String = "user",
                        projectPath: String? = nil, manifest: JSONValue? = nil, installPath: String? = nil) throws -> String? {
        guard let pid = PluginID(id) else { throw PDError.invalidDefinition(id) }
        let url = pluginsDir(name).appendingPathComponent("installed_plugins.json")
        var root = (try? JSONValue.parse(Data(contentsOf: url)))?.objectValue ?? ["version": .int(2), "plugins": .object([:])]
        var plugins = root["plugins"]?.objectValue ?? [:]
        var list = plugins[id]?.arrayValue ?? []
        var path = installPath
        if path == nil, scope == "user" {
            let dir = pluginsDir(name).appendingPathComponent("cache/\(pid.marketplace)/\(pid.name)/\(version ?? String((sha ?? "unknown").prefix(12)))")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let manifest { try write(manifest, to: dir.appendingPathComponent(".claude-plugin/plugin.json")) }
            path = dir.path
        }
        var e: [String: JSONValue] = ["scope": .string(scope), "installedAt": "2026-12-01T00:00:00.000Z", "lastUpdated": "2026-12-01T00:00:00.000Z"]
        if let version { e["version"] = .string(version) }
        if let sha { e["gitCommitSha"] = .string(sha) }
        if let path { e["installPath"] = .string(path) }
        if let projectPath { e["projectPath"] = .string(projectPath) }
        list.append(.object(e))
        plugins[id] = .array(list)
        root["plugins"] = .object(plugins)
        try write(.object(root), to: url)
        return path
    }

    /// Removes every record of `id`.
    public func uninstall(_ id: String, in name: String?) throws {
        let url = pluginsDir(name).appendingPathComponent("installed_plugins.json")
        guard var root = (try? JSONValue.parse(Data(contentsOf: url)))?.objectValue, var plugins = root["plugins"]?.objectValue else { return }
        plugins[id] = nil
        root["plugins"] = .object(plugins)
        try write(.object(root), to: url)
    }

    // MARK: Files

    public func write(_ v: JSONValue, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(v.prettyString.utf8).write(to: url)
    }

    public func writeText(_ s: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(s.utf8).write(to: url)
    }
}
