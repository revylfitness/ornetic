import Foundation

// The plugin journal, `plugin-journal.jsonl` (plan §2.7.2, §2.7.3). One JSON object per line, appended under the app
// lock. Plan status, halt, backoff, setup and check state are all derived from it; there's no other state file.
// Nothing here ever holds CLI output, option values or marketplace declarations.

// MARK: - Lines

/// A user-scope record as the journal keeps it.
public struct PJRecord: Codable, Hashable, Sendable {
    public var version: String?
    public var commit: String?
    public init(version: String?, commit: String?) { self.version = version; self.commit = commit }
    public init(_ r: PluginRecord) { version = r.version; commit = r.gitCommitSha }
    public var record: PluginRecord { PluginRecord(version: version, gitCommitSha: commit) }
}

/// One node of the reviewed closure: enough to judge "at the target" later.
public struct PJNode: Codable, Hashable, Sendable {
    public var id: PluginID
    public var kind: ProofNode.Kind
    public var target: ProofNode.Target
    public init(id: PluginID, kind: ProofNode.Kind, target: ProofNode.Target) { self.id = id; self.kind = kind; self.target = target }
    public init(_ n: ProofNode) { id = n.id; kind = n.kind; target = n.target }
    public func isAtTarget(_ r: PJRecord) -> Bool { PluginVersions.isAtTarget(r.record, target: target, kind: kind) }
}

/// Written just before a command starts.
public struct PJIntent: Codable, Hashable, Sendable {
    public var attemptId: String
    public var planId: String
    public var stepId: String
    public var origin: PluginPlan.Origin
    public var kind: PluginPlan.Kind
    public var memberKey: String
    public var folderID: DirIdentity
    public var pluginsID: DirIdentity?
    public var settingsPath: String
    public var plugin: PluginID
    /// This member's user records before the run.
    public var preRecords: [String: PJRecord]
    /// The checkpoint the run started from.
    public var settingsView: SettingsView
    public var target: ProofNode.Target
    public var rootKind: ProofNode.Kind
    /// Every node of the closure, root included.
    public var closure: [PJNode]
    /// The run-time allowed delta: reviewed entries not already on in the checkpoint.
    public var allowedDelta: [PluginID]
    /// Absent dependencies the user agreed to turn on, and the reader names shown. Always empty for automatic runs.
    public var consentIds: [PluginID]
    public var consentReaders: [String]

    public var root: PJNode { PJNode(id: plugin, kind: rootKind, target: target) }
}

public struct PJStarted: Codable, Hashable, Sendable {
    public var attemptId: String
    public var pid: Int32
    /// From `proc_pidinfo`; tells a reused pid apart.
    public var startTime: UInt64
    public init(attemptId: String, pid: Int32, startTime: UInt64) { self.attemptId = attemptId; self.pid = pid; self.startTime = startTime }
}

public enum PJStatus: String, Codable, Hashable, Sendable {
    case done, noChange, stale, failed, unexpected, unresolved
    /// Halting results stop every plugin change until cleared.
    public var isHalting: Bool { self == .unexpected || self == .unresolved }
}

/// Reason codes kept in `result` lines.
public enum PJReason {
    // stale
    public static let folderChanged = "folderChanged"
    public static let keyMissing = "keyMissing"
    public static let settingsUnreadable = "settingsUnreadable"
    public static let settingsChanged = "settingsChanged"
    public static let proofChanged = "proofChanged"
    // failed
    public static let folderNotSetUp = "folderNotSetUp"
    public static let notRun = "notRun"
    public static let timeout = "timeout"
    public static let cliFailed = "cliFailed"
    public static let noResult = "noResult"
    public static let didNotUpdate = "didNotUpdate"
    public static let noEffect = "noEffect"
    // unexpected / unresolved
    public static let otherId = "otherId"
    public static let unreadable = "unreadable"
    public static let postcondition = "postcondition"
    public static let journalWrite = "journalWrite"
}

/// What the read-back saw change, by ID.
public struct PJEffects: Codable, Hashable, Sendable {
    public var added: [PluginID]
    public var changed: [PluginID]
    public var listChanged: [String]
    public init(added: [PluginID] = [], changed: [PluginID] = [], listChanged: [String] = []) {
        self.added = added; self.changed = changed; self.listChanged = listChanged
    }
}

