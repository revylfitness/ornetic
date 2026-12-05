import Foundation

/// The Plugins page's states, added on top of a demo home (plan §2.12, §2.13). Used by the off-screen UI test,
/// snapshots and the demo app (`PD_PLUGINS=<scene>`).
public enum PluginDemoScene: String, CaseIterable, Sendable {
    /// review and lint are on the shared list, and Default and Work have both at the catalog's version.
    case inSync
    /// Work lacks lint and has an older review.
    case outOfDate
    /// The shared list also has deploy@internal, whose marketplace nobody declared.
    case blocked
    /// Work's review still needs an option entered.
    case needsSetup
    /// An unexpected result stopped plugin sync.
    case halted
    /// The plugin history file has a line that can't be read.
    case historyDamaged
}

/// Writes plugin scenes into a demo home: settings lists, marketplace clones, install records and history lines.
/// Every path is under the demo home and its app folder.
public enum PluginDemo {
    /// When the scene's history lines happened (3 December 2026, 10:30 UTC), so pictures don't change from run to run.
    public static let at = Date(timeIntervalSince1970: 1_796_293_800)
    static let acme = PluginFixture.github("acme/tools")
    static let catalog: [PluginFixture.CatalogPlugin] = [.init("review", version: "1.2.0"), .init("lint", version: "2.0.0")]

    public static func apply(_ scene: PluginDemoScene, env: PDEnvironment) throws {
        precondition(Self.isTemporary(env.home), "plugin scenes are for demo homes only")
        let fx = try PluginFixture(home: env.home)
        var enabled: [String: JSONValue] = ["review@acme": .bool(true), "lint@acme": .bool(true)]
        if scene == .blocked { enabled["deploy@internal"] = .bool(true) }
        try merge(into: fx.sharedSettings, enabled: enabled, declared: ["acme": PluginFixture.declaration(acme)])
        try fx.addMarketplace("acme", source: acme, plugins: catalog, to: [nil, "work"])
        try fx.install("review@acme", in: nil, version: "1.2.0")
        try fx.install("lint@acme", in: nil, version: "2.0.0")
        if scene == .outOfDate {
            try fx.install("review@acme", in: "work", version: "1.1.0")
        } else {
            try fx.install("review@acme", in: "work", version: "1.2.0")
            try fx.install("lint@acme", in: "work", version: "2.0.0")
        }

        let work = try FileOps.strictRealPath(fx.pluginsDir("work"))
        let review = PluginID(name: "review", marketplace: "acme"), lint = PluginID(name: "lint", marketplace: "acme")
        switch scene {
        case .inSync, .outOfDate, .blocked:
            break
        case .needsSetup:
            try PluginJournal.append(env, .setupCheck(PJSetupCheck(plugin: review, memberKey: work, keys: ["region"], unavailable: false)), at: at)
        case .halted:
            try PluginJournal.append(env, .result(haltingResult(lint, member: work)), at: at)
        case .historyDamaged:
            let good = try PluginJournal.encode(.setupCheck(PJSetupCheck(plugin: review, memberKey: work, keys: [], unavailable: false)), at: at)
            // A whole line that isn't JSON, between two good ones: damage, not a torn tail.
            var data = good + Data("\n".utf8)
            data.append(Data("{\"type\":\"result\",\"v\":1,\"at\":\n".utf8))
            data.append(good + Data("\n".utf8))
            try FileManager.default.createDirectory(at: env.pluginJournalFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileOps.atomicWrite(data, to: env.pluginJournalFile)
        }
    }

    /// An install whose read-back didn't match, from a run whose plan file is gone.
    static func haltingResult(_ id: PluginID, member: String) -> PJResult {
        PJResult(attemptId: "a-demo-halt", planId: "pp-demo-halt", stepId: "s1", origin: .auto, kind: .install, memberKey: member,
                 plugin: id, status: .unexpected, reason: PJReason.postcondition)
    }

    /// Adds `enabledPlugins` and `extraKnownMarketplaces` to a settings file, keeping its other keys.
    static func merge(into url: URL, enabled: [String: JSONValue], declared: [String: JSONValue]) throws {
        let real = URL(fileURLWithPath: try FileOps.strictRealPath(url))
        var o = (try? JSONValue.parse(Data(contentsOf: real)))?.objectValue ?? [:]
        o["enabledPlugins"] = .object(enabled)
        o["extraKnownMarketplaces"] = .object(declared)
        try FileOps.atomicWrite(Data(JSONValue.object(o).prettyString.utf8), to: real)
    }

    static func isTemporary(_ home: URL) -> Bool {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let h = home.resolvingSymlinksInPath().path
        return h.hasPrefix(tmp) || h.hasPrefix("/tmp/") || h.hasPrefix("/private/tmp/")
    }
}

/// `claude plugin …` for the demo: install and update write Claude's records the way the CLI does, check and
/// configure answer without changing anything. Only folders under the demo home.
struct DemoPluginCLI {
    let home: URL

