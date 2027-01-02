import Foundation
@testable import ProfileKit

/// A throwaway home directory with Claude-like profile folders.
final class TestHome {
    let root: URL
    let env: PDEnvironment

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-test-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var env = PDEnvironment(home: root, appSupport: root.appendingPathComponent("AppSupport"))
        env.codexSystemConfig = root.appendingPathComponent("etc/codex/config.toml")
        env.grokSystemConfig = root.appendingPathComponent("etc/grok/config.toml")
        self.env = env
        try env.ensureAppDirs()
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var defaultIdentity: Identity { Identity(slug: "default", dir: env.defaultFolder, isDefault: true, displayName: "Default") }

    /// Writes `~/.claude.json` (default) or `~/.claude_<name>/.claude.json`.
    @discardableResult
    func makeProfile(_ name: String?, servers: [String: JSONValue] = [:], extra: [String: JSONValue] = [:], settings: JSONValue? = nil) throws -> Identity {
        var obj = extra
        if !servers.isEmpty { obj["mcpServers"] = .object(servers) }
        let identity: Identity
        if let name {
            let dir = root.appendingPathComponent(".claude_\(name)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            identity = Identity(slug: Slug.sanitize(name), dir: dir, isDefault: false, displayName: name)
        } else {
            try FileManager.default.createDirectory(at: env.defaultFolder, withIntermediateDirectories: true)
            identity = defaultIdentity
        }
        try writeJSON(.object(obj), to: identity.configFile(home: root))
        if let settings { try writeJSON(settings, to: identity.dir.appendingPathComponent("settings.json")) }
        return identity
    }

    func writeJSON(_ v: JSONValue, to url: URL) throws {
        try FileOps.atomicWrite(Data(v.canonicalString.utf8), to: url)
    }

    func servers(_ i: Identity) -> [String: JSONValue] { ClaudeConfig.read(i.configFile(home: root)).mcpServers }

    func scan(probes: Probes = .none) -> MachineScan {
        var reg = Registry()
        return MachineScan.run(env, registry: &reg, probes: probes)
    }
}

/// Stands in for the `claude` binary. Edits `.claude.json` the way `claude mcp` does,
/// records every call, and can be told to fail.
final class FakeClaude: ClaudeRunning, @unchecked Sendable {
    let home: URL
    private let lock = NSLock()
    private(set) var calls: [(args: [String], target: ConfigTarget)] = []
    /// Server names whose add-json should fail.
    var failAdd: Set<String> = []
    /// Server names whose remove should fail.
    var failRemove: Set<String> = []
    /// Add "type": "stdio" when missing, like the real CLI does.
    var addsStdioType = true

    // Plugin commands (see FakePluginCLI.swift).
    let pluginLock = NSLock()
    var pluginLog: [(args: [String], target: ConfigTarget, lockFD: Int32?)] = []
    /// What `onSpawn` reports. Above the macOS pid limit, so never a live process.
    var spawnPid: Int32 = 99_999_999
    var pluginThrows: Error?
    var reply: PluginReply = .json
    /// nil: change files unless the reply is a failure or a timeout.
    var applyEffect: Bool?
    /// Install writes this version for the root instead of the manifest's.
    var installVersion: String?
    /// Update answers `up_to_date` and changes nothing.
    var updateNoop = false
    var beforeSpawn: (([String], ConfigTarget) -> Void)?
    var afterEffect: (([String], ConfigTarget) -> Void)?
    var checkStatus: Int32 = 0
    var checkTimedOut = false
    var checkEffect: (() -> Void)?
    var configureStdout = FakeClaude.configureSample
    var configureTimedOut = false

    init(home: URL) { self.home = home }

    func configURL(_ t: ConfigTarget) -> URL {
        switch t {
        case .defaultProfile: return home.appendingPathComponent(".claude.json")
        case .dir(let u): return u.appendingPathComponent(".claude.json")
        }
    }

    func version() -> String? { "9.9.9-fake" }

    var allArgs: [[String]] { lock.lock(); defer { lock.unlock() }; return calls.map(\.args) }

    func run(_ args: [String], target: ConfigTarget, allowCreate: Bool, timeout: TimeInterval) throws -> ProcessResult {
        lock.lock(); calls.append((args, target)); lock.unlock()
        let url = configURL(target)
        if !allowCreate && !FileOps.exists(url) { throw PDError.precondition("fake: no config at \(url.path)") }
        var root = (try? JSONValue.parse(Data(contentsOf: url)))?.objectValue ?? [:]
        var servers = root["mcpServers"]?.objectValue ?? [:]
        func done(_ status: Int32, _ err: String = "") throws -> ProcessResult {
            if status == 0 {
                root["mcpServers"] = .object(servers)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(JSONValue.object(root).canonicalString.utf8).write(to: url)
            }
            return ProcessResult(status: status, stdout: "", stderr: err, timedOut: false)
        }
        switch Array(args.prefix(2)) {
        case ["mcp", "add-json"]:
            let name = args[2]
            if failAdd.contains(name) { return try done(1, "fake: add failed for \(name)") }
            if servers[name] != nil { return try done(1, "MCP server \(name) already exists in user config") }
            guard var def = (try? JSONValue.parse(args[3]))?.objectValue else { return try done(1, "Invalid JSON") }
            if addsStdioType, def["type"] == nil, def["command"] != nil { def["type"] = "stdio" }
            if def["command"] == nil && def["url"] == nil { return try done(1, "Invalid configuration: command or url required") }
            servers[name] = .object(def)
            return try done(0)
        case ["mcp", "remove"]:
            let name = args[2]
            if failRemove.contains(name) { return try done(1, "fake: remove failed") }
            guard servers[name] != nil else { return try done(1, "No MCP server found with name: \(name)") }
            servers[name] = nil
            return try done(0)
        default:
            return ProcessResult(status: 0, stdout: "", stderr: "", timedOut: false)
        }
    }
}

extension JSONValue {
    static func stdio(_ command: String, args: [String] = [], env: [String: String] = [:]) -> JSONValue {
        var o: [String: JSONValue] = ["command": .string(command)]
        if !args.isEmpty { o["args"] = .array(args.map { .string($0) }) }
        if !env.isEmpty { o["env"] = .object(env.mapValues { .string($0) }) }
        return .object(o)
    }

    static func http(_ url: String, headers: [String: String] = [:]) -> JSONValue {
        var o: [String: JSONValue] = ["type": "http", "url": .string(url)]
        if !headers.isEmpty { o["headers"] = .object(headers.mapValues { .string($0) }) }
        return .object(o)
    }
}
