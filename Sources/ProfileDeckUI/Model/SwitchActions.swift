import Foundation
import ProfileKit
import DeckPresenter

/// What an account's copy of a shared file or folder looked like when the user decided, so a change that
/// raced with another app is refused instead of overwriting something they never saw.
public struct FileSeen: Equatable, Sendable {
    public var local: String?
    public var shared: String?
}

extension AppModel {
    nonisolated static let staleMessage = "This changed while you were looking at it. Try again."

    nonisolated static func fingerprint(_ url: URL) -> String? {
        guard FileOps.entryExists(url) else { return nil }
        return url.standardizedFileURL.path + "|" + (FileOps.readLink(url) ?? "file") + "|" + (FileOps.treeHash(url) ?? "unreadable")
    }

    // MARK: Servers

    /// Turns one server on or off for one account. On adds the shared version (replacing a different one the
    /// account had; the old one is backed up). Off removes the server from that account. Either way only this
    /// account and this server are touched, and Undo puts back exactly what was there.
    ///
    /// `reviewed` is what the user was looking at when they decided (pass it from a confirmation); the change is
    /// refused if that server or the list changed since. Returns true only if the change really happened.
    @discardableResult
    public func changeServer(_ name: String, id: String, slug: String, on: Bool, reviewed: DeckInput? = nil) async -> Bool {
        guard let before = reviewed ?? input, let catalog = before.catalog else { return false }
        let actual = before.scan.status(slug)?.config.mcpServers[name]
        let oldRow = before.report?.rows(for: slug).first { $0.name == name }
        let result = await run(quietIfPartial: true) { ctx in
            guard ctx.catalog == catalog, ctx.scan.status(slug)?.config.mcpServers[name] == actual,
                  ctx.report(catalog).rows(for: slug).first(where: { $0.name == name }) == oldRow else {
                throw PDError.precondition(Self.staleMessage)
            }
            guard let status = ctx.scan.status(slug), case .ok = status.config.status else {
                throw PDError.precondition("Open \(Presenter.appName(ctx.scan.identities.first { $0.slug == slug }?.tool ?? .claude)) with this account once, then try again.")
            }
            guard Deck.isExpressible(id, catalog: catalog) else {
                throw PDError.precondition("This server differs between accounts. Use Edit to change it.")
            }
            let account = ctx.scan.identities.first { $0.slug == slug }.map(Copy.name) ?? slug
            var target = catalog
            if on {
                // An account that shares nothing yet gets this one server, not every server from now on.
                if target.profiles[slug] == nil { target.profiles[slug] = Catalog.ProfileSpec() }
                Deck.include(id, slug: slug, catalog: &target)
                guard let desired = ctx.report(target).desired[slug]?[name], desired.problem == nil, let def = desired.canonical else {
                    throw PDError.precondition("This server's details need attention first. Use Edit to check them.")
                }
                let same = actual.map { Normalizer.equal($0, def) } ?? true
                let op = PlanOp(kind: same ? .mcpAdd : .mcpReplace, identitySlug: slug, name: name, catalogId: id, newDef: def, oldDef: same ? nil : actual)
                return (ChangePlan(title: same ? "Add \(name) to \(account)" : "Replace \(name) on \(account)", ops: [op]), target)
            }
            Deck.exclude(id, slug: slug, catalog: &target)
            let ops = actual == nil ? [] : [PlanOp(kind: .mcpRemove, identitySlug: slug, name: name, oldDef: actual)]
            return (ChangePlan(title: "Remove \(name) from \(account)", ops: ops), target)
        }
        return await settle(result, on ? "Couldn't add \(name)." : "Couldn't remove \(name).")
    }

    /// A switch either happens or it doesn't. If its change stopped part-way (the account's file couldn't be
    /// written, say), what did happen is taken back, and the reason is shown.
    private func settle(_ result: (ok: Bool, plan: ChangePlan?, failure: String?), _ what: String) async -> Bool {
        guard let plan = result.plan else { return false }
        if plan.status == .applied { return true }
        let back = await undo(plan.id) != nil
        let why = result.failure.map { " " + ($0.hasSuffix(".") ? $0 : $0 + ".") } ?? ""
        show(message: what + why + (back ? "" : " Part of it may have happened. Settings ▸ History shows what changed."))
        return false
    }

