import Foundation
@testable import ProfileKit

/// How the fake answers an install or update.
enum PluginReply: Equatable {
    /// One JSON object line.
    case json
    /// A line of plain text, then the JSON object.
    case prefixed
    /// A result naming another plugin.
    case otherId(String)
    /// Plain text only.
    case none
    /// `outcome: failed`, exit 1.
    case failed(code: String, message: String)
    /// No output; the run timed out.
    case timeout
}

/// `claude plugin …` for tests: edits `installed_plugins.json`, the plugin cache and `enabledPlugins` the way the real
/// CLI does, under a throwaway home only.
extension FakeClaude {
    static let secretValue = "SECRET-TOKEN-VALUE"
    static let secretStderr = "SECRET-TOKEN-STDERR"
    static let secretMessage = "SECRET-FAILURE-DETAIL"

    /// A `configure --json` answer: `region` is required and unset, `token` is required and set (its value echoed in
    /// `inputs`), `extra` is optional.
    static let configureSample = """
    {
      "pluginId": "PLUGIN",
      "schema": {
        "region": {"required": true, "type": "string"},
        "token": {"required": true, "sensitive": true, "type": "string"},
        "extra": {"required": false, "type": "string"}
      },
      "unconfigured": ["region", "extra"],
      "inputs": {"token": "\(secretValue)"}
    }
    """

    var pluginCalls: [(args: [String], target: ConfigTarget, lockFD: Int32?)] {
        pluginLock.lock(); defer { pluginLock.unlock() }
        return pluginLog
    }

    func folder(_ t: ConfigTarget) -> URL {
        switch t {
        case .defaultProfile: return home.appendingPathComponent(".claude")
        case .dir(let u): return u
        }
    }

    func runPlugin(_ args: [String], target: ConfigTarget, timeout: TimeInterval, lockFD: Int32?,
                   onSpawn: ((Int32) -> Void)?) throws -> ProcessResult {
        pluginLock.lock(); pluginLog.append((args, target, lockFD)); pluginLock.unlock()
        guard PluginCommand.isAllowed(args) else { throw PDError.refused(PluginCommand.unsupported) }
        if let e = pluginThrows { throw e }
        guard FileOps.exists(configURL(target)) else { throw PDError.precondition("fake: no config at \(configURL(target).path)") }
        beforeSpawn?(args, target)
        onSpawn?(spawnPid)
        let out: ProcessResult
        switch (args[1], args.count > 2 ? args[2] : "") {
        case ("install", _): out = try install(args[2], target: target)
        case ("update", _): out = try update(args[2], target: target)
        case ("configure", _): out = configure(args[2])
        case ("marketplace", "update"):
            checkEffect?()
            out = checkTimedOut ? ProcessResult(status: -1, stdout: "", stderr: "", timedOut: true)
                : ProcessResult(status: checkStatus, stdout: "{}\n", stderr: "")
        default: out = ProcessResult(status: 2, stdout: "", stderr: "fake: unknown plugin command")
        }
        afterEffect?(args, target)
        return out
    }

    // MARK: Answers

    private var effectOn: Bool {
        if let a = applyEffect { return a }
        switch reply {
        case .failed, .timeout: return false
        default: return true
        }
    }

    private func answer(_ id: String, _ fields: [String: JSONValue]) -> ProcessResult {
        var o = fields
        switch reply {
        case .timeout: return ProcessResult(status: -1, stdout: "", stderr: "", timedOut: true)
        case .none: return ProcessResult(status: 0, stdout: "Done.\n", stderr: "")
        case .failed(let code, let message):
            let f: JSONValue = ["plugin": .string(id), "outcome": "failed", "failureCode": .string(code), "message": .string(message)]
            return ProcessResult(status: 1, stdout: f.canonicalString + "\n", stderr: Self.secretStderr)
        case .otherId(let other): o["pluginId"] = .string(other)
        case .json, .prefixed: o["pluginId"] = .string(id)
        }
        o["scope"] = "user"
        o["outcome"] = "ok"
        let line = JSONValue.object(o).canonicalString + "\n"
        return ProcessResult(status: 0, stdout: reply == .prefixed ? "Installing \(id)…\n" + line : line, stderr: "")
    }

    private func configure(_ id: String) -> ProcessResult {
        if configureTimedOut { return ProcessResult(status: -1, stdout: "", stderr: "", timedOut: true) }
        return ProcessResult(status: 0, stdout: configureStdout.replacingOccurrences(of: "PLUGIN", with: id), stderr: Self.secretStderr)
    }

    // MARK: Install and update

    private struct Manifest { var version: String?; var deps: [PluginID] }