public struct PJResult: Codable, Hashable, Sendable {
    public var attemptId: String
    public var planId: String
    public var stepId: String
    public var origin: PluginPlan.Origin
    public var kind: PluginPlan.Kind
    public var memberKey: String
    public var plugin: PluginID
    public var status: PJStatus
    public var reason: String?
    public var effects: PJEffects?
    public var exit: Int32?
    public var failureCode: String?
    public var cliOutcome: String?
    public var updateOutcome: String?
    public var oldVersion: String?
    public var newVersion: String?
    /// The settings view after the step: the next step's checkpoint.
    public var settingsAfter: SettingsView?
    /// A fixed sentence, never CLI text.
    public var note: String?

    public init(attemptId: String, planId: String, stepId: String, origin: PluginPlan.Origin, kind: PluginPlan.Kind, memberKey: String,
                plugin: PluginID, status: PJStatus, reason: String? = nil, effects: PJEffects? = nil, exit: Int32? = nil,
                failureCode: String? = nil, cliOutcome: String? = nil, updateOutcome: String? = nil, oldVersion: String? = nil,
                newVersion: String? = nil, settingsAfter: SettingsView? = nil, note: String? = nil) {
        self.attemptId = attemptId; self.planId = planId; self.stepId = stepId; self.origin = origin; self.kind = kind
        self.memberKey = memberKey; self.plugin = plugin; self.status = status; self.reason = reason; self.effects = effects
        self.exit = exit; self.failureCode = failureCode; self.cliOutcome = cliOutcome; self.updateOutcome = updateOutcome
        self.oldVersion = oldVersion; self.newVersion = newVersion; self.settingsAfter = settingsAfter; self.note = note
    }
}

public struct PJSetupCheck: Codable, Hashable, Sendable {
    public var plugin: PluginID
    public var memberKey: String
    /// Required option key names still unset. Nil when `unavailable`.
    public var keys: [String]?
    public var unavailable: Bool
    public init(plugin: PluginID, memberKey: String, keys: [String]?, unavailable: Bool) {
        self.plugin = plugin; self.memberKey = memberKey; self.keys = keys; self.unavailable = unavailable
    }
}

public struct PJCheckIntent: Codable, Hashable, Sendable {
    public var attemptId: String
    public var memberKey: String
    public var marketplace: String
    public var sourceDigest: String?
    public var revisionBefore: CloneRevision?
    public var settingsView: SettingsView
    /// Every group member's user records: member key → plugin ID → record.
    public var records: [String: [String: PJRecord]]
}

public struct PJCheck: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable { case ok, failed, unexpected }
    public var attemptId: String
    public var memberKey: String
    public var marketplace: String
    public var sourceDigest: String?
    public var status: Status
    /// `exit <n>`, `timeout`, `interrupted`, or nil.
    public var code: String?
    public var revisionBefore: CloneRevision?
    public var revisionAfter: CloneRevision?
}

public struct PJCancel: Codable, Hashable, Sendable {
    public var planId: String
    public init(planId: String) { self.planId = planId }
}

public struct PJHaltCleared: Codable, Hashable, Sendable {
    public var attemptIds: [String]
    public init(attemptIds: [String]) { self.attemptIds = attemptIds }
}

public enum PJEntry: Hashable, Sendable {
    case intent(PJIntent)
    case started(PJStarted)
    case result(PJResult)
    case setupCheck(PJSetupCheck)
    case checkIntent(PJCheckIntent)
    case check(PJCheck)
    case cancel(PJCancel)
    case haltCleared(PJHaltCleared)

    public var type: String {
        switch self {
        case .intent: "intent"
        case .started: "started"
        case .result: "result"
        case .setupCheck: "setupCheck"
        case .checkIntent: "checkIntent"
        case .check: "check"
        case .cancel: "cancel"
        case .haltCleared: "haltCleared"
        }
    }
}

public struct PJLine: Hashable, Sendable {
    public var at: Date
    public var entry: PJEntry
    public init(at: Date, entry: PJEntry) { self.at = at; self.entry = entry }
}

// MARK: - Reading and writing

public enum PluginJournal {
    public enum Read: Sendable {
        case ok([PJLine])
        case damaged
    }

    public static let damagedMessage = "Ornetic's plugin history can't be read. Start a new history file to continue."
    public static let haltedMessage = "Plugin sync stopped after an unexpected result. Check the plugins it names, then resume plugin sync."
    public static let recordFailedMessage = "Couldn't record the change"

