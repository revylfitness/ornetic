import Foundation

// What each folder has compared with the shared list, and what Ornetic may do about it (plan §2.4). Pure.

/// Why Ornetic can't act on a plugin in a folder. Each has the text that says what to do in Claude.
public enum BlockReason: Error, Hashable, Sendable, Codable {
    case marketplaceNotKnown(MarketplaceHint)
    case noSource
    case sourceConflict
    case artifactUnproven
    case dependencyUnproven(PluginID)
    case dependencyOff(PluginID)
    case directoryCopyPresent
    case otherIdConflict
    case duplicateRecords
    case sharedStore
    case folderChanged
    case folderNotSetUp
    case hiddenOnly
    case registryUnreadable
    case settingsUnreadable
    case cliTooOld
    case historyDamaged
    case prefsUnreadable

    /// Stable name for JSON output.
    public var code: String {
        switch self {
        case .marketplaceNotKnown: "marketplaceNotKnown"
        case .noSource: "noSource"
        case .sourceConflict: "sourceConflict"
        case .artifactUnproven: "artifactUnproven"
        case .dependencyUnproven: "dependencyUnproven"
        case .dependencyOff: "dependencyOff"
        case .directoryCopyPresent: "directoryCopyPresent"
        case .otherIdConflict: "otherIdConflict"
        case .duplicateRecords: "duplicateRecords"
        case .sharedStore: "sharedStore"
        case .folderChanged: "folderChanged"
        case .folderNotSetUp: "folderNotSetUp"
        case .hiddenOnly: "hiddenOnly"
        case .registryUnreadable: "registryUnreadable"
        case .settingsUnreadable: "settingsUnreadable"
        case .cliTooOld: "cliTooOld"
        case .historyDamaged: "historyDamaged"
        case .prefsUnreadable: "prefsUnreadable"
        }
    }

    /// What's wrong and what to do, for plugin `p`.
    public func message(for p: PluginID) -> String {
        switch self {
        case .marketplaceNotKnown(.declared):
            return "Start Claude in this account from a project folder (not your home folder). It can add declared marketplaces and install listed plugins. Ornetic will show what's still missing."
        case .marketplaceNotKnown(.undeclared(let source)):
            return "This marketplace isn't in the shared settings, so Claude won't add it by itself. In Claude, in this account, run `/plugin marketplace add \(source)`. That also adds it to the shared settings for every account that uses them."
        case .noSource:
            return "Ornetic can't find where this marketplace comes from. Add it in Claude."
        case .sourceConflict:
            return "Accounts that share these settings get \(p.marketplace) from different places. Make them match in Claude."
        case .artifactUnproven:
            return "Ornetic can't check what this plugin will install. Install or update it in Claude."
        case .dependencyUnproven(let q):
            return "\(p.name) needs \(q.name), and Ornetic can't check what \(q.name) will install. Install \(p.name) in Claude."
        case .dependencyOff(let q):
            return "\(p.name) needs \(q.name), which is turned off. Turn \(q.name) on in Claude, or turn \(p.name) off."
        case .directoryCopyPresent:
            return "This plugin is installed from Claude's built-in directory in this account. Manage it in Claude."
        case .otherIdConflict:
            return "Claude reported a different plugin than the one Ornetic asked for. Check it in Claude, then resume plugin sync."
        case .duplicateRecords:
            return "This account's plugin list has \(p.name) more than once. Clean it up in Claude (/plugin)."
        case .sharedStore:
            return "This plugins folder is also used by accounts with a different settings file. Ornetic won't sync it."
        case .folderChanged:
            return "This account's folder was moved or replaced since the preview. Review again."
        case .folderNotSetUp:
            return "Start Claude in this account once before syncing plugins."
        case .hiddenOnly:
            return "Show an account that uses this folder in Ornetic to sync it."
        case .registryUnreadable:
            return "Claude's plugin files in this account can't be read."
        case .settingsUnreadable:
            return "The shared settings file can't be read, or this plugin's entry isn't true or false."
        case .cliTooOld:
            return "Update Claude Code to sync plugins (2.1.332 or newer)."
        case .historyDamaged:
            return "Ornetic's plugin history file is damaged. Start a new history file to continue."
        case .prefsUnreadable:
            return "Ornetic's plugin preferences can't be read. Reset them on the Plugins page."
        }
    }
}

