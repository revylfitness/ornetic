import Foundation
import ProfileKit

// MARK: - What the menu bar shows

/// What the app is doing, as far as the menu cares.
public struct MenuBarState: Equatable, Sendable {
    public enum Busy: Equatable, Sendable {
        case idle
        /// A sheet, a question or a moving switch in the window: fixes wait until it's finished.
        case blocked
        /// A change is running. The account it's writing, when there's one.
        case updating(String?)
        /// A rescan is running and nothing is known yet.
        case checking
    }
    public var busy: Busy = .idle
    /// A fix from the menu that just failed, shown until the menu has been opened once.
    public var result: MenuResult?
    /// The newest change, if it came from the menu and can still be undone.
    public var undo: MenuUndo?
    public init(busy: Busy = .idle, result: MenuResult? = nil, undo: MenuUndo? = nil) {
        self.busy = busy; self.result = result; self.undo = undo
    }
}

/// "Couldn't finish Add to All Accounts" / the reason.
public struct MenuResult: Equatable, Sendable {
    public var title: String
    public var subtitle: String?
    public init(title: String, subtitle: String?) { self.title = title; self.subtitle = subtitle }

    /// The line for a fix that didn't finish. The reason is the engine's, in plain words, without the full stop.
    public static func failed(_ button: String, reason: String?) -> MenuResult {
        MenuResult(title: "Couldn't finish \(button)", subtitle: reason.map { Presenter.clause(Copy.scrub($0)) })
    }

    /// A fix whose problem changed between opening the menu and clicking.
    public static let changed = MenuResult(title: "This changed while you were looking at it. Try again.", subtitle: nil)
}

/// "Undo Add to All Accounts" / "notion".
public struct MenuUndo: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// History's undo of a change.
        case change(planId: String)
        /// A choice that only changed settings: what to take back out.
        case settings(ignored: [String], keptSeparate: [String])
    }
    public var button: String
    public var subtitle: String
    public var kind: Kind
    public init(button: String, subtitle: String, kind: Kind) { self.button = button; self.subtitle = subtitle; self.kind = kind }
    public var title: String { "Undo \(button)" }
}

/// What clicking something in the menu does.
public enum MenuAction: Equatable, Sendable {
    /// A Review choice, applied straight away. `fingerprint` pins the problem it was offered for.
    case decide(Deck.ReviewItem, Deck.Decision, fingerprint: String)
    /// Brings these accounts up to date with the shared servers.
    case update(slugs: [String], fingerprint: String)
    /// Starts keeping a Claude Code account's servers in step with the shared ones.
    case useShared(slug: String)
    /// Stops offering to share an account's servers.
    case keepSeparate(slug: String)
    /// Something the window or Terminal does (a sheet, Log In, opening an account).
    case perform(Intent)
    /// Opens the window, on a page when there's one.
    case show(SidebarItem?)
    case undo
    case settings
    case quit

    /// Whether this writes or saves something, so it waits while the app is busy.
    public var isFix: Bool {
        switch self {
        case .decide, .update, .useShared, .keepSeparate, .undo: true
        default: false
        }
    }
}

public struct MenuButton: Equatable, Sendable {
    public var title: String
    public var action: MenuAction
    public init(_ title: String, _ action: MenuAction) { self.title = title; self.action = action }
}

/// One thing that needs the user: a heading with the warning symbol, a grey subtitle and its buttons.
public struct MenuProblem: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case extra, removed, changed, different, newAccount, behind, failed, unreadable, needsKey, invalid
        case pluginsMissing, pluginNeedsSetup, pluginBlocked, pluginUpdate, pluginHalted
    }
    /// The same kind, server and account give the same id across rescans: "removed/linear", "new/4".
    public var id: String
    public var kind: Kind
    public var heading: String
    public var subtitle: String?
    public var buttons: [MenuButton]
    /// What clicking the heading does. Only when there are no buttons.
    public var headingAction: MenuAction?
    /// Keys in the notified list, one per account (`extra/2/notion`). Empty for problems that never notify.
    public var keys: [String]
    /// What a click on its notification opens.
    public var target: MenuAction
    /// Made outside Ornetic: notified with "Changed outside Ornetic".
    public var outside: Bool
}