    /// Turns a server on for every account that doesn't have the shared version yet, as one change.
    /// Accounts with a different version of their own are left alone (they ask first, one at a time).
    @discardableResult
    public func turnOnForAll(_ name: String, id: String) async -> Bool {
        guard let before = input, let catalog = before.catalog, Deck.isExpressible(id, catalog: catalog) else { return false }
        let slugs = Presenter.canTurnOnForAll(name: name, id: id, before)
        guard !slugs.isEmpty else { return false }
        let result = await run { ctx in
            guard ctx.catalog == catalog else { throw PDError.precondition(Self.staleMessage) }
            var target = catalog
            for slug in slugs {
                guard ctx.scan.status(slug)?.config.mcpServers[name] == before.scan.status(slug)?.config.mcpServers[name] else {
                    throw PDError.precondition(Self.staleMessage)
                }
                if target.profiles[slug] == nil { target.profiles[slug] = Catalog.ProfileSpec() }
                Deck.include(id, slug: slug, catalog: &target)
            }
            let report = ctx.report(target)
            var ops: [PlanOp] = []
            for slug in slugs {
                guard let desired = report.desired[slug]?[name], desired.problem == nil, let def = desired.canonical else {
                    throw PDError.precondition("This server's details need attention first. Use Edit to check them.")
                }
                let actual = ctx.scan.status(slug)?.config.mcpServers[name]
                let same = actual.map { Normalizer.equal($0, def) } ?? true
                ops.append(PlanOp(kind: same ? .mcpAdd : .mcpReplace, identitySlug: slug, name: name, catalogId: id, newDef: def, oldDef: same ? nil : actual))
            }
            return (ChangePlan(title: "Add \(name) to \(Copy.count(slugs.count, "account"))", ops: ops), target)
        }
        return result.plan?.status == .applied
    }

    // MARK: Shared files and folders

    /// What `slug`'s copy of a shared item, and the shared one, look like right now. Call this when the user
    /// clicks (or when a confirmation opens), never while drawing.
    public func seen(_ item: String, slug: String) -> FileSeen? {
        guard let input, let i = input.identity(slug) else { return nil }
        if (i.isCodex || i.isGrok || i.isAntigravity) && item == "skills" {
            return FileSeen(local: Self.codexSkillsPrint(env, i), shared: nil)
        }
        if i.isGrok && item == "agents" {
            return FileSeen(local: Self.grokAgentsPrint(env, i), shared: nil)
        }
        return FileSeen(local: Self.fingerprint(i.dir.appendingPathComponent(Self.localName(item, i))),
                        shared: Self.fingerprint(input.shared.folder.appendingPathComponent(item)))
    }

    /// The account's own name for a shared item: Codex's and Grok Build's instructions are `AGENTS.md`.
    nonisolated static func localName(_ item: String, _ i: Identity) -> String {
        (i.isCodex || i.isGrok) && item == CodexSkills.sharedInstructions ? CodexSkills.instructions : item
    }

    /// Where each shared skill stands in a Codex account, in one string, to notice a change since the user looked.
    /// Reads only names and the empty folders' modes.
    nonisolated static func codexSkillsPrint(_ env: PDEnvironment, _ i: Identity) -> String {
        let s = CodexSkills.survey(env, codexHome: i.dir, tool: i.tool)
        return (s.free.map { "free " + $0.path } + s.emptyInTheWay.map { "empty \($0.skill.path) \($0.mode)" }
                + s.linked.map { "linked " + $0.path } + [s.folderProblem ?? ""]).joined(separator: "\n")
    }