/// One plugin in one member.
public struct PairKey: Hashable, Sendable, Codable {
    public var member: String
    public var plugin: PluginID
    public init(member: String, plugin: PluginID) { self.member = member; self.plugin = plugin }
}

/// Inputs that come from outside the files: preferences, the journal and the CLI.
public struct DriftContext: Sendable {
    /// Member keys whose sync switch is off.
    public var syncOff: Set<String> = []
    public var cliOK = true
    public var historyDamaged = false
    public var prefsUnreadable = false
    /// Pairs with an unresolved attempt that hasn't been cleared.
    public var unresolved: Set<PairKey> = []
    /// Required option keys still unset, from the newest setup check.
    public var needsSetup: [PairKey: [String]] = [:]
    public var otherIdConflict: Set<PairKey> = []
    public init() {}
}

public enum Headline: Hashable, Sendable {
    case syncOff
    case blocked(BlockReason)
    case unresolved
    case needsSetup([String])
    case missing
    case ok

    public var code: String {
        switch self {
        case .syncOff: "syncOff"
        case .blocked: "blocked"
        case .unresolved: "unresolved"
        case .needsSetup: "needsSetup"
        case .missing: "missing"
        case .ok: "ok"
        }
    }
}

public enum UpdateNote: Hashable, Sendable {
    /// `proven`: the target is provably newer. Otherwise Ornetic can't tell which is newer.
    case updateAvailable(target: ProofNode.Target, proven: Bool)
    case updateBlocked(BlockReason)
    case targetOlder(offered: String, installed: String)
    case upToDate

    public var code: String {
        switch self {
        case .updateAvailable: "updateAvailable"
        case .updateBlocked: "updateBlocked"
        case .targetOlder: "targetOlder"
        case .upToDate: "upToDate"
        }
    }

    public func text(for p: PluginID) -> String {
        switch self {
        case .updateAvailable(let t, true): "Update to \(t) available."
        case .updateAvailable(let t, false): "Update to \(t) available. Ornetic can't tell which is newer."
        case .updateBlocked(let r): r.message(for: p)
        case .targetOlder(let offered, let installed):
            "Can't line up: this account's copy of the marketplace offers \(offered), but it has \(installed). Check for updates first."
        case .upToDate: "Up to date."
        }
    }
}

/// One listed plugin in one member.
public struct PairState: Hashable, Sendable {
    public var plugin: PluginID
    public var headline: Headline
    /// The user-scope record, when there's exactly one.
    public var record: PluginRecord?
    public var labels: [ProjectLabel]
    /// nil when the proof wasn't attempted (sync off, or the folder can't be read).
    public var proof: ProofResult?
    /// Installed pairs only.
    public var update: UpdateNote?
    /// Other members with the same version at a different commit.
    public var sameVersionDifferentCommit: [String]

    /// What an install would put there.
    public var installTarget: ProofNode.Target? { proof?.proof?.rootNode.target }
}

public struct MemberDrift: Hashable, Sendable {
    public var member: PluginMember
    /// Why nothing can be changed in this member right now (applies to every plugin), if anything.
    public var actionBlock: BlockReason?
    public var syncOff: Bool
    public var pairs: [PairState]
    /// Installed at user scope but not turned on in the shared list.
    public var extra: [PluginID]

    public func pair(_ id: PluginID) -> PairState? { pairs.first { $0.plugin == id } }
}

