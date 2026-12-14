import Foundation

/// Antigravity: global MCP servers live in `<dir>/mcp_config.json` (`~/.gemini/config/mcp_config.json`).
/// Reads and writes JSON directly (atomically at 0600), preserving unrelated keys and servers.
public final class AntigravityBackend: ConfigBackend, @unchecked Sendable {
    public let identity: Identity
    let env: PDEnvironment

    public init(env: PDEnvironment, identity: Identity) {
        self.env = env
        self.identity = identity
    }

    public var file: URL { identity.configFile(home: env.home) }

    public func prepare(planId: String) throws -> URL? {
        guard FileOps.isDirectory(identity.dir) else {
            throw PDError.precondition("Antigravity's folder for \(identity.displayName) isn't there.")
        }
        let cfg = file
        if FileOps.exists(cfg) {
            if case .unreadable(let why) = read().status {
                throw PDError.precondition("\(cfg.lastPathComponent) can't be read (\(why))")
            }
            return try BackupStore.backupConfig(env, identity: identity, planId: planId)
        }
        return nil
    }

    public func read() -> ClaudeConfig {
        guard FileOps.isDirectory(identity.dir) else { return .missing }
        return Self.readFile(file)
    }

    public static func readFile(_ url: URL) -> ClaudeConfig {
        guard FileOps.exists(url) else {
            return ClaudeConfig(status: .ok, mcpServers: [:], account: nil, connectorsEverConnected: [], needsAuth: [],
                                projectServerCount: 0, fileHash: nil)
        }
        guard let data = try? Data(contentsOf: url) else { return ClaudeConfig.unreadable("Can't read file") }
        guard let root = try? JSONValue.parse(data), let obj = root.objectValue else {
            return ClaudeConfig.unreadable("Not valid JSON")
        }
        var servers: [String: JSONValue] = [:]
        if let raw = obj["mcpServers"] {
            guard let m = raw.objectValue else { return ClaudeConfig.unreadable("mcpServers isn't an object") }
            for (name, def) in m { servers[name] = AntigravityServer.toClaude(def) }
        }
        return ClaudeConfig(status: .ok, mcpServers: servers, account: nil, connectorsEverConnected: [], needsAuth: [],
                            projectServerCount: 0, fileHash: Hashing.sha256Hex(data))
    }

    public func entryHashes() -> [String: String] { read().mcpServers.mapValues { Normalizer.hash($0) } }

    public func definition(for op: PlanOp) throws -> JSONValue? {
        if op.kind.isMCP, let ref = op.backupPath {
            let url = URL(fileURLWithPath: ref)
            guard FileOps.exists(url) else {
                throw PDError.precondition("The backup holding \(op.name)'s previous definition has expired")
            }
            guard let d = Self.readFile(url).mcpServers[op.name] else {
                throw PDError.precondition("The backup doesn't contain \(op.name)")
            }
            return d
        }
        return op.newDef
    }

    public func undoReference(name: String, old: JSONValue, planId: String, accountBackup: URL?) throws -> UndoReference {
        UndoReference(masked: Masking.mask(old), backupPath: accountBackup?.path)
    }

    public func add(_ name: String, _ def: JSONValue, op: PlanOp) throws {
        let converted = try translate(def)
        try mutate { servers in servers[name] = converted }
    }

    public func remove(_ name: String, op: PlanOp) throws {
        try mutate { servers in servers[name] = nil }
    }

    public func replace(_ name: String, _ def: JSONValue, old: JSONValue, op: PlanOp) throws {
        let converted = try translate(def)
        try mutate { servers in servers[name] = converted }
    }

    public func same(_ a: JSONValue, _ b: JSONValue) -> Bool { Normalizer.equal(a, b) }

    private func translate(_ def: JSONValue) throws -> JSONValue {
        switch AntigravityServer.fromClaude(def) {
        case .success(let v): return v
        case .failure(let u): throw PDError.invalidDefinition(u.reason)
        }
    }

    private func mutate(_ edit: (inout [String: JSONValue]) -> Void) throws {
        let target = URL(fileURLWithPath: FileOps.realPath(file))
        var rootObj: [String: JSONValue] = [:]
        if FileOps.exists(target) {
            let data = try Data(contentsOf: target)
            guard let parsed = try JSONValue.parse(data).objectValue else {
                throw PDError.invalidJSON("\(file.lastPathComponent) isn't a JSON object")
            }
            rootObj = parsed
        }
        var servers: [String: JSONValue] = [:]
        if let existing = rootObj["mcpServers"] {
            guard let obj = existing.objectValue else {
                throw PDError.invalidJSON("mcpServers in \(file.lastPathComponent) isn't a JSON object")
            }
            servers = obj
        }
        edit(&servers)
        rootObj["mcpServers"] = .object(servers)
        try FileOps.ensureDirectory(target.deletingLastPathComponent(), mode: 0o700)
        try FileOps.atomicWrite(Data((JSONValue.object(rootObj).prettyString + "\n").utf8), to: target, mode: 0o600)
    }
}