    /// A Codex or Antigravity account's shared skills. On links every shared skill it doesn't have (and, unless `newOnly`,
    /// replaces the empty folders in their way, which the user was asked about). Off removes only the links the
    /// app made. Nil when there's nothing to change.
    nonisolated static func codexSkillsPlan(_ env: PDEnvironment, _ identity: Identity, on: Bool, seen: FileSeen?,
                                            newOnly: Bool = false) throws -> (plan: ChangePlan, catalog: Catalog?)? {
        if let seen, seen.local != codexSkillsPrint(env, identity) { throw PDError.precondition(staleMessage) }
        let slug = identity.slug
        let account = Copy.name(identity)
        let record = CodexSkills.record(env, slug: slug, tool: identity.tool)
        let s = CodexSkills.survey(env, codexHome: identity.dir, tool: identity.tool)
        var op: PlanOp
        let title: String
        if on {
            if let why = s.folderProblem { throw PDError.precondition(why) }
            let items = CodexSkills.linkItems(s.free) + (newOnly ? [] : CodexSkills.linkItems(s.emptyInTheWay))
            if record.on && items.isEmpty { return nil }
            op = PlanOp(kind: .linkList, identitySlug: slug, name: "skills", argument: "on")
            op.linkItems = items
            title = newOnly ? "Add new shared skills to \(account)" : "Share skills with \(account)"
        } else {
            guard record.on || !record.links.isEmpty else { return nil }
            op = PlanOp(kind: .unlinkList, identitySlug: slug, name: "skills", argument: "off")
            op.linkItems = record.links
            title = "Stop sharing skills with \(account)"
        }
        return (ChangePlan(title: title, ops: [op]), nil)
    }

    /// The account status's Add: links the new shared skills a Codex account doesn't have yet.
    @discardableResult
    public func addNewCodexSkills(_ slug: String) async -> Bool {
        let result = await run { ctx in
            guard let identity = ctx.scan.identities.first(where: { $0.slug == slug && $0.isCodex }) else { return nil }
            return try Self.codexSkillsPlan(ctx.env, identity, on: true, seen: nil, newOnly: true)
        }
        return result.plan?.status == .applied
    }

    /// Where each shared agent stands in a Grok Build account, to catch concurrent changes before applying.
    nonisolated static func grokAgentsPrint(_ env: PDEnvironment, _ i: Identity) -> String {
        let s = GrokAgents.survey(env, grokHome: i.dir)
        return (s.free.map { "free " + $0.path } + s.linked.map { "linked " + $0.path }
                + [s.folderProblem ?? ""]).joined(separator: "\n")
    }

    /// A Grok Build account's shared per-agent links (`$GROK_HOME/agents/*.md`).
    nonisolated static func grokAgentsPlan(_ env: PDEnvironment, _ identity: Identity, on: Bool, seen: FileSeen?,
                                           newOnly: Bool = false) throws -> (plan: ChangePlan, catalog: Catalog?)? {
        if let seen, seen.local != grokAgentsPrint(env, identity) { throw PDError.precondition(staleMessage) }
        let slug = identity.slug
        let account = Copy.name(identity)
        let record = GrokAgents.record(env, slug: slug)
        let s = GrokAgents.survey(env, grokHome: identity.dir)
        var op: PlanOp
        let title: String
        if on {
            if let why = s.folderProblem { throw PDError.precondition(why) }
            let items = GrokAgents.linkItems(s.free)
            if record.on && items.isEmpty { return nil }
            op = PlanOp(kind: .linkList, identitySlug: slug, name: "agents", argument: "on")
            op.linkItems = items
            title = newOnly ? "Add new shared agents to \(account)" : "Share agents with \(account)"
        } else {
            guard record.on || !record.links.isEmpty else { return nil }
            op = PlanOp(kind: .unlinkList, identitySlug: slug, name: "agents", argument: "off")
            op.linkItems = record.links
            title = "Stop sharing agents with \(account)"
        }
        return (ChangePlan(title: title, ops: [op]), nil)
    }

    /// The account status's Add: links the new shared skills a Grok Build account doesn't have yet.
    @discardableResult
    public func addNewGrokSkills(_ slug: String) async -> Bool {
        let result = await run { ctx in
            guard let identity = ctx.scan.identities.first(where: { $0.slug == slug && $0.isGrok }) else { return nil }
            return try Self.codexSkillsPlan(ctx.env, identity, on: true, seen: nil, newOnly: true)
        }
        return result.plan?.status == .applied
    }

