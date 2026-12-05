import Foundation

/// One background command the coordinator may run (plan §2.10).
public enum AutoAction: Hashable, Sendable {
    case install(member: String, plugin: PluginID)
    case update(member: String, plugin: PluginID)
    case check(member: String, marketplace: String)

    public var memberKey: String {
        switch self { case .install(let m, _), .update(let m, _), .check(let m, _): m }
    }
}

/// Why no automatic work can start anywhere right now.
public enum AutoGate: String, Hashable, Sendable {
    case switchesOff, prefsUnreadable, historyDamaged, halted, recovering, cliTooOld, managed, busy, spacing

    /// Gates that lift by themselves soon. While one holds, the coordinator keeps its batched notice for later.
    public var isPassing: Bool { self == .busy || self == .spacing || self == .recovering }
}

public struct AutoDecision: Hashable, Sendable {
    public var action: AutoAction?
    public var gate: AutoGate?
    /// When something becomes due, when nothing is due now: a backoff ending, a check falling due, or the end of the
    /// spacing after the last automatic action.
    public var wakeAt: Date?
}

/// The one gate for every background command (plan §2.10). Pure apart from the proofs, which hash clone files
/// through `cache`. Never chooses a removal.
public enum PluginAutoPolicy {
    /// The least time between the coordinator releasing the lock and its next pass.
    public static let spacing: TimeInterval = 60
    /// A successful check stays fresh this long, and the next automatic check is due after it.
    public static let checkFresh: TimeInterval = 24 * 3600
    /// After a failed check, the next automatic one is due after this.
    public static let checkRetry: TimeInterval = 6 * 3600

    public static func next(world: PluginWorld, prefs: PluginPrefs.Load, journal: PluginHistory?, plans: [PluginPlan] = [],
                            now: Date, busy: Bool, lastAutoRelease: Date?, cli: String?, managed: Bool = false,
                            recovered: Bool = true, skipping: [AutoAction: Date] = [:], cache: FileDigestCache = .shared) -> AutoAction? {
        decide(world: world, prefs: prefs, journal: journal, plans: plans, now: now, busy: busy, lastAutoRelease: lastAutoRelease,
               cli: cli, managed: managed, recovered: recovered, skipping: skipping, cache: cache).action
    }

    public static func decide(world: PluginWorld, prefs prefsLoad: PluginPrefs.Load, journal: PluginHistory?, plans: [PluginPlan] = [],
                              now: Date, busy: Bool, lastAutoRelease: Date?, cli: String?, managed: Bool = false,
                              recovered: Bool = true, skipping: [AutoAction: Date] = [:],
                              cache: FileDigestCache = .shared) -> AutoDecision {
        func gated(_ g: AutoGate, wakeAt: Date? = nil) -> AutoDecision { AutoDecision(action: nil, gate: g, wakeAt: wakeAt) }

        // Common gate.
        guard let prefs = prefsLoad.prefs else { return gated(.prefsUnreadable) }
        guard prefs.autoInstall || prefs.autoUpdate else { return gated(.switchesOff) }
        guard let h = journal else { return gated(.historyDamaged) }
        guard !h.isHalted else { return gated(.halted) }
        guard recovered, h.runningIntents.isEmpty, h.runningChecks.isEmpty else { return gated(.recovering) }
        guard PluginCLI.isSupported(cli) else { return gated(.cliTooOld) }
        guard !managed else { return gated(.managed) }
        guard !busy else { return gated(.busy) }
        if let r = lastAutoRelease, now < r.addingTimeInterval(spacing) { return gated(.spacing, wakeAt: r.addingTimeInterval(spacing)) }

        let context = DriftContext.current(prefs: prefsLoad, history: h, cliVersion: cli)
        let report = PluginDrift.compute(world, context: context, cache: cache)
        let manual = plans.filter { $0.origin == .manual }
        var wake: Date?
        func later(_ d: Date) { wake = min(wake ?? d, d) }
        /// The coordinator leaves an action alone for a while after it was refused before anything ran.
        func skipped(_ a: AutoAction) -> Bool {
            guard let until = skipping[a], until > now else { return false }
            later(until)
            return true
        }

        // Installs, then updates, then checks.
        for kind in [PluginPlan.Kind.install, .update] {
            guard kind == .install ? prefs.autoInstall : prefs.autoUpdate else { continue }
            for g in report.groups where g.settingsReadable {
                for md in g.members where writable(md) {
                    for pair in md.pairs {
                        let key = PairKey(member: md.member.key, plugin: pair.plugin)
                        guard let proof = pair.proof?.proof, proof.nodes.allSatisfy({ $0.state.listed == .on }) else { continue }
                        switch kind {
                        case .install:
                            guard pair.headline == .missing, !olderThanSibling(proof, member: md.member.key, group: g.group) else { continue }
                        case .update:
                            guard pair.headline == .ok, pair.record != nil, case .updateAvailable(_, true)? = pair.update,
                                  !updatesItself(pair.plugin.marketplace, in: g.group),
                                  isFresh(h.check(member: key.member, marketplace: pair.plugin.marketplace), group: g.group,
                                          marketplace: pair.plugin.marketplace, now: now) else { continue }
                        }
                        guard !claimed(key, by: manual, history: h, now: now) else { continue }
                        if let until = h.backoffUntil(member: key.member, plugin: key.plugin, kind: kind), until > now {
                            later(until)
                            continue
                        }
                        let action: AutoAction = kind == .install ? .install(member: key.member, plugin: key.plugin)
                            : .update(member: key.member, plugin: key.plugin)
                        if skipped(action) { continue }
                        return AutoDecision(action: action, gate: nil, wakeAt: nil)
                    }
                }
            }
        }

        if prefs.autoUpdate {
            for g in report.groups where g.settingsReadable {
                let marketplaces = Set(g.group.settings.listed.map(\.marketplace)).subtracting([builtInDirectoryMarketplace]).sorted()
                for md in g.members where writable(md) {
                    for mk in marketplaces where !updatesItself(mk, in: g.group) && checkable(mk, member: md.member, group: g.group, prefs: prefs) {
                        let due = dueAt(h.check(member: md.member.key, marketplace: mk), group: g.group, marketplace: mk)
                        let action = AutoAction.check(member: md.member.key, marketplace: mk)
                        if due > now { later(due); continue }
                        if skipped(action) { continue }
                        return AutoDecision(action: action, gate: nil, wakeAt: nil)
                    }
                }
            }
        }
        return AutoDecision(action: nil, gate: nil, wakeAt: wake)
    }