public enum MarketplaceNote: Hashable, Sendable {
    /// Declared in the shared settings, used by no listed plugin.
    case declaredUnused(String)
    /// `autoUpdate` is on in some folders only. `on`: the member names where it's on.
    case autoUpdateMixed(String, on: [String])

    public var text: String {
        switch self {
        case .declaredUnused(let m): "\(m) is declared in the shared settings, but no listed plugin uses it."
        case .autoUpdateMixed(let m, let on): "\(m) updates automatically only in \(on.joined(separator: ", "))."
        }
    }
}

public struct GroupDrift: Hashable, Sendable {
    public var group: PluginGroup
    public var members: [MemberDrift]
    /// The rows: listed plugins plus entries that aren't true or false.
    public var plugins: [PluginID]
    public var marketplaceNotes: [MarketplaceNote]

    public var settingsReadable: Bool { group.settings.state.isKnown }
}

public struct PluginDriftReport: Hashable, Sendable {
    public var groups: [GroupDrift]
    public var unreadableAccounts: [UnreadableAccount]

    public func group(_ id: String) -> GroupDrift? { groups.first { $0.group.id == id } }

    /// Nothing read yet.
    public static let empty = PluginDriftReport(groups: [], unreadableAccounts: [])
}

public enum PluginDrift {
    public static func compute(_ world: PluginWorld, context: DriftContext = DriftContext(), cache: FileDigestCache = .shared) -> PluginDriftReport {
        PluginDriftReport(groups: world.groups.map { group($0, context: context, cache: cache) }, unreadableAccounts: world.unreadableAccounts)
    }

    /// Reasons that stop every change in a member, in the order they're shown.
    public static func actionBlock(_ m: PluginMember, group g: PluginGroup, context c: DriftContext) -> BlockReason? {
        if c.historyDamaged { return .historyDamaged }
        if c.prefsUnreadable { return .prefsUnreadable }
        if !c.cliOK { return .cliTooOld }
        if g.sharedStoreKeys.contains(m.key) { return .sharedStore }
        if m.hiddenOnly { return .hiddenOnly }
        if !m.isSetUp { return .folderNotSetUp }
        return nil
    }

    static func group(_ g: PluginGroup, context c: DriftContext, cache: FileDigestCache) -> GroupDrift {
        let rows = Array(Set(g.settings.listed).union(g.settings.nonBoolean)).sorted()
        var members: [MemberDrift] = []
        for m in g.members {
            let off = c.syncOff.contains(m.key)
            let block = actionBlock(m, group: g, context: c)
            let pairs = rows.map { pair($0, member: m, group: g, syncOff: off, actionBlock: block, context: c, cache: cache) }
            let extra = g.settings.state.isKnown && m.store.registry.isKnown
                ? m.store.user.keys.filter { g.settings.listState($0) != .on && !g.settings.nonBoolean.contains($0) }.sorted() : []
            members.append(MemberDrift(member: m, actionBlock: block, syncOff: off, pairs: pairs, extra: extra))
        }
        // Same version, different commit: name the other members.
        for i in members.indices {
            for j in members[i].pairs.indices {
                guard let r = members[i].pairs[j].record, let v = r.version, let sha = r.gitCommitSha?.lowercased() else { continue }
                let id = members[i].pairs[j].plugin
                members[i].pairs[j].sameVersionDifferentCommit = members.indices.filter { $0 != i }.compactMap { k in
                    guard let o = members[k].pair(id)?.record, o.version == v, let os = o.gitCommitSha?.lowercased(), os != sha else { return nil }
                    return members[k].member.name
                }
            }
        }
        return GroupDrift(group: g, members: members, plugins: rows, marketplaceNotes: marketplaceNotes(g, rows: rows))
    }