/// One account in the menu.
public struct MenuRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// Only when something's wrong: "Not logged in", "Not opened yet", "Can't be read".
    public var subtitle: String?
    public var loggedOut: Bool
    public var tool: Identity.Tool
    public var action: MenuAction
    public var tooltip: String?
}

public struct MenuBarModel: Equatable, Sendable {
    public var result: MenuResult?
    public var undo: MenuUndo?
    /// "Finish in Ornetic first", "Updating account 3…", "Checking…".
    public var busyLine: String?
    /// At most three.
    public var problems: [MenuProblem]
    /// Every problem, for the dot, the notifications and finding a problem again when a fix is clicked.
    public var allProblems: [MenuProblem]
    /// "Show 2 More in Ornetic".
    public var more: String?
    /// "All 4 accounts are up to date", when nothing needs the user.
    public var allClear: String?
    public var claudeHeading: String
    public var claudeRows: [MenuRow]
    public var codexRows: [MenuRow]
    public var grokRows: [MenuRow] = []
    public var antigravityRows: [MenuRow] = []
    public var fixesEnabled: Bool

    public var codexHeading: String { Presenter.codexAccountsHeading }
    public var grokHeading: String { Presenter.grokAccountsHeading }
    public var antigravityHeading: String { Presenter.antigravityAccountsHeading }
    /// The icon's dot: at least one problem, and nothing else.
    public var dot: Bool { !allProblems.isEmpty }
    /// What VoiceOver reads for the icon.
    public var accessibilityLabel: String {
        allProblems.isEmpty ? "Ornetic" : "Ornetic, \(Copy.count(allProblems.count, "thing")) \(allProblems.count == 1 ? "needs" : "need") you"
    }
    public static let openTitle = "Open Ornetic"
    public static let settingsTitle = "Settings…"
    public static let quitTitle = "Quit Ornetic"

    /// Every string the menu can show, for the banned-word check.
    public var allText: [String] {
        var out = [result?.title, result?.subtitle, undo?.title, undo?.subtitle, busyLine, more, allClear, claudeHeading, codexHeading,
                   grokRows.isEmpty ? nil : grokHeading,
                   antigravityRows.isEmpty ? nil : antigravityHeading,
                   Self.openTitle, Self.settingsTitle, Self.quitTitle].compactMap { $0 }
        for p in allProblems { out += [p.heading] + [p.subtitle].compactMap { $0 } + p.buttons.map(\.title) }
        for r in claudeRows + codexRows + grokRows + antigravityRows { out += [r.name] + [r.subtitle, r.tooltip].compactMap { $0 } }
        return out
    }
}

/// What a notification says, and what it covers.
public struct MenuNotice: Equatable, Sendable {
    public var title: String
    public var body: String
    public var keys: [String]
    public var target: MenuAction

    public init(title: String, body: String, keys: [String], target: MenuAction) {
        self.title = title; self.body = body; self.keys = keys; self.target = target
    }
}

/// Whether a fix can still run when it's clicked.
public enum MenuCheck: Equatable, Sendable {
    case ready
    /// Its problem is gone: nothing happens.
    case gone
    /// Its problem is there but different: nothing is written, and the menu says so.
    case changed
}

// MARK: - Building it

extension Presenter {
    /// Everything the menu bar shows, from the same data as the window. `input` is nil before the first scan.
    public static func menuBar(_ input: DeckInput?, state: MenuBarState = MenuBarState()) -> MenuBarModel {
        var busy: String?
        switch state.busy {
        case .idle: busy = nil
        case .blocked: busy = "Finish in Ornetic first"
        case .updating(let slug?): busy = "Updating \(input?.called(slug) ?? slug)…"
        case .updating(nil): busy = "Updating…"
        case .checking: busy = "Checking…"
        }
        if input == nil && busy == nil { busy = "Checking…" }
        guard let i = input else {
            return MenuBarModel(result: state.result, undo: state.undo, busyLine: busy, problems: [], allProblems: [], more: nil,
                                allClear: nil, claudeHeading: "Accounts", claudeRows: [], codexRows: [], fixesEnabled: false)
        }
        let all = menuProblems(i)
        let shown = Array(all.prefix(3))
        let more = all.count > 3 ? "Show \(all.count - 3) More in Ornetic" : nil
        let rows = menuRows(i)
        return MenuBarModel(result: state.result, undo: state.undo, busyLine: busy, problems: shown, allProblems: all, more: more,
                            allClear: all.isEmpty ? allClearLine(i) : nil, claudeHeading: claudeAccountsHeading(i),
                            claudeRows: rows.filter { $0.tool == .claude }, codexRows: rows.filter { $0.tool == .codex },
                            grokRows: rows.filter { $0.tool == .grok },
                            antigravityRows: rows.filter { $0.tool == .antigravity },
                            fixesEnabled: state.busy == .idle)
    }

