import Foundation

extension GrokPluginService {
    /// Prepares up to 16 independent missing plugin installs in one ordered chain.
    public func prepareInstalls(member: String, desired: [String]) throws -> [GrokPluginReview] {
        try cpRequire(
            !desired.isEmpty && desired.count <= 16 && Set(desired).count == desired.count,
            "Select up to 16 distinct missing plugins.")
        var reviews = [GrokPluginReview]()
        do {
            for id in desired {
                reviews.append(try prepareStep(
                    member: member, desired: id, action: .install, previous: reviews.map(\.plan), notes: []))
            }
            return reviews
        } catch {
            for r in reviews { try? discard(r.id) }
            throw error
        }
    }

    /// Prepares a chained marketplace + plugin update:
    /// Step 1 updates `marketplace-cache/<cacheID>`, and Steps 2..N update each non-skipped, non-ambiguous
    /// installed plugin listed for that marketplace (capped at 63 plugin steps; Grok-only plugins stay untouched).
    public func prepareUpdates(member mid: String, market: String) throws -> [GrokPluginReview] {
        let m = try member(mid)
        try cpRequire(m.blocked == nil, m.blocked ?? "This account is unavailable.")
        let marketRows = m.rows.filter { $0.grokMarketName == market }
        guard let anchorRow = marketRows.first(where: { $0.actions.contains(.updateMarketplace) }) else {
            throw CPError.refused("No eligible marketplace matches this update. Review this account again.")
        }

        let allEligible = marketRows
            .filter { $0.state == "installed" && $0.actions.contains(.updatePlugin) }
            .sorted { $0.grokID < $1.grokID }
        let ambiguous = marketRows
            .filter { $0.state == "installed" && !$0.actions.contains(.updatePlugin) }
            .map(\.grokID)
            .sorted()
        let grokOnlyInMarket = m.extra.filter { PluginID($0)?.marketplace == market }.sorted()

        let maxPlugins = 63
        let capped = allEligible.count > maxPlugins
        let selected = Array(allEligible.prefix(maxPlugins))

        var step1Notes = [String]()
        if !grokOnlyInMarket.isEmpty {
            step1Notes.append(
                "Grok Build-only plugins in this marketplace remain untouched: " + grokOnlyInMarket.joined(separator: ", ") + ".")
        }
        if !ambiguous.isEmpty {
            step1Notes.append(
                "Skipped ambiguous plugin names (update directly in Grok Build): " + ambiguous.joined(separator: ", ") + ".")
        }
        if capped {
            step1Notes.append(
                "Capped at \(maxPlugins) plugin update steps; prepare another review for the remaining \(allEligible.count - maxPlugins).")
        }

        var reviews = [GrokPluginReview]()
        do {
            let step1 = try prepareStep(
                member: mid, desired: anchorRow.claudeID, action: .updateMarketplace, previous: [], notes: step1Notes)
            reviews.append(step1)
            for row in selected {
                let next = try prepareStep(
                    member: mid, desired: row.claudeID, action: .updatePlugin,
                    previous: reviews.map(\.plan), notes: [])
                reviews.append(next)
            }
            return reviews
        } catch {
            for r in reviews { try? discard(r.id) }
            throw error
        }
    }

    public func reviews(_ last: String) throws -> [GrokPluginReview] {
        let p = try store.load(last)
        try cpRequire(
            p.prerequisites.count <= 63 && Set(p.prerequisites + [last]).count == p.prerequisites.count + 1,
            "Invalid review dependencies.")
        return try (p.prerequisites + [p.id]).map(review)
    }

    func checkPrerequisites(_ p: GrokPluginPlan, member: GrokPluginMember, key: Data) throws {
        guard !p.prerequisites.isEmpty else { return }
        let es = try store.events()
        var last = [String: GrokPluginPlan]()
        for id in p.prerequisites {
            let prior = try store.load(id)
            try cpRequire(
                prior.memberIdentity == p.memberIdentity && prior.group == p.group
                    && es.contains { $0.plan == id && $0.member == p.member && $0.receipt?.outcome.satisfied == true },
                "An earlier step is incomplete. Prepare a fresh review.")
            last[prior.grokMarketName] = prior
        }
        for proof in last.values {
            let now = try observation(
                member, market: proof.grokMarketName, name: proof.plugin,
                remote: proof.remote, configuredURL: proof.configuredURL,
                expectedCacheID: proof.cacheID, key: key)
            try cpRequire(
                now.image == proof.after.image,
                "Previously verified plugin files changed. Prepare a new review.")
        }
    }

    public func pendingReviews(_ last: String) throws -> [GrokPluginReview] {
        let rs = try reviews(last)
        guard let lastReview = rs.last else { return [] }
        let es = try store.events()
        let p = lastReview.plan
        let m = try member(p.member)
        let key = try store.key()
        var waiting = [GrokPluginReview]()
        for r in rs {
            let records = es.filter { $0.plan == r.id }
            if let end = records.compactMap(\.receipt).last {
                try cpRequire(
                    end.outcome.satisfied && waiting.isEmpty,
                    "A step is stale, interrupted or failed. Prepare a new review.")
            } else {
                try cpRequire(!records.contains { $0.kind == .intent }, "An interrupted step needs recovery.")
                waiting.append(r)
            }
        }
        if let next = waiting.first {
            try checkPrerequisites(next.plan, member: m, key: key)
            try cpRequire(
                try observation(
                    m, market: next.plan.grokMarketName, name: next.plan.plugin,
                    remote: next.plan.remote, configuredURL: next.plan.configuredURL,
                    expectedCacheID: next.plan.before.image.cacheID, key: key) == next.plan.before,
                "This account changed since review.")
        } else {
            var lastByMarket = [String: GrokPluginPlan]()
            for r in rs { lastByMarket[r.plan.grokMarketName] = r.plan }
            for (_, step) in lastByMarket {
                let now = try observation(
                    m, market: step.grokMarketName, name: step.plugin,
                    remote: step.remote, configuredURL: step.configuredURL,
                    expectedCacheID: step.cacheID, key: key)
                try cpRequire(
                    now.config == p.after.config && now.image == step.after.image,
                    "The account moved since the final verified checkpoint.")
            }
        }
        return waiting
    }

    public func discard(_ id: String) throws {
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        _ = try store.load(id)
        guard try !store.events().contains(where: { $0.plan == id }) else { return }
        let dir = try store.folder(id)
        try FileManager.default.removeItem(at: dir)
    }

    /// Remove expired, authenticated, unclaimed previews only.
    func pruneExpired() throws {
        guard try CPFiles.info(store.plans) != nil else { return }
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        let entries = try CPFiles.children(store.plans).filter(GrokPluginPlan.isID).compactMap { try? store.load($0) }
        let keep = Set(try store.events().map(\.plan)).union(
            entries.filter { Date().timeIntervalSince($0.created) < 86400 }.flatMap(\.prerequisites))
        for p in entries where Date().timeIntervalSince(p.created) >= 86400 && !keep.contains(p.id) {
            try FileManager.default.removeItem(at: store.folder(p.id))
        }
    }
}
