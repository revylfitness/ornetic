import Darwin
import Foundation

public enum GrokPluginOutcome: String, Codable, Sendable {
    case done, noChange, stale, failed, noProgress, interruptedNoEffectObserved
    case targetObservedAfterInterruption, effectObservedUnconfirmed, superseded, needsVerification, partial, unresolved

    public var satisfied: Bool { self == .done || self == .noChange }
    var incident: Bool { self == .partial || self == .unresolved }

    /// Copy.banned-clean outcome sentences.
    public var detail: String {
        switch self {
        case .done: "Applied and verified."
        case .noChange: "The reviewed files already match."
        case .stale: "This account changed since review. Prepare a fresh review."
        case .failed: "The command failed. No change was observed."
        case .noProgress: "The command returned without applying the reviewed change."
        case .interruptedNoEffectObserved: "Interrupted. No change was observed."
        case .targetObservedAfterInterruption: "The reviewed files are present after an interruption. The writer is unknown."
        case .effectObservedUnconfirmed: "The files match, but Grok Build did not confirm success. Review again."
        case .superseded: "Updated by Grok Build or another tool since review."
        case .needsVerification: "A different revision is present. Prepare a fresh review to verify it."
        case .partial: "Unexpected changes were verified. Inspect the affected plugins before resuming."
        case .unresolved: "The result cannot be verified. Inspect this account in Grok Build."
        }
    }
}

public struct GrokPluginReceipt: Codable, Equatable, Sendable, Identifiable {
    public enum AccountIssue: String, Codable, Sendable { case changed, unavailable }
    public let id: String, member: String, market: String
    public let at: Date, outcome: GrokPluginOutcome
    public let observations: [String: String]
    public internal(set) var accountIssue: AccountIssue? = nil
    public var timeLabel: String { outcome.satisfied ? "Verified at" : "Checked at" }
    public var detail: String {
        switch accountIssue {
        case .changed: "The reviewed account folder or its plugin directories were replaced. Its plugin files were not verified."
        case .unavailable: "The reviewed account folder is unavailable. Its plugin files were not verified."
        case nil: outcome.detail
        }
    }
}

enum GPClassify {
    static func outcome(
        before a: GPEvidence, target b: GPEvidence, observed c: GPEvidence?,
        response: String?, interrupted: Bool, ref: String?, coherent: GPImage? = nil
    ) -> GrokPluginOutcome {
        if response == "wrong" { return .partial }
        guard let c else { return .unresolved }
        guard c.config == a.config || c.config == b.config else { return .partial }
        if c == b {
            if c == a { return .noChange }
            if interrupted && response == nil { return .targetObservedAfterInterruption }
            return response == "ok" ? .done : .effectObservedUnconfirmed
        }
        if c == a {
            if interrupted && response == nil { return .interruptedNoEffectObserved }
            return ["ok", "noChange"].contains(response ?? "") ? .noProgress : .failed
        }
        if c.image.head != a.image.head, c.image.head != b.image.head, c.image.head != nil {
            if let ref, CPFiles.pin(ref), ref != c.image.head { return .partial }
            let flags = c.image.installed.mapValues(\.enabled)
            guard flags == b.image.installed.mapValues(\.enabled) || flags == a.image.installed.mapValues(\.enabled) else {
                return .partial
            }
            return coherent == c.image ? .superseded : .needsVerification
        }
        return .partial
    }
}

struct GPEvent: Codable {
    enum Kind: String, Codable { case intent, start, response, result, acknowledge, verified }
    let kind: Kind, plan: String, member: String, market: String
    var pid: Int32?, start: UInt64?, response: String?, receipt: GrokPluginReceipt?, acknowledgment: String?
}

struct GPStore {
    let env: PDEnvironment
    var plans: URL { env.appSupport.appendingPathComponent("grok-plugin-plans") }
    var journal: URL { env.appSupport.appendingPathComponent("grok-plugin-journal.jsonl") }
    var journalHead: URL { env.appSupport.appendingPathComponent("grok-plugin-journal-head.json") }