    /// One grey line when nothing needs the user. No check mark and no full stop.
    static func allClearLine(_ i: DeckInput) -> String {
        if i.isFirstRun { return "Open Ornetic to get started" }
        let kept = i.keptInStep
        switch kept.count {
        case 0: return "No accounts use the shared servers"
        case 1: return "\(i.called(kept[0], first: true)) is up to date"
        default: return "All \(kept.count) accounts are up to date"
        }
    }

    // MARK: Accounts

    static func menuRows(_ i: DeckInput) -> [MenuRow] {
        i.visible.map { id in
            let st = i.scan.status(id.slug)
            let loggedOut = st?.kind == .notLoggedIn
            var sub: String?
            switch st?.config.status {
            case .unreadable?: sub = "Can't be read"
            case .missing?: sub = "Not opened yet"
            default: sub = loggedOut ? "Not logged in" : nil
            }
            return MenuRow(id: id.slug, name: Copy.name(id), subtitle: sub, loggedOut: loggedOut, tool: id.tool,
                           action: .perform(loggedOut ? .logIn(slug: id.slug) : .openAccount(slug: id.slug)),
                           tooltip: loggedOut ? "Log In…" : nil)
        }
    }

    // MARK: Problems

    /// Every problem, in the menu's order: changes made outside, a new account, couldn't update or behind,
    /// can't be read, then needs a key or can't be added.
    public static func menuProblems(_ i: DeckInput) -> [MenuProblem] {
        guard !i.isFirstRun else { return unreadableProblems(i) }
        return reviewProblems(i) + newAccountProblems(i) + updateProblems(i) + unreadableProblems(i) + serverProblems(i) + pluginProblems(i)
    }

    /// Accounts in a sentence: "account 3", "Default and work", or "4 accounts" for more than three.
    static func who(_ slugs: [String], _ i: DeckInput, first: Bool = false) -> String {
        slugs.count > 3 ? "\(slugs.count) accounts" : i.called(slugs, first: first)
    }

    /// Accounts in a button: "Account 3", "work" (a name stays as it was typed), "2 Accounts".
    static func whoButton(_ slugs: [String], _ i: DeckInput) -> String {
        slugs.count == 1 ? i.called(slugs[0], first: true) : "\(slugs.count) Accounts"
    }

