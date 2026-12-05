import Foundation

/// What a manual review would do in one settings group (plan §2.12): the steps Ornetic can prove, in order, and a
/// line for each thing it skips and why. `pdctl plan plugins` and the app's review sheet both build from this.
public struct PluginDraft: Sendable {
    public enum Item: Sendable {
        /// `lines[0]` says what the step does; the rest name new dependencies and list changes.
        case step(PluginPlan.Step, lines: [String])
        /// "Skipped: …" or "Skipped update: …".
        case skipped(String)
    }

    public var group: PluginGroup
    public var items: [Item]

    public var steps: [PluginPlan.Step] { items.compactMap { if case .step(let s, _) = $0 { s } else { nil } } }
    public var skipped: [String] { items.compactMap { if case .skipped(let l) = $0 { l } else { nil } } }

    /// The plan to save, or nil when nothing can run.
    public func plan(now: Date) -> PluginPlan? {
        steps.isEmpty ? nil : PluginStepBuilder.plan(origin: .manual, group: group, steps: steps, now: now)
    }
}

public enum PluginDrafts {
    /// One draft per group with anything to say. `members`: member keys to include, nil for all.
    public static func build(_ drift: PluginDriftReport, updates: Bool, members: Set<String>? = nil, key: Data,
                             cache: FileDigestCache = .shared) -> [PluginDraft] {
        var drafts: [PluginDraft] = []
        for g in drift.groups {
            var items: [PluginDraft.Item] = []
            var count = 0
            for c in PluginCandidates.list(g, updates: updates, members: members) {
                switch PluginStepBuilder.step("s\(count + 1)", kind: c.kind, plugin: c.plugin, member: c.member.member, group: g.group,
                                              key: key, origin: .manual, cache: cache) {
                case .success(let s):
                    count += 1
                    var unproven = false
                    if case .updateAvailable(_, false)? = c.pair.update { unproven = true }
                    items.append(.step(s, lines: PluginCtl.describe(s, member: c.member.member.name, unproven: unproven)))
                case .failure(let r):
                    items.append(.skipped("Skipped: \(c.plugin) in \(c.member.member.name). \(r.message(for: c.plugin))"))
                }
            }
            for m in g.members where members?.contains(m.member.key) ?? true {
                if m.syncOff { items.append(.skipped("Skipped: sync is off for \(m.member.name).")); continue }
                for s in m.pairs {
                    switch s.headline {
                    case .blocked(let r) where s.record == nil:
                        items.append(.skipped("Skipped: \(s.plugin) in \(m.member.name). \(r.message(for: s.plugin))"))
                    case .unresolved where s.record == nil:
                        items.append(.skipped("Skipped: \(s.plugin) in \(m.member.name). \(PluginCtl.headline(s))"))
                    default:
                        if updates, case .updateBlocked(let r)? = s.update {
                            items.append(.skipped("Skipped update: \(s.plugin) in \(m.member.name). \(r.message(for: s.plugin))"))
                        }
                    }
                }
            }
            if !items.isEmpty { drafts.append(PluginDraft(group: g.group, items: items)) }
        }
        return drafts
    }
}

/// Which (folder, marketplace) pairs "Check for updates" asks Claude about, and why the others are skipped. Used by
/// `pdctl plugins check` and the app's Check for updates.
public enum PluginCheckTargets {
    public enum Entry: Sendable {
        case check(member: PluginMember, marketplace: String)
        /// `marketplace` is nil when the whole folder is skipped.
        case skipped(member: PluginMember, marketplace: String?, reason: String)
    }

    public static let noClone = "this account has no copy of the marketplace yet."

    public static func list(_ world: PluginWorld, prefs: PluginPrefs, members: Set<String>? = nil) -> [Entry] {
        var out: [Entry] = []
        for g in world.groups {
            let marketplaces = Set(g.settings.listed.map(\.marketplace)).subtracting([builtInDirectoryMarketplace]).sorted()
            guard !marketplaces.isEmpty else { continue }
            for m in g.members where members?.contains(m.key) ?? true {
                let skip: String? = !prefs.isSyncOn(m.key) ? "sync is off"
                    : m.hiddenOnly ? BlockReason.hiddenOnly.message(for: g.settings.listed[0])
                    : !m.isSetUp ? BlockReason.folderNotSetUp.message(for: g.settings.listed[0]) : nil
                if let skip {
                    out.append(.skipped(member: m, marketplace: nil, reason: skip))
                    continue
                }
                for mk in marketplaces {
                    if case .success = g.marketplaceClone(mk, in: m) {
                        out.append(.check(member: m, marketplace: mk))
                    } else {
                        out.append(.skipped(member: m, marketplace: mk, reason: noClone))
                    }
                }
            }
        }
        return out
    }
}
