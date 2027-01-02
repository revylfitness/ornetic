import Foundation
import ProfileKit
import DeckPresenter

/// What the pages' switches and buttons do. Each one is a single change with Undo.
extension AppModel {
    public nonisolated static func switchKey(server name: String, slug: String) -> String { "server/\(name)/\(slug)" }
    public nonisolated static func switchKey(item: String, slug: String) -> String { "\(item)/\(slug)" }

    // MARK: Servers

    /// A server's switch for one account. The switch shows where the user put it until the change is done,
    /// then whatever is true: a change that failed puts it back, with the reason in an alert.
    public func flipServer(_ name: String, id: String, slug: String, on: Bool) async {
        let key = Self.switchKey(server: name, slug: slug)
        guard !busy else { return }
        flipping[key] = on
        await changeServer(name, id: id, slug: slug, on: on)
        flipping[key] = nil
    }

    /// "Use Shared…": asks, then replaces this account's version with the shared one.
    public func askUseShared(_ name: String, id: String, slug: String) {
        guard let seen = input, !busy else { return }
        let key = Self.switchKey(server: name, slug: slug)
        ask = Ask(confirmation: Presenter.replaceServerConfirmation(name: name, slug: slug, seen)) { [weak self] in
            guard let self else { return }
            flipping[key] = true
            await changeServer(name, id: id, slug: slug, on: true, reviewed: seen)
            flipping[key] = nil
        }
    }

    /// "Remove Server…": asks, then takes the server off every account and out of the list.
    public func askRemoveServer(_ id: String) {
        guard let input, let s = input.catalog?.servers[id], !busy else { return }
        ask = Ask(confirmation: Presenter.removeServerConfirmation(name: s.name, id: id, input)) { [weak self] in
            await self?.deleteServer(id)
        }
    }

    /// Puts a server that only some accounts have into the shared list and onto every account. The version most
    /// accounts have becomes the shared one; an account with another version keeps it until asked ("Use Shared…").
    @discardableResult
    public func addToEveryAccount(_ name: String) async -> Bool {
        guard let before = input, let found = Presenter.foundDefinition(name, before) else { return false }
        let catalog = before.catalog
        let visible = before.visible.map(\.slug)
        let copies = visible.map { before.scan.status($0)?.config.mcpServers[name] }
        let result = await run { ctx in
            guard ctx.catalog == catalog, visible.map({ ctx.scan.status($0)?.config.mcpServers[name] }) == copies else {
                throw PDError.precondition(Self.staleMessage)
            }
            var c: Catalog
            if let existing = ctx.catalog { c = existing } else {
                // Before there's a list: an empty one that every account follows.
                c = Deck.simpleImport(scan: ctx.scan, settings: ctx.settings).catalog
                c.servers = [:]
                for k in c.sets.keys { c.sets[k]!.serverIds = [] }
            }
            guard !c.servers.values.contains(where: { $0.name == name }) else { throw PDError.precondition(Self.staleMessage) }
            let id = Deck.addServer(name: name, def: found.def, catalog: &c)
            for slug in visible {
                guard let st = ctx.scan.status(slug), case .ok = st.config.status else { continue }
                // A Codex or Grok Build account whose copy is left alone, or that can't take this version, isn't turned on.
                if ctx.scan.identity(slug)?.isCodex == true {
                    guard st.config.canJoinList(name), case .success = CodexServer.compared(found.def) else { continue }
                } else if ctx.scan.identity(slug)?.isGrok == true {
                    guard st.config.canJoinList(name), case .success = GrokServer.compared(name: name, found.def) else { continue }
                } else if ctx.scan.identity(slug)?.isAntigravity == true {
                    guard case .success = AntigravityServer.compared(found.def) else { continue }
                }
                if c.profiles[slug] == nil { c.profiles[slug] = Catalog.ProfileSpec() }
                Deck.include(id, slug: slug, catalog: &c)
            }
            let plan = Deck.changePlan(scan: ctx.scan, old: ctx.catalog.map(ctx.report), new: ctx.report(c), title: "Add \(name) to every account")
            return (plan, c)
        }
        return result.plan?.status == .applied
    }

    // MARK: Shared files and folders

    /// A page's switch for one account. Turning it on asks first when the account would lose something of its own.
    public func flipShared(_ item: String, slug: String, on: Bool) async {
        guard let input, !busy else { return }
        let key = Self.switchKey(item: item, slug: slug)
        if on, let question = Presenter.shareConfirmation(item, slug: slug, input) {
            let seen = self.seen(item, slug: slug)
            flipping[key] = true
            ask = Ask(confirmation: question, key: key) { [weak self] in
                guard let self else { return }
                flipping[key] = true
                await changeShared(item, slug: slug, on: true, seen: seen)
                flipping[key] = nil
            }
            return
        }
        flipping[key] = on
        await changeShared(item, slug: slug, on: on)
        flipping[key] = nil
    }
}