    static func capitalized(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    /// A sentence as a clause: no full stop at the end.
    static func clause(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix(".") { t.removeLast() }
        return t
    }

    static func reviewProblems(_ i: DeckInput) -> [MenuProblem] {
        let kept = Set(i.keptInStep)
        return reviewItems(i).map { item in
            let fp = fingerprint(item, i)
            let n = item.name
            let one = item.slugs.count == 1
            func decide(_ title: String, _ d: Deck.Decision) -> MenuButton { MenuButton(title, .decide(item, d, fingerprint: fp)) }
            let keyFor = { (tag: String, slugs: [String]) in slugs.map { "\(tag)/\($0)/\(n)" } }
            switch item.kind {
            case .removedOutside:
                return MenuProblem(id: "removed/\(n)", kind: .removed, heading: "\(n) was removed from \(who(item.slugs, i))",
                                   subtitle: "Changed outside Ornetic",
                                   buttons: [decide("Add It Back", .addBack), decide("Leave It Off \(whoButton(item.slugs, i))", .leaveOff)],
                                   headingAction: nil, keys: keyFor("removed", item.slugs), target: .perform(.review), outside: true)
            case .editedOutside:
                let keepTitle = one ? "Keep \(whoButton(item.slugs, i))'s Version" : "Keep Their Versions"
                let buttons = [decide(keepTitle, .keepTheirs), decide("Use the Shared Version", .useEverywhere)]
                if changedElsewhere(item, i) {
                    let changed = item.slugs.filter { s in i.report?.rows(for: s).first { $0.name == n }?.state == .editedOutside }
                    return MenuProblem(id: "changed/\(n)", kind: .changed, heading: "\(n) was changed on \(who(item.slugs, i))",
                                       subtitle: "Changed outside Ornetic", buttons: buttons, headingAction: nil,
                                       keys: keyFor("changed", changed), target: .perform(.review), outside: true)
                }
                return MenuProblem(id: "different/\(n)", kind: .different,
                                   heading: "\(who(item.slugs, i, first: true)) \(one ? "has" : "have") a different version of \(n)",
                                   subtitle: nil, buttons: buttons, headingAction: nil, keys: [], target: .perform(.review), outside: false)
            case .extra:
                let keyLike = item.slugs.contains { s in i.scan.status(s)?.config.mcpServers[n].map(Findings.looksLikeKey) ?? false }
                let review = MenuButton("Review in Ornetic…", .perform(.review))
                let everywhere = !kept.isEmpty && kept.isSubset(of: Set(item.slugs))
                if everywhere {
                    return MenuProblem(id: "extra/\(n)", kind: .extra,
                                       heading: "\(n) is on \(kept.count == 1 ? i.called(item.slugs[0]) : "all \(kept.count) accounts") but isn't shared",
                                       subtitle: nil,
                                       buttons: [keyLike ? review : decide("Add to Shared Servers", .addToAll), decide("Leave As Is", .ignore)],
                                       headingAction: nil, keys: keyFor("extra", item.slugs), target: .perform(.review), outside: true)
                }
                return MenuProblem(id: "extra/\(n)", kind: .extra, heading: "\(n) is only on \(who(item.slugs, i))", subtitle: "It isn't shared",
                                   buttons: [keyLike ? review : decide("Add to All Accounts", .addToAll),
                                             decide("Keep on \(whoButton(item.slugs, i)) Only", .ignore)],
                                   headingAction: nil, keys: keyFor("extra", item.slugs), target: .perform(.review), outside: true)
            }
        }
    }

    /// Accounts added since the app first ran that don't use the shared servers and weren't kept separate on
    /// purpose. The default Codex home is left out until the window has added it once ("Add Codex"), which it does
    /// by itself.
    static func newAccountProblems(_ i: DeckInput) -> [MenuProblem] {
        guard let c = i.catalog, let known = i.knownAccounts else { return [] }
        return i.visible.compactMap { id in
            guard !known.contains(id.slug), c.profiles[id.slug] == nil, !i.settings.keptSeparate.contains(id.slug),
                  !(id.isCodex && id.isDefault && !i.settings.codexAdded),
                  !(id.isGrok && id.isDefault && !i.settings.grokAdded),
                  !(id.isAntigravity && id.isDefault),
                  let st = i.scan.status(id.slug), case .ok = st.config.status else { return nil }
            let use: MenuAction = id.isClaude ? .useShared(slug: id.slug) : .show(.account(id.slug))
            return MenuProblem(id: "new/\(id.slug)", kind: .newAccount,
                               heading: "\(i.called(id.slug, first: true)) doesn't use the shared servers", subtitle: nil,
                               buttons: [MenuButton("Use Shared Servers", use), MenuButton("Keep Separate", .keepSeparate(slug: id.slug))],
                               headingAction: nil, keys: ["new/\(id.slug)"], target: .show(.account(id.slug)), outside: true)
        }
    }

    /// "Couldn't update account 3", then what Sync would still do on the other accounts.
    static func updateProblems(_ i: DeckInput) -> [MenuProblem] {
        var out: [MenuProblem] = []
        let failed = failedSlugs(i)?.slugs ?? []
        if !failed.isEmpty, let p = syncChange(i, only: Set(failed)) {
            out.append(MenuProblem(id: "failed", kind: .failed, heading: "Couldn't update \(who(failed, i))", subtitle: nil,
                                   buttons: [MenuButton("Try Again", .update(slugs: failed, fingerprint: fingerprint(p)))],
                                   headingAction: nil, keys: [], target: .perform(.history), outside: false))
        }
        let rest = Set(i.keptInStep).subtracting(failed)
        guard !rest.isEmpty, let p = syncChange(i, only: rest) else { return out }
        let w = Deck.writes(p)
        let slugs = w.map(\.identitySlug).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let names = w.map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let kinds = Set(w.map { kindWord($0.kind) })
        let fp = fingerprint(p)
        let update = { (title: String) in MenuButton(title, .update(slugs: slugs, fingerprint: fp)) }
        let one = slugs.count == 1
        let whoLine = who(slugs, i), whoFirst = who(slugs, i, first: true), whoBtn = whoButton(slugs, i)
        var heading: String, subtitle: String?, button: MenuButton
        if names.count == 1, kinds.count == 1, let n = names.first, let k = kinds.first {
            switch k {
            case "adds":
                heading = "\(whoFirst) \(one ? "is" : "are") missing \(n)"; button = update("Add \(n) to \(whoBtn)")
            case "removes":
                heading = "\(n) is still on \(whoLine)"; subtitle = "It's no longer shared"; button = update("Remove \(n) from \(whoBtn)")
            default:
                heading = "\(whoFirst) \(one ? "has" : "have") an older \(n)"; button = update("Update \(n) on \(whoBtn)")
            }
        } else {
            heading = one ? "\(whoFirst) needs \(Copy.count(w.count, "update"))" : "\(slugs.count) accounts need updates"
            var parts: [String] = []
            for k in ["adds", "removes", "updates"] {
                let ns = w.filter { kindWord($0.kind) == k }.map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                if !ns.isEmpty { parts.append("\(k) \(Copy.list(ns))") }
            }
            subtitle = capitalized(parts.joined(separator: ", "))
            button = kinds.contains("removes") ? MenuButton("Review in Ornetic…", .show(.page(.servers))) : update("Update \(whoBtn)")
        }
        out.append(MenuProblem(id: "behind", kind: .behind, heading: heading, subtitle: subtitle, buttons: [button], headingAction: nil,
                               keys: [], target: .show(.page(.servers)), outside: false))
        return out
    }

    static func kindWord(_ k: OpKind) -> String {
        switch k {
        case .mcpAdd: "adds"
        case .mcpRemove: "removes"
        default: "updates"
        }
    }

    static func unreadableProblems(_ i: DeckInput) -> [MenuProblem] {
        i.visible.compactMap { id in
            guard case .unreadable? = i.scan.status(id.slug)?.config.status else { return nil }
            let file = id.tool.configFileName
            return MenuProblem(id: "unreadable/\(id.slug)", kind: .unreadable, heading: "\(i.called(id.slug, first: true))'s \(file) can't be read",
                               subtitle: "Ornetic won't change it until it can be read", buttons: [],
                               headingAction: .show(.account(id.slug)), keys: ["unreadable/\(id.slug)"],
                               target: .show(.account(id.slug)), outside: false)
        }
    }

    static func serverProblems(_ i: DeckInput) -> [MenuProblem] {
        var out: [MenuProblem] = []
        let keys = missingKeys(i), bad = invalid(i)
        for name in Set(keys.keys).union(bad.keys).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            guard let id = i.catalog?.serverID(named: name) else { continue }
            if let why = bad[name] {
                out.append(MenuProblem(id: "invalid/\(name)", kind: .invalid, heading: "\(name) can't be added", subtitle: clause(serverProblem(why)),
                                       buttons: [MenuButton("Edit…", .perform(.editServer(serverId: id)))], headingAction: nil, keys: [],
                                       target: .perform(.editServer(serverId: id)), outside: false))
            } else if let slugs = keys[name] {
                out.append(MenuProblem(id: "key/\(name)", kind: .needsKey, heading: "\(name) needs a key",
                                       subtitle: slugs.count > 1 && slugs.count == i.keptInStep.count ? "No account can use it yet"
                                           : "\(who(Deck.claudeFirst(slugs, i.scan), i, first: true)) can't use it yet",
                                       buttons: [MenuButton("Add Key…", .perform(.addKey(serverId: id)))], headingAction: nil, keys: [],
                                       target: .perform(.addKey(serverId: id)), outside: false))
            }
        }
        return out
    }

