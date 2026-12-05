import Foundation

/// What a step keeps so it can put a server back when it's undone. The journal only ever holds the masked
/// definition; the exact one comes back from the backup at `backupPath`.
public struct UndoReference: Sendable, Equatable {
    public var masked: JSONValue
    public var backupPath: String?
    /// Codex: where the server sat, and its text's fingerprint, so Undo puts back exactly those bytes there.
    public var anchor: [String]?
    public var spanHashBefore: String?
    public init(masked: JSONValue, backupPath: String?, anchor: [String]? = nil, spanHashBefore: String? = nil) {
        self.masked = masked; self.backupPath = backupPath; self.anchor = anchor; self.spanHashBefore = spanHashBefore
    }
}

/// One account's server file, as the plan executor sees it. Servers always go in and come out in Claude's
/// JSON form (for Codex, translated), so the executor, the journal and Undo work the same for every tool.
public protocol ConfigBackend: AnyObject {
    var identity: Identity { get }
    /// The file whose fingerprint goes in the journal.
    var file: URL { get }
    /// Checks before a plan's first server change on this account, plus the account's backup if it keeps one.
    func prepare(planId: String) throws -> URL?
    /// The account's servers, in the form they're compared in.
    func read() -> ClaudeConfig
    /// Each server's fingerprint as written. A server that isn't there has none (`JournalEntry.absent`).
    func entryHashes() -> [String: String]
    /// The definition an op writes: the one kept in its backup when it has one, otherwise `op.newDef`.
    func definition(for op: PlanOp) throws -> JSONValue?
    /// Undo data for a server that's about to be removed or replaced. `accountBackup` is what `prepare` returned.
    func undoReference(name: String, old: JSONValue, planId: String, accountBackup: URL?) throws -> UndoReference
    func add(_ name: String, _ def: JSONValue, op: PlanOp) throws
    func remove(_ name: String, op: PlanOp) throws
    /// Replaces a server. If that fails it puts the old one back when it can, then throws.
    func replace(_ name: String, _ def: JSONValue, old: JSONValue, op: PlanOp) throws
    /// Whether two definitions are the same server.
    func same(_ a: JSONValue, _ b: JSONValue) -> Bool
    /// The op that undoes adding `name`. Worked out before the add, since it's recorded first.
    func addInverse(_ name: String, _ def: JSONValue, op: PlanOp) -> PlanOp
    /// Something worth telling about the last write, once (Codex: "Codex also changed the file").
    func takeNote() -> String?
}

public extension ConfigBackend {
    func entryHash(_ name: String) -> String { entryHashes()[name] ?? JournalEntry.absent }
    func readBack(_ name: String) -> JSONValue? { read().mcpServers[name] }
    func addInverse(_ name: String, _ def: JSONValue, op: PlanOp) -> PlanOp {
        PlanOp(kind: .mcpRemove, identitySlug: identity.slug, name: name)
    }
    func takeNote() -> String? { nil }
}

/// Claude Code: `.claude.json` is read directly and written only through `claude mcp add-json/remove`.
public final class ClaudeBackend: ConfigBackend, @unchecked Sendable {
    public let identity: Identity
    let env: PDEnvironment
    let runner: ClaudeRunning
    let target: ConfigTarget

    public init(env: PDEnvironment, runner: ClaudeRunning, identity: Identity) {
        self.env = env
        self.runner = runner
        self.identity = identity
        self.target = ConfigTarget(identity)
    }

    public var file: URL { identity.configFile(home: env.home) }

    public func prepare(planId: String) throws -> URL? {
        let cfg = file
        guard FileOps.exists(cfg) else { throw PDError.precondition("\(cfg.path) doesn't exist") }
        if case .unreadable(let why) = ClaudeConfig.read(cfg).status { throw PDError.precondition("\(cfg.lastPathComponent) can't be read (\(why))") }
        return try BackupStore.backupConfig(env, identity: identity, planId: planId)
    }

    public func read() -> ClaudeConfig { ClaudeConfig.read(file) }

    public func entryHashes() -> [String: String] { read().mcpServers.mapValues { Normalizer.hash($0) } }

    public func definition(for op: PlanOp) throws -> JSONValue? {
        if op.kind.isMCP, let ref = op.backupPath {
            guard FileOps.exists(URL(fileURLWithPath: ref)) else {
                throw PDError.precondition("The backup holding \(op.name)'s previous definition has expired")
            }
            guard let d = ClaudeConfig.read(URL(fileURLWithPath: ref)).mcpServers[op.name] else {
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
        try runner.runChecked(["mcp", "add-json", name, def.canonicalString, "-s", "user"], target: target)
    }

    public func remove(_ name: String, op: PlanOp) throws {
        let r = try runner.run(["mcp", "remove", name, "-s", "user"], target: target)
        if !r.ok && read().mcpServers[name] != nil {
            throw PDError.cliFailed(command: "claude mcp remove", status: r.status, stderr: r.stderr)
        }
    }

    public func replace(_ name: String, _ def: JSONValue, old: JSONValue, op: PlanOp) throws {
        try remove(name, op: op)
        do {
            try add(name, def, op: op)
        } catch {
            // Put the old one back so the account isn't left without the server.
            try? add(name, old, op: op)
            throw error
        }
    }

    public func same(_ a: JSONValue, _ b: JSONValue) -> Bool { Normalizer.equal(a, b) }
}
