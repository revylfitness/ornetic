import Foundation
import ProfileKit

/// Plugin sync as the window and the menu bar see it (plan §2.12). Read once per rescan from the same files `pdctl
/// plugins` reads, so the page, the review card, the account card and the menu agree.
public struct PluginSyncSnapshot: Sendable, Equatable {
    /// One step of a saved plan, with what happened to it.
    public struct StepRow: Sendable, Equatable, Identifiable {
        public var step: PluginPlan.Step
        public var memberName: String
        public var state: PluginHistory.StepState
        /// What the step does: the first line, then new dependencies and list changes.
        public var lines: [String]
        /// What its newest result said, if it ran.
        public var result: String?
        public var id: String { step.stepId }
    }

    public struct PlanRow: Sendable, Equatable, Identifiable {
        public var plan: PluginPlan
        public var status: PluginHistory.PlanStatus
        /// The newest line about it in the history, or when it was made.
        public var lastAt: Date
        public var steps: [StepRow]
        public var id: String { plan.id }
        /// Something ran or it was cancelled: History lists it.
        public var ran: Bool { steps.contains { $0.result != nil || $0.state == .running } || status == .cancelled }
    }

    /// A result whose plan file is gone.
    public struct OrphanRow: Sendable, Equatable, Identifiable {
        public var result: PJResult
        public var at: Date
        public var memberName: String
        public var text: String
        public var id: String { result.attemptId }
    }

    /// "Install 3 plugins on Account 3": one per settings file with something Ornetic can do.
    public struct ReviewCard: Sendable, Equatable, Identifiable {
        public var groupId: String
        public var title: String
        public var id: String { groupId }
    }

    /// A plugin that needs option values only the user can enter.
    public struct SetupRow: Sendable, Equatable, Identifiable {
        public var pair: PairKey
        public var text: String
        public var id: String { "\(pair.member)/\(pair.plugin)" }
    }

    /// Something that stops plugin changes, with what to do about it.
    public enum Banner: Sendable, Equatable, Identifiable {
        case halted, historyDamaged, prefsUnreadable, cwdNotEmpty(String), cliTooOld

        public var id: String {
            switch self {
            case .halted: "halted"
            case .historyDamaged: "historyDamaged"
            case .prefsUnreadable: "prefsUnreadable"
            case .cwdNotEmpty: "cwdNotEmpty"
            case .cliTooOld: "cliTooOld"
            }
        }

        public var text: String {
            switch self {
            case .halted: PluginJournal.haltedMessage
            case .historyDamaged: PluginJournal.damagedMessage
            case .prefsUnreadable: PluginPrefs.unreadableMessage
            case .cwdNotEmpty(let path): PluginCommand.cwdNotEmpty(path) + ". Ornetic runs no plugin command until it's empty."
            case .cliTooOld: PluginCLI.tooOldMessage
            }
        }

        /// Its one button, when there's something to click.
        public var button: String? {
            switch self {
            case .halted: "Resume Plugin Sync"
            case .historyDamaged: "Start a New History File"
            case .prefsUnreadable: "Reset…"
            case .cwdNotEmpty: "Show in Finder"
            case .cliTooOld: nil
            }
        }
    }

    public var home: URL
    public var cliVersion: String?
    public var report: PluginDriftReport
    public var historyDamaged: Bool
    public var halts: [PluginHistory.Halt]
    /// Pairs whose last options check couldn't run.
    public var setupUnavailable: Set<PairKey>
    /// The newest marketplace check, any folder.
    public var lastCheck: Date?
    public var prefs: PluginPrefs.Load
    /// Newest first. Empty when the history can't be read.
    public var plans: [PlanRow]
    /// Newest first, at most 50.
    public var orphans: [OrphanRow]
    /// Ornetic's plugin working folder has something in it, so no command runs.
    public var cwdNotEmpty: Bool
    public var cwdPath: String
    /// An organization manages Claude settings on this Mac: the automatic switches stay off.
    public var managed: Bool
    /// Member key → "Account 1, Account 2".
    public var names: [String: String]
    /// Listed plugins the automatic update can compare versions for.
    public var autoCovered: Int
    public var listedCount: Int
    public var cards: [ReviewCard]