    /// Plugin sync (plan §2.12), from `Findings.plugins`: stopped, then each folder that's missing plugins, then one
    /// line each for options to enter, plugins Ornetic can't change and proven updates (counting plugins, not folders).
    /// All open the Plugins page and never notify: automatic installs post their own notice.
    static func pluginProblems(_ i: DeckInput) -> [MenuProblem] {
        let p = i.plugins
        let found = Findings.plugins(p.report, halts: p.halts, historyDamaged: p.historyDamaged)
        let page = MenuAction.show(.page(.plugins))
        func problem(_ id: String, _ kind: MenuProblem.Kind, _ heading: String, _ subtitle: String?) -> MenuProblem {
            MenuProblem(id: id, kind: kind, heading: heading, subtitle: subtitle, buttons: [], headingAction: page, keys: [],
                        target: page, outside: false)
        }
        func plugins(_ f: [Finding]) -> [String] {
            var seen = Set<String>()
            return f.compactMap { $0.paths.first }.compactMap { PluginID($0)?.name }.filter { seen.insert($0).inserted }
        }
        var out: [MenuProblem] = []
        for f in Findings.codexPlugins(i.codexPlugins) {
            out.append(problem("plugins/codex/"+f.id, f.kind == .pluginSyncHalted ? .pluginHalted:.pluginsMissing, f.title, clause(f.detail)))
        }
        for f in Findings.grokPlugins(i.grokPlugins) {
            let kind: MenuProblem.Kind
            switch f.kind {
            case .pluginSyncHalted: kind = .pluginHalted
            case .pluginsMissing: kind = .pluginsMissing
            case .pluginNeedsSetup: kind = .pluginNeedsSetup
            case .pluginBlocked: kind = .pluginBlocked
            case .pluginUpdateAvailable: kind = .pluginUpdate
            default: kind = .pluginBlocked
            }
            out.append(problem("plugins/grok/" + f.id, kind, f.title, clause(f.detail)))
        }
        if found.contains(where: { $0.kind == .pluginSyncHalted }) {
            out.append(problem("plugins/halted", .pluginHalted, "Plugin sync stopped",
                               p.historyDamaged ? "Start a new history file to continue" : "Check the plugins it names, then resume"))
        }
        for f in found where f.kind == .pluginsMissing {
            out.append(problem("plugins/missing/\(f.identitySlug)", .pluginsMissing, f.title, f.detail))
        }
        let groups: [(Finding.Kind, MenuProblem.Kind, String, (Int) -> String)] = [
            (.pluginNeedsSetup, .pluginNeedsSetup, "setup", { $0 == 1 ? "1 plugin needs options entered" : "\($0) plugins need options entered" }),
            (.pluginBlocked, .pluginBlocked, "blocked", { $0 == 1 ? "Ornetic can't change 1 plugin" : "Ornetic can't change \($0) plugins" }),
            (.pluginUpdateAvailable, .pluginUpdate, "updates", { $0 == 1 ? "1 plugin update available" : "\($0) plugin updates available" }),
        ]
        for (fk, mk, id, heading) in groups {
            let f = found.filter { $0.kind == fk }
            guard !f.isEmpty else { continue }
            let names = plugins(f)
            out.append(problem("plugins/\(id)", mk, heading(names.count), Copy.list(names)))
        }
        return out
    }