    // MARK: Pieces

    /// Sync on, set up, shown, its own store, and nothing else stopping changes in it.
    static func writable(_ md: MemberDrift) -> Bool {
        !md.syncOff && md.actionBlock == nil && md.member.store.registry.isKnown
    }

    /// An outstanding step of an unexpired, uncancelled manual plan installs or updates this plugin in this member,
    /// directly or as part of its closure.
    static func claimed(_ k: PairKey, by manual: [PluginPlan], history h: PluginHistory, now: Date) -> Bool {
        manual.contains { plan in
            guard !h.isCancelled(plan.id), !plan.isExpired(now: now) else { return false }
            return plan.steps.contains { s in
                s.memberKey == k.member && (s.plugin == k.plugin || s.proof.node(k.plugin) != nil)
                    && h.stepState(plan.id, s.stepId).isOutstanding
            }
        }
    }

    /// Whether an install would put a version there that's provably older than another member's copy.
    static func olderThanSibling(_ proof: Proof, member: String, group: PluginGroup) -> Bool {
        for node in proof.nodes where node.id == proof.root || node.state.installed == nil {
            guard case .version(let t) = node.target else { continue }
            for other in group.members where other.key != member {
                guard let v = other.store.user[node.id]?.version else { continue }
                if PluginVersions.order(t, v) == .orderedAscending { return true }
            }
        }
        return false
    }

    /// The marketplace updates by itself: Claude's built-in directory, or `autoUpdate` in the declaration or in any
    /// member's registry.
    public static func updatesItself(_ m: String, in g: PluginGroup) -> Bool {
        m == builtInDirectoryMarketplace || g.settings.declared[m]?.autoUpdate == true
            || g.members.contains { $0.store.marketplaces[m]?.autoUpdate == true }
    }

    /// A check counts only when it succeeded with the current source, within the last 24 hours.
    static func isFresh(_ c: (at: Date, check: PJCheck)?, group: PluginGroup, marketplace: String, now: Date) -> Bool {
        guard let c, c.check.status == .ok, c.at <= now, now < c.at.addingTimeInterval(checkFresh),
              let digest = group.resolveMarketplace(marketplace).source?.digest, c.check.sourceDigest == digest else { return false }
        return true
    }

    /// When the next automatic check of this (member, marketplace) is due.
    static func dueAt(_ c: (at: Date, check: PJCheck)?, group: PluginGroup, marketplace: String) -> Date {
        guard let c else { return .distantPast }
        switch c.check.status {
        case .ok:
            // A success with an older source doesn't count.
            guard c.check.sourceDigest == group.resolveMarketplace(marketplace).source?.digest else { return .distantPast }
            return c.at.addingTimeInterval(checkFresh)
        case .failed, .unexpected:
            return c.at.addingTimeInterval(checkRetry)
        }
    }

    /// The §2.5 check gate for one folder (sync on, set up and history were checked already): a copy of the
    /// marketplace Ornetic can check, not shared with a folder whose sync is off.
    static func checkable(_ m: String, member: PluginMember, group: PluginGroup, prefs: PluginPrefs) -> Bool {
        guard case .success(let clone) = group.marketplaceClone(m, in: member) else { return false }
        for other in group.members where other.key != member.key && !prefs.isSyncOn(other.key) {
            if case .success(let c) = group.marketplaceClone(m, in: other), c == clone { return false }
        }
        return true
    }
}