    func folder(_ t: ConfigTarget) -> URL {
        switch t {
        case .defaultProfile: return home.appendingPathComponent(".claude")
        case .dir(let u): return u
        }
    }

    func run(_ args: [String], target: ConfigTarget) throws -> ProcessResult {
        guard PluginCommand.isAllowed(args) else { throw PDError.refused(PluginCommand.unsupported) }
        let dir = folder(target)
        guard PluginDemo.isTemporary(dir), dir.resolvingSymlinksInPath().path.hasPrefix(home.resolvingSymlinksInPath().path) else {
            throw PDError.refused("The demo changes plugins in its own home only")
        }
        let plugins = dir.appendingPathComponent("plugins")
        switch (args[1], args[2]) {
        case ("install", let raw):
            guard let id = PluginID(raw), let version = manifestVersion(id, plugins: plugins) else { return failed(raw, "not_found", "Plugin not found") }
            var root = records(plugins)
            try setRecord(&root, id, version: version, plugins: plugins)
            try FileOps.atomicWrite(Data(JSONValue.object(root).prettyString.utf8), to: plugins.appendingPathComponent("installed_plugins.json"))
            return ok(["pluginId": .string(raw)])
        case ("update", let raw):
            guard let id = PluginID(raw), let version = manifestVersion(id, plugins: plugins) else { return failed(raw, "not_found", "Plugin not found") }
            var root = records(plugins)
            let old = root["plugins"]?.objectValue?[raw]?.arrayValue?.first { $0["scope"]?.stringValue == "user" }?["version"]?.stringValue
            guard let old else { return failed(raw, "not_installed", "Not installed") }
            if old == version { return ok(["pluginId": .string(raw), "updateOutcome": "up_to_date"]) }
            try setRecord(&root, id, version: version, plugins: plugins)
            try FileOps.atomicWrite(Data(JSONValue.object(root).prettyString.utf8), to: plugins.appendingPathComponent("installed_plugins.json"))
            return ok(["pluginId": .string(raw), "updateOutcome": "updated", "oldVersion": .string(old), "newVersion": .string(version)])
        case ("configure", let raw):
            let o: JSONValue = ["pluginId": .string(raw), "schema": ["region": ["required": true, "type": "string"]], "unconfigured": [], "inputs": [:]]
            return ProcessResult(status: 0, stdout: o.prettyString + "\n", stderr: "")
        case ("marketplace", _):
            return ProcessResult(status: 0, stdout: "{}\n", stderr: "")
        default:
            return ProcessResult(status: 2, stdout: "", stderr: "Unknown plugin command")
        }
    }

    func ok(_ fields: [String: JSONValue]) -> ProcessResult {
        var o = fields
        o["scope"] = "user"
        o["outcome"] = "ok"
        return ProcessResult(status: 0, stdout: JSONValue.object(o).canonicalString + "\n", stderr: "")
    }

    func failed(_ raw: String, _ code: String, _ message: String) -> ProcessResult {
        let f: JSONValue = ["plugin": .string(raw), "outcome": "failed", "failureCode": .string(code), "message": .string(message)]
        return ProcessResult(status: 1, stdout: f.canonicalString + "\n", stderr: "")
    }

    func manifestVersion(_ id: PluginID, plugins: URL) -> String? {
        let url = plugins.appendingPathComponent("marketplaces/\(id.marketplace)/plugins/\(id.name)/.claude-plugin/plugin.json")
        return (try? JSONValue.parse(Data(contentsOf: url)))?.objectValue?["version"]?.stringValue
    }

    func records(_ plugins: URL) -> [String: JSONValue] {
        (try? JSONValue.parse(Data(contentsOf: plugins.appendingPathComponent("installed_plugins.json"))))?.objectValue
            ?? ["version": .int(2), "plugins": .object([:])]
    }

    /// Replaces `id`'s user record (other scopes stay) and copies its manifest into the cache, as Claude does.
    func setRecord(_ root: inout [String: JSONValue], _ id: PluginID, version: String, plugins: URL) throws {
        let dir = plugins.appendingPathComponent("cache/\(id.marketplace)/\(id.name)/\(version)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        let src = plugins.appendingPathComponent("marketplaces/\(id.marketplace)/plugins/\(id.name)/.claude-plugin/plugin.json")
        if let d = try? Data(contentsOf: src) { try d.write(to: dir.appendingPathComponent(".claude-plugin/plugin.json")) }
        var all = root["plugins"]?.objectValue ?? [:]
        var list = (all[id.description]?.arrayValue ?? []).filter { $0["scope"]?.stringValue != "user" }
        list.append(["scope": "user", "version": .string(version), "installPath": .string(dir.path),
                     "installedAt": "2026-12-04T00:00:00.000Z", "lastUpdated": "2026-12-04T00:00:00.000Z"])
        all[id.description] = .array(list)
        root["plugins"] = .object(all)
    }
}