    /// Written after a torn last line, so a reader can tell that line from damage.
    static let tornMarker = Data(#"{"type":"torn","v":1}"#.utf8)

    static let atFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    static func formatAt(_ d: Date) -> String { atFormat.format(d) }

    static func parseAt(_ s: String) -> Date? {
        (try? atFormat.parse(s)) ?? (try? Date.ISO8601FormatStyle().parse(s))
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    /// One line: the entry's fields plus `v`, `type` and `at`, as canonical JSON.
    public static func encode(_ entry: PJEntry, at: Date) throws -> Data {
        let body: Data
        switch entry {
        case .intent(let x): body = try encoder.encode(x)
        case .started(let x): body = try encoder.encode(x)
        case .result(let x): body = try encoder.encode(x)
        case .setupCheck(let x): body = try encoder.encode(x)
        case .checkIntent(let x): body = try encoder.encode(x)
        case .check(let x): body = try encoder.encode(x)
        case .cancel(let x): body = try encoder.encode(x)
        case .haltCleared(let x): body = try encoder.encode(x)
        }
        guard case .object(var o) = try JSONValue.parse(body) else { throw PDError.invalidJSON("plugin journal line") }
        o["v"] = .int(1)
        o["type"] = .string(entry.type)
        o["at"] = .string(formatAt(at))
        return Data(JSONValue.object(o).canonicalString.utf8)
    }

    /// Appends one line (`O_APPEND`, full length, `fsync`). Callers hold the app lock.
    public static func append(_ env: PDEnvironment, _ entry: PJEntry, at: Date) throws {
        try FileOps.appendLine(try encode(entry, at: at), to: env.pluginJournalFile, tornMarker: tornMarker)
    }

    /// A missing file is an empty history. A file that can't be read, or holds a damaged line, is `damaged`.
    public static func read(_ env: PDEnvironment) -> Read {
        let url = env.pluginJournalFile
        guard FileOps.entryExists(url) else { return .ok([]) }
        guard !FileOps.isSymlink(url), let data = try? Data(contentsOf: url) else { return .damaged }
        return parse(data)
    }

    public static func parse(_ data: Data) -> Read {
        let endsWithNewline = data.last == 0x0A
        let segments = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        let dec = JSONDecoder()
        var out: [PJLine] = []
        for (i, seg) in segments.enumerated() {
            let isTail = i == segments.count - 1
            if isTail && endsWithNewline { break }
            let raw = Data(seg)
            if raw.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { continue }
            guard let value = try? JSONValue.parse(raw) else {
                if isTail { continue } // torn last line
                if i + 1 < segments.count, isTornMarker(Data(segments[i + 1])) { continue }
                return .damaged
            }
            guard let o = value.objectValue else { return .damaged }
            guard case .int(1)? = o["v"], let type = o["type"]?.stringValue else { continue }
            func decode<T: Decodable>(_ t: T.Type) throws -> T { try dec.decode(t, from: raw) }
            let entry: PJEntry
            do {
                switch type {
                case "intent": entry = .intent(try decode(PJIntent.self))
                case "started": entry = .started(try decode(PJStarted.self))
                case "result": entry = .result(try decode(PJResult.self))
                case "setupCheck": entry = .setupCheck(try decode(PJSetupCheck.self))
                case "checkIntent": entry = .checkIntent(try decode(PJCheckIntent.self))
                case "check": entry = .check(try decode(PJCheck.self))
                case "cancel": entry = .cancel(try decode(PJCancel.self))
                case "haltCleared": entry = .haltCleared(try decode(PJHaltCleared.self))
                default: continue // newer builds' types, and torn markers
                }
            } catch { return .damaged }
            guard let at = o["at"]?.stringValue.flatMap(parseAt) else { return .damaged }
            out.append(PJLine(at: at, entry: entry))
        }
        return .ok(out)
    }

    static func isTornMarker(_ d: Data) -> Bool {
        guard let o = (try? JSONValue.parse(d))?.objectValue else { return false }
        return o["type"]?.stringValue == "torn"
    }

    /// Keeps the old file as `plugin-journal-<timestamp>.jsonl` and starts an empty history. Callers hold the lock.
    @discardableResult
    public static func startNewLocked(_ env: PDEnvironment, now: Date) throws -> URL? {
        let url = env.pluginJournalFile
        guard FileOps.entryExists(url) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = f.string(from: now)
        var dest = env.appSupport.appendingPathComponent("plugin-journal-\(stamp).jsonl")
        var n = 2
        while FileOps.entryExists(dest) {
            dest = env.appSupport.appendingPathComponent("plugin-journal-\(stamp)-\(n).jsonl")
            n += 1
        }
        guard rename(url.path, dest.path) == 0 else {
            throw PDError.io("Couldn't keep the old plugin history: \(String(cString: strerror(errno)))")
        }
        return dest
    }
}

// MARK: - Derived state

public struct PluginHistory: Sendable {
    public enum StepState: String, Hashable, Sendable {
        case pending, running, finished, failed, stale, halted, acknowledged
        /// Pending, running or retryable failed.
        public var isOutstanding: Bool { self == .pending || self == .running || self == .failed }
        /// What an apply may run.
        public var isRunnable: Bool { self == .pending || self == .failed }
    }

    public enum PlanStatus: String, Hashable, Sendable { case running, applied, cancelled, expired, pending, failed, partial }

    /// One halting result or check.
    public struct Halt: Hashable, Sendable {
        public var attemptId: String
        public var memberKey: String
        public var plugin: PluginID?
        public var marketplace: String?
        public var reason: String?
        public var at: Date
    }

    public struct CheckKey: Hashable, Sendable {
        public var member: String
        public var marketplace: String
        public init(member: String, marketplace: String) { self.member = member; self.marketplace = marketplace }
    }

    struct StepKey: Hashable { var planId: String; var stepId: String }

    public let lines: [PJLine]
    private var newestStepLine: [StepKey: PJEntry] = [:]
    private var resultByAttempt: [String: PJResult] = [:]
    private var checkByAttempt: [String: PJCheck] = [:]
    private var startedByAttempt: [String: PJStarted] = [:]
    private var cleared: Set<String> = []
    private var cancelledPlans: Set<String> = []
    public private(set) var halting: [Halt] = []
    public private(set) var setup: [PairKey: PJSetupCheck] = [:]
    public private(set) var checks: [CheckKey: (at: Date, check: PJCheck)] = [:]

    public init(_ lines: [PJLine] = []) {
        self.lines = lines
        for line in lines {
            switch line.entry {
            case .intent(let i): newestStepLine[StepKey(planId: i.planId, stepId: i.stepId)] = line.entry
            case .result(let r):
                newestStepLine[StepKey(planId: r.planId, stepId: r.stepId)] = line.entry
                resultByAttempt[r.attemptId] = r
            case .started(let s): startedByAttempt[s.attemptId] = s
            case .setupCheck(let s): setup[PairKey(member: s.memberKey, plugin: s.plugin)] = s
            case .check(let c):
                checkByAttempt[c.attemptId] = c
                checks[CheckKey(member: c.memberKey, marketplace: c.marketplace)] = (line.at, c)
            case .checkIntent: break
            case .cancel(let c): cancelledPlans.insert(c.planId)
            case .haltCleared(let h): cleared.formUnion(h.attemptIds)
            }
        }
        for line in lines {
            switch line.entry {
            case .result(let r) where r.status.isHalting && !cleared.contains(r.attemptId):
                halting.append(Halt(attemptId: r.attemptId, memberKey: r.memberKey, plugin: r.plugin, marketplace: nil, reason: r.reason, at: line.at))
            case .check(let c) where c.status == .unexpected && !cleared.contains(c.attemptId):
                halting.append(Halt(attemptId: c.attemptId, memberKey: c.memberKey, plugin: nil, marketplace: c.marketplace, reason: "check", at: line.at))
            default: break
            }
        }
    }

    public static func load(_ env: PDEnvironment) -> PluginHistory? {
        if case .ok(let lines) = PluginJournal.read(env) { return PluginHistory(lines) }
        return nil
    }

    // MARK: Steps and plans

    public func stepState(_ planId: String, _ stepId: String) -> StepState {
        switch newestStepLine[StepKey(planId: planId, stepId: stepId)] {
        case nil: return .pending
        case .intent?: return .running
        case .result(let r)?:
            switch r.status {
            case .done, .noChange: return .finished
            case .failed: return .failed
            case .stale: return .stale
            case .unexpected, .unresolved: return cleared.contains(r.attemptId) ? .acknowledged : .halted
            }
        default: return .pending
        }
    }

    /// The newest result for a step, if any.
    public func lastResult(_ planId: String, _ stepId: String) -> PJResult? {
        if case .result(let r)? = newestStepLine[StepKey(planId: planId, stepId: stepId)] { return r }
        return nil
    }

    public func isCancelled(_ planId: String) -> Bool { cancelledPlans.contains(planId) }

    public func status(_ plan: PluginPlan, now: Date) -> PlanStatus {
        let states = plan.steps.map { stepState(plan.id, $0.stepId) }
        if states.contains(.running) { return .running }
        if states.allSatisfy({ $0 == .finished }) { return .applied }
        if isCancelled(plan.id) { return .cancelled }
        if plan.isExpired(now: now), states.contains(where: \.isOutstanding) { return .expired }
        if states.allSatisfy({ $0 == .pending }) { return .pending }
        if !states.contains(where: { $0 == .finished || $0 == .acknowledged }), !states.contains(.pending) { return .failed }
        return .partial
    }

    /// Whether the plan, unexpired and uncancelled, still has an outstanding step for this pair.
    public func hasOutstanding(_ plan: PluginPlan, pair: PairKey, now: Date) -> Bool {
        guard !isCancelled(plan.id), !plan.isExpired(now: now) else { return false }
        return plan.steps.contains { $0.memberKey == pair.member && $0.plugin == pair.plugin && stepState(plan.id, $0.stepId).isOutstanding }
    }

    // MARK: Halt

    public var isHalted: Bool { !halting.isEmpty }

    // MARK: Running attempts

    /// Intents with no result: a command may still be going, or Ornetic stopped mid-step.
    public var runningIntents: [PJIntent] {
        lines.compactMap { if case .intent(let i) = $0.entry, resultByAttempt[i.attemptId] == nil { return i } else { return nil } }
    }

    public var runningChecks: [PJCheckIntent] {
        lines.compactMap { if case .checkIntent(let c) = $0.entry, checkByAttempt[c.attemptId] == nil { return c } else { return nil } }
    }

    public func started(_ attemptId: String) -> PJStarted? { startedByAttempt[attemptId] }

    // MARK: Plan effects

    /// Effects earlier `done` steps of this plan recorded: list entries turned on anywhere in the group (the settings
    /// file is shared), and records added on this member.
    public func priorEffects(_ planId: String, memberKey: String) -> PriorEffects {
        var p = PriorEffects()
        for line in lines {
            guard case .result(let r) = line.entry, r.planId == planId, r.status == .done, let e = r.effects else { continue }
            p.listOn.formUnion(e.listChanged.compactMap(PluginID.init))
            if r.memberKey == memberKey { p.installed.formUnion(e.added) }
        }
        return p
    }

    /// The settings view after this plan's newest finished step. Nil: use the step's reviewed view.
    public func checkpoint(_ planId: String) -> SettingsView? {
        for line in lines.reversed() {
            if case .result(let r) = line.entry, r.planId == planId, r.status == .done || r.status == .noChange, let v = r.settingsAfter {
                return v
            }
        }
        return nil
    }

    // MARK: Backoff, setup, checks

    public static let backoffBase: TimeInterval = 6 * 3600
    public static let backoffCap: TimeInterval = 48 * 3600

    /// When automatic work on this pair may try again, from consecutive automatic `failed` and `stale` results.
    public func backoffUntil(member: String, plugin: PluginID, kind: PluginPlan.Kind) -> Date? {
        var n = 0
        var newest: Date?
        scan: for line in lines.reversed() {
            guard case .result(let r) = line.entry, r.memberKey == member, r.plugin == plugin, r.kind == kind else { continue }
            switch r.status {
            case .done, .noChange: break scan
            case .failed, .stale:
                guard r.origin == .auto else { continue }
                n += 1
                if newest == nil { newest = line.at }
            case .unexpected, .unresolved: continue
            }
        }
        guard n > 0, let newest else { return nil }
        let delay = min(Self.backoffBase * pow(2, Double(min(n - 1, 16))), Self.backoffCap)
        return newest.addingTimeInterval(delay)
    }

    /// Pairs whose setup still needs checking: each `done` queues its plugin and the records it added; a later
    /// `setupCheck` for the pair (even `unavailable`) takes it off.
    public var pendingSetup: [PairKey] {
        var queue: [PairKey] = []
        for line in lines {
            switch line.entry {
            case .result(let r) where r.status == .done:
                for id in [r.plugin] + (r.effects?.added ?? []) {
                    let k = PairKey(member: r.memberKey, plugin: id)
                    if !queue.contains(k) { queue.append(k) }
                }
            case .setupCheck(let s):
                queue.removeAll { $0 == PairKey(member: s.memberKey, plugin: s.plugin) }
            default: break
            }
        }
        return queue
    }

    public func check(member: String, marketplace: String) -> (at: Date, check: PJCheck)? {
        checks[CheckKey(member: member, marketplace: marketplace)]
    }

    /// Fills the journal-derived parts of a drift context.
    public func apply(to ctx: inout DriftContext) {
        for h in halting {
            guard let p = h.plugin else { continue }
            let k = PairKey(member: h.memberKey, plugin: p)
            if h.reason == PJReason.otherId { ctx.otherIdConflict.insert(k) } else { ctx.unresolved.insert(k) }
        }
        for (k, s) in setup {
            if let keys = s.keys, !keys.isEmpty { ctx.needsSetup[k] = keys }
        }
    }
}