    /// The account status's Add: links the new shared agents a Grok Build account doesn't have yet.
    @discardableResult
    public func addNewGrokAgents(_ slug: String) async -> Bool {
        let result = await run { ctx in
            guard let identity = ctx.scan.identities.first(where: { $0.slug == slug && $0.isGrok }) else { return nil }
            return try Self.grokAgentsPlan(ctx.env, identity, on: true, seen: nil, newOnly: true)
        }
        return result.plan?.status == .applied
    }

    /// The account status's Add: links the new shared skills an Antigravity account doesn't have yet.
    @discardableResult
    public func addNewAntigravitySkills(_ slug: String) async -> Bool {
        let result = await run { ctx in
            guard let identity = ctx.scan.identities.first(where: { $0.slug == slug && $0.isAntigravity }) else { return nil }
            return try Self.codexSkillsPlan(ctx.env, identity, on: true, seen: nil, newOnly: true)
        }
        return result.plan?.status == .applied
    }

    /// Shares one item (skills, settings.json…) with one account, or gives the account a separate copy.
    /// Sharing moves whatever the account had into a backup; Undo puts it back exactly.
    @discardableResult
    public func changeShared(_ item: String, slug: String, on: Bool, seen: FileSeen? = nil) async -> Bool {
        guard let seen = seen ?? self.seen(item, slug: slug) else { return false }
        let result = await run { ctx in
            guard let identity = ctx.scan.identities.first(where: { $0.slug == slug }), LinkItem.named(item) != nil else { return nil }
            if identity.isCodex {
                // Codex takes the shared skills (one link each, next to its own) and the shared instructions only.
                if item == "skills" { return try Self.codexSkillsPlan(ctx.env, identity, on: on, seen: seen) }
                guard item == CodexSkills.sharedInstructions else { throw PDError.refused("Codex doesn't use the shared \(Presenter.itemName(item)).") }
            } else if identity.isGrok {
                if item == "skills" { return try Self.codexSkillsPlan(ctx.env, identity, on: on, seen: seen) }
                if item == "agents" { return try Self.grokAgentsPlan(ctx.env, identity, on: on, seen: seen) }
                guard item == CodexSkills.sharedInstructions else { throw PDError.refused("Grok Build doesn't use the shared \(Presenter.itemName(item)).") }
            } else if identity.isAntigravity {
                if item == "skills" { return try Self.codexSkillsPlan(ctx.env, identity, on: on, seen: seen) }
                throw PDError.refused("Antigravity doesn't use the shared \(Presenter.itemName(item)).")
            }
            let local = Self.localName(item, identity)
            let sourceName = local == item ? nil : item
            let source = LinkConfig.load(ctx.env).source
            guard Self.fingerprint(identity.dir.appendingPathComponent(local)) == seen.local,
                  Self.fingerprint(source.appendingPathComponent(item)) == seen.shared else {
                throw PDError.precondition(Self.staleMessage)
            }
            let status = LinkInspector.status(name: local, folder: identity.dir, source: source, sourceName: sourceName)
            switch (on, status) {
            case (_, .source): throw PDError.precondition("The shared files are kept in this account.")
            case (true, .notInSource): throw PDError.precondition("There's nothing shared to use yet.")
            case (true, .shared), (false, .ownIdentical), (false, .ownDifferent), (false, .missing), (false, .notInSource): return nil
            case (false, .sharedElsewhere), (false, .broken): throw PDError.precondition(Self.staleMessage)
            default: break
            }
            var op = PlanOp(kind: on ? .link : .unlink, identitySlug: slug, name: local, sourcePath: on ? source.path : nil)
            op.linkSourceName = on ? sourceName : nil
            return (ChangePlan(title: Presenter.sharingTitle([item], account: Copy.name(identity), shared: on), ops: [op]), nil)
        }
        return result.plan?.status == .applied
    }
}
