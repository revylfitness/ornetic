import Foundation

extension CodexPluginService {
    /// A batch ID is the last step's ID. Its sealed, ordered prerequisites are the other independent reviews.
    /// There are no implicit additions: every selector must be an eligible missing ID on a registered source.
    public func prepareInstalls(member: String, desired: [String]) throws -> [CodexPluginReview] {
        try cpRequire(
            !desired.isEmpty && desired.count <= 16 && Set(desired).count == desired.count,
            "Select up to 16 distinct missing plugins.")
        var reviews = [CodexPluginReview]()
        do {
            for id in desired {
                reviews.append(try prepare(member: member, desired: id, action: .install, previous: reviews.map(\.plan)))
            }
            return reviews
        } catch {
            for r in reviews { try? discard(r.id) }
            throw error
        }
    }
    public func reviews(_ last: String) throws -> [CodexPluginReview] {
        let p = try store.load(last)
        try cpRequire(
            p.prerequisites.count <= 15 && Set(p.prerequisites + [last]).count == p.prerequisites.count + 1,
            "Invalid review dependencies.")
        return try (p.prerequisites + [p.id]).map(review)
    }
    func checkPrerequisites(_ p: CodexPluginPlan, member: CodexPluginMember, key: Data) throws {
        guard !p.prerequisites.isEmpty else { return }
        let es = try store.events()
        var last = [String: CodexPluginPlan]()
        for id in p.prerequisites {
            let prior = try store.load(id)
            try cpRequire(
                prior.memberIdentity == p.memberIdentity && prior.group == p.group
                    && es.contains { $0.plan == id && $0.member == p.member && $0.receipt?.outcome.satisfied == true },
                "An earlier install is incomplete. Review the batch again.")
            last[prior.market] = prior
        }
        for proof in last.values {
            let now = try observation(member, proof.market, proof.plugin, proof.remote, key: key)
            try cpRequire(now.image == proof.after.image, "Previously verified plugin files changed. Prepare a new review.")
        }
    }
    public func pendingReviews(_ last: String) throws -> [CodexPluginReview] {
        let rs = try reviews(last)
        guard let lastReview = rs.last else { return [] }
        let es = try store.events()
        let p = lastReview.plan
        let m = try member(p.member)
        let key = try store.key()
        var waiting = [CodexPluginReview]()
        for r in rs {
            let records = es.filter { $0.plan == r.id }
            if let end = records.compactMap(\.receipt).last {
                try cpRequire(
                    end.outcome.satisfied && waiting.isEmpty, "A step is stale, interrupted or failed. Prepare a new review."
                )
            } else {
                try cpRequire(!records.contains { $0.kind == .intent }, "An interrupted step needs recovery.")
                waiting.append(r)
            }
        }
        if let next = waiting.first {
            try checkPrerequisites(next.plan, member: m, key: key)
            try cpRequire(
                try observation(m, next.plan.market, next.plan.plugin, next.plan.remote, key: key) == next.plan.before,
                "This account changed since review.")
        } else {
            // Completed steps in the same marketplace are represented by its latest verified footprint.
            var lastByMarket = [String: CodexPluginPlan]()
            for r in rs { lastByMarket[r.plan.market] = r.plan }
            for (_, step) in lastByMarket {
                let now = try observation(m, step.market, step.plugin, step.remote, key: key)
                try cpRequire(
                    now.config == p.after.config && now.image == step.after.image,
                    "The account moved since the final verified checkpoint.")
            }
        }
        return waiting
    }
}

extension CodexPluginService {
    /// Remove expired, authenticated, unclaimed previews only. A live prepare has no saved plan yet.
    func pruneExpired() throws {
        guard try CPFiles.info(store.plans) != nil else { return }
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        let entries = try CPFiles.children(store.plans).filter(CodexPluginPlan.isID).compactMap { try? store.load($0) }
        let keep = Set(try store.events().map(\.plan)).union(
            entries.filter { Date().timeIntervalSince($0.created) < 86400 }.flatMap(\.prerequisites))
        for p in entries where Date().timeIntervalSince(p.created) >= 86400 && !keep.contains(p.id) {
            try FileManager.default.removeItem(at: store.folder(p.id))
        }
    }
}