    public static let empty = PluginSyncSnapshot(
        home: URL(fileURLWithPath: NSHomeDirectory()), cliVersion: nil, report: .empty, historyDamaged: false, halts: [],
        setupUnavailable: [], lastCheck: nil, prefs: .ok(PluginPrefs()), plans: [], orphans: [], cwdNotEmpty: false, cwdPath: "",
        managed: false, names: [:], autoCovered: 0, listedCount: 0, cards: [])

    // MARK: Text

    public static let autoInstallTitle = "Install missing plugins automatically"
    public static let autoUpdateTitle = "Update plugins automatically"
    public static let autoInstallLine = "Installs missing plugins when Ornetic can prove what they install. Never removes anything."
    public static let footer = "Open Claude sessions pick up plugin changes after a restart. Plugin installs and updates can't be undone in Ornetic."
    public static let addAccountNotice = "Start Claude in this account from a project folder. It can add declared marketplaces and install listed plugins. Ornetic will show what's still missing."
    public static let noUndoText = PluginCtl.noUndoText

    // MARK: Questions

    public static let resetConfirmation = Confirmation(title: "Reset plugin preferences?", message: PluginPrefs.resetText, button: "Reset")

    public static let newHistoryConfirmation = Confirmation(
        title: "Start a new plugin history file?",
        message: "Ornetic keeps the damaged file next to the new one. Earlier plugin runs no longer show up in History.",
        button: "Start New File")

    /// The Halted banner's question, naming what to check in Claude first.
    public var resumeConfirmation: Confirmation {
        Confirmation(title: "Resume plugin sync?",
                     message: (["Check these in Claude first:"] + halts.map { haltText($0) }).joined(separator: "\n"),
                     button: "Resume")
    }

    public var autoUpdateLine: String {
        let base = "Updates plugins when the new version is provably newer."
        return listedCount == 0 ? base : base + " Covers \(autoCovered) of your \(Copy.count(listedCount, "plugin")) right now."
    }

    /// "Last checked Dec 4, 2026 at 10:02" or "Not checked yet".
    public func lastCheckText(_ format: (Date) -> String = Self.date) -> String {
        lastCheck.map { "Last checked \(format($0))" } ?? "Not checked yet"
    }

    public static func date(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }

    /// "Account 3: lint@acme, Dec 4, 2026 at 10:02".
    public func haltText(_ h: PluginHistory.Halt, _ format: (Date) -> String = Self.date) -> String {
        let what = h.plugin?.description ?? h.marketplace.map { "marketplace \($0)" } ?? "plugins"
        return "\(PluginCtl.name(h.memberKey, names)): \(what), \(format(h.at))"
    }

    // MARK: State

    public var isHalted: Bool { !halts.isEmpty }

    /// Whether a review, an install or a check can run now.
    public var canChange: Bool { !isHalted && !historyDamaged && prefs.prefs != nil && PluginCLI.isSupported(cliVersion) && !cwdNotEmpty }

    /// The automatic switches can be turned on.
    public var canAuto: Bool { canChange && !managed }

    /// The cards the page and status line show: none while something stops changes.
    public var reviewCards: [ReviewCard] { canChange ? cards : [] }

    public var banners: [Banner] {
        var b: [Banner] = []
        if historyDamaged { b.append(.historyDamaged) }
        if isHalted { b.append(.halted) }
        if prefs.prefs == nil { b.append(.prefsUnreadable) }
        if cwdNotEmpty { b.append(.cwdNotEmpty(cwdPath)) }
        if !report.groups.isEmpty, !PluginCLI.isSupported(cliVersion) { b.append(.cliTooOld) }
        return b
    }

    /// Every (folder, plugin) pair that's missing.
    public var missing: [(member: MemberDrift, pair: PairState)] {
        report.groups.flatMap { g in g.members.flatMap { m in m.pairs.filter { $0.headline == .missing }.map { (m, $0) } } }
    }

    /// The sidebar's warning mark.
    public var needsAttention: Bool { isHalted || historyDamaged || prefs.prefs == nil || !missing.isEmpty }