    private func manifest(_ id: PluginID, plugins: URL) -> Manifest? {
        let clone = plugins.appendingPathComponent("marketplaces/\(id.marketplace)")
        let url = clone.appendingPathComponent("plugins/\(id.name)/.claude-plugin/plugin.json")
        guard let m = (try? JSONValue.parse(Data(contentsOf: url)))?.objectValue else { return nil }
        let catalog = (try? JSONValue.parse(Data(contentsOf: clone.appendingPathComponent(".claude-plugin/marketplace.json"))))?.objectValue
        let entry = catalog?["plugins"]?.arrayValue?.first { $0["name"]?.stringValue == id.name }
        let deps = (PluginProof.parseDependencies(m["dependencies"], marketplace: id.marketplace) ?? [])
            + (PluginProof.parseDependencies(entry?["dependencies"], marketplace: id.marketplace) ?? [])
        return Manifest(version: m["version"]?.stringValue, deps: Array(Set(deps)).sorted())
    }

    private func readRecords(_ plugins: URL) -> [String: JSONValue] {
        let url = plugins.appendingPathComponent("installed_plugins.json")
        return (try? JSONValue.parse(Data(contentsOf: url)))?.objectValue ?? ["version": .int(2), "plugins": .object([:])]
    }

    private func userRecord(_ root: [String: JSONValue], _ id: PluginID) -> [String: JSONValue]? {
        root["plugins"]?.objectValue?[id.description]?.arrayValue?.first { $0["scope"]?.stringValue == "user" }?.objectValue
    }

    /// Replaces `id`'s user record (other scopes stay) and writes its cache folder.
    private func setRecord(_ root: inout [String: JSONValue], _ id: PluginID, version: String, plugins: URL) throws {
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

    private func writeRecords(_ root: [String: JSONValue], plugins: URL) throws {
        try FileOps.atomicWrite(Data(JSONValue.object(root).prettyString.utf8), to: plugins.appendingPathComponent("installed_plugins.json"))
    }

    /// Turns on each of `ids` that has no list entry, writing through a settings link.
    private func turnOn(_ ids: [PluginID], target: ConfigTarget) throws {
        let link = folder(target).appendingPathComponent("settings.json")
        let real = URL(fileURLWithPath: (try? FileOps.strictRealPath(link)) ?? link.path)
        var o = (try? JSONValue.parse(Data(contentsOf: real)))?.objectValue ?? [:]
        var list = o["enabledPlugins"]?.objectValue ?? [:]
        var changed = false
        for id in ids where list[id.description] == nil {
            list[id.description] = .bool(true)
            changed = true
        }
        guard changed else { return }
        o["enabledPlugins"] = .object(list)
        try FileOps.atomicWrite(Data(JSONValue.object(o).prettyString.utf8), to: real)
    }

    private func install(_ raw: String, target: ConfigTarget) throws -> ProcessResult {
        guard let id = PluginID(raw) else { return answer(raw, [:]) }
        let plugins = folder(target).appendingPathComponent("plugins")
        guard let rootManifest = manifest(id, plugins: plugins) else {
            let f: JSONValue = ["plugin": .string(raw), "outcome": "failed", "failureCode": "not_found", "message": "Plugin not found"]
            return ProcessResult(status: 1, stdout: f.canonicalString + "\n", stderr: "")
        }
        if effectOn {
            var root = readRecords(plugins)
            var turned: [PluginID] = [id]
            try setRecord(&root, id, version: installVersion ?? rootManifest.version ?? "0.0.0", plugins: plugins)
            var queue = rootManifest.deps
            var seen: Set<PluginID> = [id]
            while let d = queue.first {
                queue.removeFirst()
                guard seen.insert(d).inserted, let dm = manifest(d, plugins: plugins) else { continue }
                if userRecord(root, d) == nil {
                    try setRecord(&root, d, version: dm.version ?? "0.0.0", plugins: plugins)
                    turned.append(d)
                }
                queue.append(contentsOf: dm.deps)
            }
            try writeRecords(root, plugins: plugins)
            try turnOn(turned, target: target)
        }
        return answer(raw, [:])
    }

    private func update(_ raw: String, target: ConfigTarget) throws -> ProcessResult {
        guard let id = PluginID(raw) else { return answer(raw, [:]) }
        let plugins = folder(target).appendingPathComponent("plugins")
        var root = readRecords(plugins)
        guard let rec = userRecord(root, id), let m = manifest(id, plugins: plugins) else {
            let f: JSONValue = ["plugin": .string(raw), "outcome": "failed", "failureCode": "not_installed", "message": "Not installed"]
            return ProcessResult(status: 1, stdout: f.canonicalString + "\n", stderr: "")
        }
        let old = rec["version"]?.stringValue
        let new = m.version ?? "0.0.0"
        if updateNoop || old == new {
            return answer(raw, ["updateOutcome": "up_to_date"])
        }
        if effectOn {
            try setRecord(&root, id, version: new, plugins: plugins)
            try writeRecords(root, plugins: plugins)
        }
        var fields: [String: JSONValue] = ["updateOutcome": "updated", "newVersion": .string(new)]
        if let old { fields["oldVersion"] = .string(old) }
        return answer(raw, fields)
    }
}