    static func pair(_ id: PluginID, member m: PluginMember, group g: PluginGroup, syncOff: Bool, actionBlock: BlockReason?,
                     context c: DriftContext, cache: FileDigestCache) -> PairState {
        let key = PairKey(member: m.key, plugin: id)
        let registryOK = m.store.registry.isKnown
        let record = registryOK && !m.store.duplicateUser.contains(id) ? m.store.user[id] : nil
        // "Installed only for…" is only true when the account has no user-scope record of its own.
        let labels = registryOK && m.store.user[id] == nil ? m.store.labels[id] ?? [] : []
        var s = PairState(plugin: id, headline: .ok, record: record, labels: labels,
                          proof: nil, update: nil, sameVersionDifferentCommit: [])
        if syncOff { s.headline = .syncOff; return s }

        // Problems with what's on disk block whether or not the plugin is installed.
        if !g.settings.state.isKnown || g.settings.nonBoolean.contains(id) { s.headline = .blocked(.settingsUnreadable); return s }
        if !registryOK { s.headline = .blocked(.registryUnreadable); return s }
        if m.store.duplicateUser.contains(id) { s.headline = .blocked(.duplicateRecords); return s }
        if c.otherIdConflict.contains(key) { s.headline = .blocked(.otherIdConflict); return s }

        let proof = PluginProof.resolve(id, member: m, group: g, cache: cache)
        s.proof = proof

        if let record {
            let note = updateNote(record, proof: proof)
            if case .updateAvailable = note, let b = actionBlock { s.update = .updateBlocked(b) } else { s.update = note }
            if c.unresolved.contains(key) { s.headline = .unresolved }
            else if let keys = c.needsSetup[key], !keys.isEmpty { s.headline = .needsSetup(keys) }
            else { s.headline = .ok }
            return s
        }

        if let b = actionBlock { s.headline = .blocked(b); return s }
        let directory = PluginID(name: id.name, marketplace: builtInDirectoryMarketplace)
        if id.marketplace != builtInDirectoryMarketplace, m.store.user[directory] != nil { s.headline = .blocked(.directoryCopyPresent); return s }
        if let r = proof.reason { s.headline = .blocked(r); return s }
        s.headline = c.unresolved.contains(key) ? .unresolved : .missing
        return s
    }

    /// The update note for an installed record (§2.5).
    public static func updateNote(_ record: PluginRecord, proof: ProofResult) -> UpdateNote {
        switch proof {
        case .unproven(let r, let hint):
            // A pin Ornetic can see but not prove is still "up to date" when the record is at it.
            if let hint, PluginVersions.isAtTarget(record, target: hint, kind: .pinned) { return .upToDate }
            return .updateBlocked(r)
        case .proven(let p):
            let root = p.rootNode
            if root.isAtTarget(record) { return .upToDate }
            switch (root.kind, root.target) {
            case (.relative, .version(let t)):
                guard let installed = record.version, let order = PluginVersions.order(t, installed) else {
                    return .updateAvailable(target: root.target, proven: false)
                }
                switch order {
                case .orderedDescending: return .updateAvailable(target: root.target, proven: true)
                case .orderedAscending: return .targetOlder(offered: t, installed: installed)
                case .orderedSame: return .upToDate
                }
            default:
                return .updateAvailable(target: root.target, proven: false)
            }
        }
    }

    static func marketplaceNotes(_ g: PluginGroup, rows: [PluginID]) -> [MarketplaceNote] {
        var notes: [MarketplaceNote] = []
        let used = Set(rows.map(\.marketplace))
        for m in g.settings.declared.keys.sorted() where !used.contains(m) { notes.append(.declaredUnused(m)) }
        var names = Set<String>()
        for mem in g.members { names.formUnion(mem.store.marketplaces.keys) }
        for m in names.sorted() where g.settings.declared[m]?.autoUpdate != true {
            let knowing = g.members.filter { $0.store.marketplaces[m] != nil }
            let on = knowing.filter { $0.store.marketplaces[m]!.autoUpdate }
            if !on.isEmpty, on.count < knowing.count { notes.append(.autoUpdateMixed(m, on: on.map(\.name))) }
        }
        return notes
    }
}