    public var setupRows: [SetupRow] {
        var out: [SetupRow] = []
        for g in report.groups {
            for m in g.members {
                for s in m.pairs {
                    let key = PairKey(member: m.member.key, plugin: s.plugin)
                    if case .needsSetup(let keys) = s.headline {
                        out.append(SetupRow(pair: key, text: "\(s.plugin.name) in \(m.member.name) needs \(Copy.list(keys)). Enter \(keys.count == 1 ? "it" : "them") in Claude (/plugin), then check again."))
                    } else if s.record != nil, setupUnavailable.contains(key) {
                        out.append(SetupRow(pair: key, text: "Ornetic couldn't check the options for \(s.plugin.name) in \(m.member.name). Check them in Claude (/plugin), then check again."))
                    }
                }
            }
        }
        return out
    }

    /// The account page's lines for the folder this account uses: (plugin, what's there). Nil when its settings
    /// list no plugins.
    public func accountLines(_ slug: String) -> [(plugin: PluginID, text: String)]? {
        for g in report.groups {
            guard let m = g.members.first(where: { $0.member.accounts.contains { $0.slug == slug } }) else { continue }
            guard !m.pairs.isEmpty else { return nil }
            return m.pairs.map { ($0.plugin, PluginCtl.headline($0)) }
        }
        return nil
    }

    /// Whether the settings file this account reads lists any plugin.
    public func listsPlugins(_ slug: String) -> Bool {
        report.groups.contains { g in g.group.readers.contains { $0.slug == slug } && !g.group.settings.listed.isEmpty }
    }

    /// Plans that ran or were cancelled, for History.
    public var history: [PlanRow] { plans.filter(\.ran) }

    public func plan(_ id: String) -> PlanRow? { plans.first { $0.plan.id == id } }

    // MARK: Reading

    /// Reads the plugin files. Only `ClaudeCLI` is asked for its version (cached), and only it checks the managed
    /// settings file: demos and tests use what they're given.
    public static func build(env: PDEnvironment, runner: ClaudeRunning, orgManaged: Bool, now: Date) -> PluginSyncSnapshot {
        let live = runner is ClaudeCLI
        let version = live ? VersionCache.shared.value(for: env.claudePath?.path) { runner.version() } : runner.version()
        let managed = live ? PluginPolicy.isManaged(orgManaged: orgManaged) : orgManaged
        let world = PluginWorld.read(env)
        let history = PluginHistory.load(env)
        let prefs = PluginPrefs.load(env)
        let report = PluginDrift.compute(world, context: .current(prefs: prefs, history: history, cliVersion: version))
        let names = PluginCtl.memberNames(world)

        var plans: [PlanRow] = [], orphans: [OrphanRow] = []
        var setupUnavailable = Set<PairKey>()
        var lastCheck: Date?
        if let history {
            var last: [String: Date] = [:]
            for line in history.lines {
                switch line.entry {
                case .intent(let i): last[i.planId] = line.at
                case .result(let r): last[r.planId] = line.at
                case .cancel(let c): last[c.planId] = line.at
                default: break
                }
            }
            for plan in PluginPlan.all(env) {
                let steps = plan.steps.map { s in
                    let name = PluginCtl.name(s.memberKey, names)
                    let r = history.lastResult(plan.id, s.stepId)
                    var unproven = false
                    if case .updateAvailable(_, false)? = report.group(plan.groupId)?.members.first(where: { $0.member.key == s.memberKey })?.pair(s.plugin)?.update {
                        unproven = s.kind == .update
                    }
                    return StepRow(step: s, memberName: name, state: history.stepState(plan.id, s.stepId),
                                   lines: PluginCtl.describe(s, member: name, unproven: unproven),
                                   result: r.map { $0.note ?? PluginStepText.text($0.status, reason: $0.reason, kind: $0.kind, plugin: $0.plugin) })
                }
                plans.append(PlanRow(plan: plan, status: history.status(plan, now: now), lastAt: last[plan.id] ?? plan.createdAt, steps: steps))
            }
            plans.sort { $0.lastAt != $1.lastAt ? $0.lastAt > $1.lastAt : $0.plan.id > $1.plan.id }
            let known = Set(plans.map(\.plan.id))
            for line in history.lines.reversed() where orphans.count < 50 {
                guard case .result(let r) = line.entry, !known.contains(r.planId) else { continue }
                orphans.append(OrphanRow(result: r, at: line.at, memberName: PluginCtl.name(r.memberKey, names),
                                         text: r.note ?? PluginStepText.text(r.status, reason: r.reason, kind: r.kind, plugin: r.plugin)))
            }
            setupUnavailable = Set(history.setup.filter { $0.value.unavailable }.keys)
            lastCheck = history.checks.values.map(\.at).max()
        }

        let cwd = env.pluginCwd
        var cwdNotEmpty = false
        if FileOps.entryExists(cwd) {
            var dir: ObjCBool = false
            if FileOps.isSymlink(cwd) || !FileManager.default.fileExists(atPath: cwd.path, isDirectory: &dir) || !dir.boolValue {
                cwdNotEmpty = true
            } else {
                cwdNotEmpty = !((try? FileManager.default.contentsOfDirectory(atPath: cwd.path)) ?? []).isEmpty
            }
        }

        // What the automatic update covers: plugins whose marketplace doesn't update itself and whose version can be
        // compared (a relative source with a version).
        var listed = Set<PluginID>(), covered = Set<PluginID>()
        for g in report.groups {
            for id in g.group.settings.listed {
                listed.insert(id)
                guard !PluginAutoPolicy.updatesItself(id.marketplace, in: g.group) else { continue }
                let comparable = g.members.contains { m in
                    guard let node = m.pair(id)?.proof?.proof?.rootNode, node.kind == .relative, case .version = node.target else { return false }
                    return true
                }
                if comparable { covered.insert(id) }
            }
        }

        return PluginSyncSnapshot(
            home: env.home, cliVersion: version, report: report, historyDamaged: history == nil, halts: history?.halting ?? [],
            setupUnavailable: setupUnavailable, lastCheck: lastCheck, prefs: prefs, plans: plans, orphans: orphans,
            cwdNotEmpty: cwdNotEmpty, cwdPath: cwd.tildePath(home: env.home), managed: managed, names: names,
            autoCovered: covered.count, listedCount: listed.count, cards: cards(report))
    }