    static func encode<T: Encodable>(_ x: T) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(x)
    }

    /// Validates Ornetic's staging directory against all four tools' protected homes.
    func validateSupport(members: [GrokPluginMember]) throws {
        var u = env.appSupport
        var missing = [String]()
        while try CPFiles.info(u) == nil, u.path != "/" {
            missing.append(u.lastPathComponent)
            u.deleteLastPathComponent()
        }
        var actual = try CPFiles.canonical(u)
        for part in missing.reversed() { actual.appendPathComponent(part) }
        let protected = members.map(\.home)
            + [env.defaultFolder, env.defaultCodexHome, env.defaultGrokHome, env.defaultAntigravityHome]
            + ProfileScanner.candidateFolders(home: env.home)
            + ProfileScanner.codexCandidateFolders(home: env.home)
            + ProfileScanner.grokCandidateFolders(home: env.home)
        for path in protected.compactMap({ try? CPFiles.canonical($0) }) {
            try cpRequire(
                actual.path != path.path && !actual.path.hasPrefix(path.path + "/")
                    && !path.path.hasPrefix(actual.path + "/"),
                "Ornetic's staging folder overlaps an account.")
        }
        if let st = try CPFiles.info(env.appSupport) {
            try cpRequire(st.st_uid == getuid() && st.st_mode & S_IFMT == S_IFDIR, "Ornetic's data folder is unsafe.")
        }
    }

    /// Dedicated Grok Build plugin history key (`grok-plugin-fingerprint.key`).
    /// Checks ONLY Grok's own files so pre-existing Claude or Codex history never blocks first key creation.
    func key(create: Bool = false) throws -> Data {
        let existing =
            try CPFiles.info(journal) != nil || CPFiles.info(journalHead) != nil || !CPFiles.children(plans).isEmpty
        if create { try FileOps.ensureDirectory(env.appSupport) }
        guard let k = PluginFingerprintKey.load(at: env.grokPluginFingerprintKey, create: create && !existing),
              try CPFiles.data(env.grokPluginFingerprintKey, limit: 32) == k
        else { throw CPError.refused("The Grok Build plugin history key is missing or unreadable.") }
        return k
    }

    func folder(_ id: String) throws -> URL {
        try cpRequire(GrokPluginPlan.isID(id), "Invalid Grok Build review ID.")
        return try CPFiles.path(env.appSupport, "grok-plugin-plans/" + id)
    }

    private struct Envelope: Codable { var v: Int, previous: String, payload: Data, mac: String }

    private func pack<T: Encodable>(_ value: T, key: Data, previous: String) throws -> Data {
        let data = try Self.encode(value)
        return try Self.encode(
            Envelope(
                v: 1, previous: previous, payload: data,
                mac: Hashing.hmacHex(key: key, previous + ":" + data.base64EncodedString())))
    }

    private func unpack<T: Decodable>(_ type: T.Type, _ data: Data, key: Data, previous: String) throws -> T {
        guard let o = try JSONValue.parse(data).objectValue, Set(o.keys) == ["v", "previous", "payload", "mac"] else {
            throw CPError.refused("Grok Build plugin history is damaged.")
        }
        let e = try JSONDecoder().decode(Envelope.self, from: data)
        try cpRequire(
            e.v == 1 && e.previous == previous
                && e.mac == Hashing.hmacHex(key: key, previous + ":" + e.payload.base64EncodedString()),
            "Grok Build plugin history or review evidence is damaged.")
        return try JSONDecoder().decode(type, from: e.payload)
    }

    func save(_ plan: GrokPluginPlan, key: Data) throws {
        let f = try folder(plan.id).appendingPathComponent("plan.json")
        try cpRequire(try FileOps.writeOnce(pack(plan, key: key, previous: plan.id), to: f), "Review already exists.")
    }

    func load(_ id: String) throws -> GrokPluginPlan {
        let path = try CPFiles.path(folder(id), "plan.json")
        let p = try unpack(GrokPluginPlan.self, CPFiles.data(path), key: key(), previous: id)
        try cpRequire(p.v == 1 && p.id == id, "Unsupported Grok Build plugin review.")
        return p
    }

    func events() throws -> [GPEvent] { try records().0 }

    private func records() throws -> ([GPEvent], String, Data?) {
        let genesis = "grok-plugin-journal-v1"
        let present = try CPFiles.info(journal) != nil
        guard try CPFiles.info(journalHead) != nil else {
            try cpRequire(!present, "Grok Build plugin history has lost its checkpoint.")
            return ([], genesis, nil)
        }
        let d = try present ? CPFiles.data(journal, limit: 16 * 1024 * 1024) : Data()
        let k = try key()
        try cpRequire(d.isEmpty || d.last == 10, "Grok Build plugin history is incomplete.")
        var previous = genesis
        var events = [GPEvent]()
        for line in d.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
            let data = Data(line)
            events.append(try unpack(GPEvent.self, data, key: k, previous: previous))
            previous = Hashing.sha256Hex(data)
        }
        let tip = try CPFiles.data(journalHead)
        let expected = Hashing.sha256Hex(tip)
        if previous == expected { return (events, previous, nil) }
        let pending = try unpack(GPEvent.self, tip, key: k, previous: previous)
        events.append(pending)
        return (events, expected, tip)
    }

    func append(_ event: GPEvent) throws {
        let (_, previous, pending) = try records()
        if let pending { try FileOps.appendLine(pending, to: journal, ownedRegular: true) }
        let next = try pack(event, key: key(), previous: previous)
        let tmp = env.appSupport.appendingPathComponent(".grok-tip-" + UUID().uuidString)
        try cpRequire(try FileOps.writeOnce(next, to: tmp), "Could not seal the history checkpoint.")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try cpRequire(rename(tmp.path, journalHead.path) == 0, "Could not replace the history checkpoint.")
        let parent = open(env.appSupport.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw CPError.refused("Could not open the private history directory.") }
        defer { close(parent) }
        try cpRequire(fsync(parent) == 0, "Could not save the history checkpoint.")
        try FileOps.appendLine(next, to: journal, ownedRegular: true)
    }

    static func activeIncidents(_ events: [GPEvent], member: String) -> [GrokPluginReceipt] {
        let scoped = events.filter { $0.member == member }
        let ack = Set(scoped.filter { $0.kind == .acknowledge }.compactMap(\.acknowledgment))
        return scoped.compactMap(\.receipt).filter { $0.outcome.incident && !ack.contains(Self.token($0)) }
    }

    static func token(_ receipt: GrokPluginReceipt) -> String { Hashing.sha256Hex((try? encode(receipt)) ?? Data()) }

    func gate(member: String, market: String, allowVerification: Bool = false) throws {
        let es = try events().filter { $0.member == member }
        try cpRequire(Self.activeIncidents(es, member: member).isEmpty, "This account has an unacknowledged incident.")
        let ended = Set(es.filter { $0.kind == .result }.map(\.plan))
        try cpRequire(
            es.allSatisfy { $0.kind != .intent || ended.contains($0.plan) },
            "An interrupted operation needs read-only recovery.")
        if !allowVerification {
            let resolved = Set(es.filter { $0.kind == .verified }.map(\.plan))
            try cpRequire(
                !es.contains {
                    $0.market == market && $0.receipt?.outcome == .needsVerification && !resolved.contains($0.plan)
                }, "This marketplace requires fresh verification.")
        }
    }
}