    // MARK: Fingerprints

    /// The problem a Review choice was offered for: its kind, server, accounts, and each account's definition.
    static func fingerprint(_ item: Deck.ReviewItem, _ i: DeckInput) -> String {
        var parts = [item.kind.rawValue, item.name]
        for s in item.slugs.sorted() {
            let row = i.report?.rows(for: s).first { $0.name == item.name }
            let actual = row?.actual ?? i.scan.status(s)?.config.mcpServers[item.name]
            parts.append("\(s)=\(actual.map(Normalizer.hash) ?? "-")>\(row?.desired.map(Normalizer.hash) ?? "-")")
        }
        return String(Hashing.sha256Hex(parts.joined(separator: "\n")).prefix(16))
    }

    /// What an update would write, step by step.
    public static func fingerprint(_ p: ChangePlan) -> String {
        let steps = Deck.writes(p).map { "\($0.kind.rawValue)|\($0.identitySlug)|\($0.name)|\($0.newDef.map(Normalizer.hash) ?? "-")|\($0.oldDef.map(Normalizer.hash) ?? "-")" }
        return String(Hashing.sha256Hex(steps.sorted().joined(separator: "\n")).prefix(16))
    }

    /// Finds a fix's problem again in fresh data. Choices that only open something are always ready.
    public static func menuCheck(_ action: MenuAction, problemID: String, _ i: DeckInput) -> MenuCheck {
        guard action.isFix, action != .undo else { return .ready }
        guard let p = menuProblems(i).first(where: { $0.id == problemID }) else { return .gone }
        return p.buttons.contains { $0.action == action } ? .ready : .changed
    }