    /// One card per settings file with installs or updates Ornetic could plan: distinct plugins per kind, and the
    /// folders they're for.
    static func cards(_ report: PluginDriftReport) -> [ReviewCard] {
        report.groups.compactMap { g in
            let c = PluginCandidates.list(g, updates: true)
            guard !c.isEmpty else { return nil }
            let installs = Set(c.filter { $0.kind == .install }.map(\.plugin)).count
            let updates = Set(c.filter { $0.kind == .update }.map(\.plugin)).count
            var who: [String] = []
            for m in g.members where c.contains(where: { $0.member.member.key == m.member.key }) { who.append(m.member.name) }
            let on = Copy.list(who)
            let title = installs > 0 && updates > 0 ? "Install \(installs) and update \(Copy.count(updates, "plugin")) on \(on)"
                : installs > 0 ? "Install \(Copy.count(installs, "plugin")) on \(on)"
                : "Update \(Copy.count(updates, "plugin")) on \(on)"
            return ReviewCard(groupId: g.group.id, title: title)
        }
    }

    /// `claude --version` takes a moment: kept 10 minutes, or a minute when it couldn't be read.
    final class VersionCache: @unchecked Sendable {
        static let shared = VersionCache()
        private let lock = NSLock()
        private var entries: [String: (value: String?, at: Date)] = [:]

        func value(for path: String?, now: Date = Date(), read: () -> String?) -> String? {
            let key = path ?? ""
            lock.lock()
            if let e = entries[key], now.timeIntervalSince(e.at) < (e.value == nil ? 60 : 600) { lock.unlock(); return e.value }
            lock.unlock()
            let v = read()
            lock.lock()
            entries[key] = (v, now)
            lock.unlock()
            return v
        }
    }
}

extension PluginHistory.Halt: Identifiable {
    public var id: String { attemptId }
}