    /// The Undo row's grey second line: the server, or who the change was for.
    public static func menuUndoSubtitle(_ a: MenuAction, _ i: DeckInput) -> String {
        switch a {
        case .decide(let item, _, _): item.name
        case .update(let slugs, _): whoButton(slugs, i)
        case .useShared(let slug), .keepSeparate(let slug): i.called(slug, first: true)
        default: ""
        }
    }

    // MARK: Notifications

    /// What one notification says for these new problems: the heading and its subtitle for one, or a count
    /// and the first heading for several. Only names, never keys, addresses, emails or paths.
    public static func menuNotice(_ problems: [MenuProblem]) -> MenuNotice? {
        let ps = problems.filter { !$0.keys.isEmpty }
        guard let first = ps.first else { return nil }
        let keys = ps.flatMap(\.keys)
        if ps.count == 1 {
            let body = first.outside ? (first.kind == .newAccount ? "Added outside Ornetic" : "Changed outside Ornetic")
                                     : (first.subtitle ?? "Open Ornetic to see why")
            return MenuNotice(title: first.heading, body: body, keys: keys, target: first.target)
        }
        let title = ps.allSatisfy(\.outside) ? "\(ps.count) changes outside Ornetic" : "\(ps.count) things need you"
        return MenuNotice(title: title, body: "\(first.heading), and \(ps.count - 1) more", keys: keys, target: .show(nil))
    }

    /// The notification for a fix from the menu that didn't finish while the window was closed.
    public static func failedNotice(_ button: String) -> MenuNotice {
        MenuNotice(title: "Couldn't finish \(button)", body: "Open Ornetic to see why", keys: [], target: .perform(.history))
    }
}

// MARK: - As text

extension MenuBarModel {
    /// The menu as text, for `pdctl menu` and tests: problems with their buttons indented, then the accounts.
    public func render(showKeys: Bool = false) -> String {
        var lines: [String] = []
        lines.append(accessibilityLabel + (dot ? "  ●" : ""))
        lines.append("")
        if let r = result { lines.append(r.title); if let s = r.subtitle { lines.append("  \(s)") } }
        if let u = undo { lines.append(u.title); lines.append("  \(u.subtitle)") }
        if let b = busyLine { lines.append("(\(b))") }
        for p in problems {
            lines.append("⚠ \(p.heading)\(p.headingAction != nil ? "  →" : "")")
            if let s = p.subtitle { lines.append("  \(s)") }
            for b in p.buttons { lines.append("    [\(b.title)]\(fixesEnabled || !b.action.isFix ? "" : " (off)")") }
            if showKeys && !p.keys.isEmpty { lines.append("    keys: \(p.keys.joined(separator: " "))") }
        }
        if let m = more { lines.append("[\(m)]") }
        if let a = allClear { lines.append(a) }
        func group(_ heading: String, _ rows: [MenuRow]) {
            guard !rows.isEmpty else { return }
            lines.append("")
            lines.append(heading)
            for r in rows { lines.append("  \(r.name)\(r.subtitle.map { " — \($0)" } ?? "")\(r.loggedOut ? "  (dimmed)" : "")") }
        }
        group(claudeHeading, claudeRows)
        group(codexHeading, codexRows)
        group(grokHeading, grokRows)
        group(antigravityHeading, antigravityRows)
        lines += ["", Self.openTitle, "\(Self.settingsTitle)  ⌘,", "—", "\(Self.quitTitle)  ⌘Q"]
        return lines.joined(separator: "\n")
    }
}
