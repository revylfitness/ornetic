import Darwin
import Foundation

extension CodexPluginService {
    public func receipts(member: String) throws -> [CodexPluginReceipt] {
        try store.events().filter { $0.member == member }.compactMap(\.receipt)
    }
    public func incidents(member: String) throws -> [CodexPluginReceipt] {
        CPStore.activeIncidents(try store.events(), member: member)
    }
    public func acknowledge(member: String, displayed: [CodexPluginReceipt]) throws {
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        let current = try incidents(member: member)
        try cpRequire(
            !displayed.isEmpty && Set(displayed.map(\.id)).count == displayed.count
                && displayed.allSatisfy { $0.member == member && current.contains($0) },
            "Incident evidence changed. Review the incidents again.")
        for receipt in displayed {
            try store.append(
                .init(
                    kind: .acknowledge, plan: receipt.id, member: member, market: receipt.market,
                    acknowledgment: CPStore.token(receipt)))
        }
    }
    func writeResult(
        _ plan: CodexPluginPlan, _ outcome: CodexPluginOutcome, _ seen: CPImage?,
        accountIssue: CodexPluginReceipt.AccountIssue? = nil
    ) throws -> CodexPluginReceipt {
        let ids = Set(plan.before.image.files.keys).union(plan.after.image.files.keys).union(
            seen?.files.keys.map { $0 } ?? [])
        var effects = [String: String]()
        for id in ids {
            effects[id] =
                seen?.files[id].map { "\($0.on ? "on":"off") · \($0.version) · \($0.digest.prefix(16))" } ?? "not verified"
        }
        let r = CodexPluginReceipt(
            id: plan.id, member: plan.member, market: plan.market, at: Date(), outcome: outcome, observations: effects,
            accountIssue: accountIssue)
        try store.append(.init(kind: .result, plan: plan.id, member: plan.member, market: plan.market, receipt: r))
        return r
    }
    /// A separately prepared incoming image is independent evidence for a different permitted revision.
    /// Never contact the Git origin or manufacture evidence from the member checkout during recovery.
    private func verifiedAlternate(_ p: CodexPluginPlan, _ image: CPImage) throws -> CPImage? {
        for name in try CPFiles.children(store.plans) where CodexPluginPlan.isID(name) && name != p.id {
            guard let other = try? store.load(name), other.memberIdentity == p.memberIdentity, other.market == p.market,
                other.remote == p.remote,
                other.action == .updateMarketplace, other.after.image == image
            else { continue }
            let staged = try CPFiles.path(store.folder(name), "stage/reviewed")
            if (try? CPImage.read(staged, p.market, p.plugin)) == image { return image }
        }
        return nil
    }
    private func conclude(
        _ p: CodexPluginPlan, m member: CodexPluginMember?, cli: CodexPluginCLI?, response: String?, interrupted: Bool
    ) throws -> CodexPluginReceipt {
        func lost(_ issue: CodexPluginReceipt.AccountIssue) throws -> CodexPluginReceipt {
            try writeResult(p, issue == .changed || response == "wrong" ? .partial : .unresolved, nil, accountIssue: issue)
        }
        guard let m = member else { return try lost(.unavailable) }
        func bindingIssue() -> CodexPluginReceipt.AccountIssue? {
            do {
                guard let st = try CPFiles.info(m.home) else { return .unavailable }
                guard m.id == p.member, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(),
                    try FileOps.strictRealPath(m.home) == m.home.path,
                    try FileOps.directoryIdentity(m.home.path) == p.memberIdentity
                else { return .changed }
                let current = try Self.anchors(m.home)
                return p.anchors.allSatisfy { current[$0.key] == $0.value } ? nil : .changed
            } catch { return .unavailable }
        }
        if let issue = bindingIssue() { return try lost(issue) }
        let key = try store.key()
        func capture() -> CPEvidence? { try? observation(m, p.market, p.plugin, p.remote, key: key) }
        var observed = capture()
        var stable = false
        for _ in 0..<3 {
            usleep(35_000)
            let next = capture()
            if observed == next {
                stable = true
                break
            }
            observed = next
        }
        if let issue = bindingIssue() { return try lost(issue) }
        if response == "wrong" { return try writeResult(p, .partial, stable ? observed?.image : nil) }
        if !stable { return try writeResult(p, .unresolved, nil) }
        if let digest = try? CPConfig(m.home).digest(key), digest != p.before.config && digest != p.after.config {
            return try writeResult(p, .partial, observed?.image)
        }
        if let c = observed, let cli {
            do { try c.image.checkListing(cli.list(m.home), home: m.home, market: p.market, remote: p.remote) } catch {
                if let issue = bindingIssue() { return try lost(issue) }
                return try writeResult(p, .unresolved, c.image)
            }
        }
        let alternative = try observed.flatMap { c -> CPImage? in
            guard c.image.head != p.after.image.head && c.image.head != p.before.image.head else { return nil }
            return try verifiedAlternate(p, c.image)
        }
        let status = CPClassify.outcome(
            before: p.before, target: p.after, observed: observed, response: response, interrupted: interrupted,
            ref: p.remote.ref, coherent: alternative)
        if let issue = bindingIssue() { return try lost(issue) }
        return try writeResult(p, status, observed?.image)
    }
    private func knownWriter(_ cli: CodexPluginCLI, _ m: CodexPluginMember) -> Bool {
        // The process scan can identify a known plugin writer; absence is never treated as an all-writer lock.
        for pid in SessionProbe.allPIDs() where SessionProbe.executablePath(pid) == cli.originalBinary.path {
            guard let p = SessionProbe.processArgs(pid), p.args.contains("plugin"),
                p.args.contains(where: { ["add", "upgrade", "remove", "enable", "disable"].contains($0) })
            else { continue }
            let path = p.env["CODEX_HOME"] ?? env.defaultCodexHome.path
            if (try? FileOps.strictRealPath(URL(fileURLWithPath: path))) == m.home.path { return true }
        }
        return false
    }

    /// Called only from a foreground review after the shared-home notice was affirmed.
    public func apply(_ displayed: CodexPluginReview) throws -> CodexPluginReceipt {
        let id = displayed.id
        let cli = try launcher(id)
        guard let lock = AppLock.acquire(env, deadline: AppLock.userDeadline).lock else {
            throw CPError.refused(AppLock.busyMessage)
        }
        defer { lock.closeOwner() }
        let p = try store.load(id)
        try cpRequire(
            !store.events().contains { $0.plan == id && ($0.kind == .intent || $0.kind == .result) },
            "This review was already used. Inspect its receipt.")
        try store.gate(member: p.member, market: p.market)
        let m = try member(p.member)
        let key = try store.key()
        try cpRequire(p.helperDigest == cli.helperDigest, "The qualified helper changed. Prepare a new review.")
        let anchors = try Self.anchors(m.home)
        try cpRequire(p.anchors.allSatisfy { anchors[$0.key] == $0.value }, "An account directory changed since review.")
        try checkPrerequisites(p, member: m, key: key)
        let fresh = try review(id)
        try cpRequire(
            fresh.consent == displayed.consent && fresh.account == displayed.account && fresh.folder == displayed.folder,
            "The displayed review changed.")
        let checked = try observation(m, p.market, p.plugin, p.remote, key: key)
        guard m.identity == p.memberIdentity && checked == p.before else { return try writeResult(p, .stale, checked.image) }
        let s = try CPSelection(env, member: p.member, desired: p.desired, action: p.action)
        try cpRequire(
            s.scope == p.scopeDigest && s.member.group == p.group && s.remote == p.remote && s.row.witness == p.witness
                && s.row.competitors == p.competitors, "The Claude list, competing copy or account selection changed.")
        try cpRequire(try s.competingEvidence(key) == p.competitorProof, "A competing plugin changed since review.")
        let sources = try mirrorPaths(p, cli)
        try p.before.image.checkListing(cli.list(m.home), home: m.home, market: p.market, remote: p.remote)
        try cpRequire(!knownWriter(cli, m), "Another Codex plugin operation is running for this account.")
        guard try observation(m, p.market, p.plugin, p.remote, key: key) == checked else {
            return try writeResult(p, .stale, nil)
        }
        if p.before == p.after { return try writeResult(p, .noChange, checked.image) }
        try cpRequire(
            Hashing.fileSHA256(cli.binary) == CodexPluginCLI.qualifiedSHA
                && Hashing.fileSHA256(cli.supervisor) == p.helperDigest, "The reviewed executable changed.")
        try store.append(.init(kind: .intent, plan: id, member: p.member, market: p.market))
        var group: pid_t?
        var recordFailed = false
        let result = try? cli.mutation(
            p.op, home: m.home, mirrors: sources, shadow: false, lock: lock.fd,
            onSpawn: { pid in
                group = pid
                do {
                    try store.append(
                        .init(
                            kind: .start, plan: id, member: p.member, market: p.market, pid: pid,
                            start: Subprocess.startTime(pid)))
                } catch { recordFailed = true }
            })
        if let group, Subprocess.groupAlive(group) { throw CPError.refused("The Codex operation is still running.") }
        let wire = result.map { CodexPluginCLI.response($0, op: p.op, home: m.home, target: p.after.image) } ?? "unknown"
        try store.append(.init(kind: .response, plan: id, member: p.member, market: p.market, response: wire))
        if !fixture.isEmpty { try fixtureAfterReturn?() }
        if recordFailed { return try writeResult(p, .unresolved, nil) }
        return try conclude(p, m: m, cli: cli, response: wire, interrupted: false)
    }

    /// No subprocess, fetch or replay; repeat calls append nothing once terminal evidence exists.
    @discardableResult public func recover() throws -> [CodexPluginReceipt] {
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        let es = try store.events()
        let ended = Set(es.filter { $0.kind == .result }.map(\.plan))
        var receipts = [CodexPluginReceipt]()
        let pending = es.filter { $0.kind == .intent && !ended.contains($0.plan) }
        if pending.isEmpty { return [] }
        let members = CodexPluginReport.physicalMembers(env, registry: Registry.load(env))
        for intent in pending {
            let related = es.filter { $0.plan == intent.plan }
            if let launch = related.last(where: { $0.kind == .start }), let group = launch.pid, Subprocess.groupAlive(group)
            {
                throw CPError.refused("A Codex operation may still be running.")
            }
            let p = try store.load(intent.plan)
            try cpRequire(p.member == intent.member && p.market == intent.market, "The interrupted review does not match its intent.")
            // The path portion can still identify a replacement, but only the original path AND inode
            // may supply observations. No account at the old location is a terminal, unverified incident.
            let m = members.first { CodexPluginMember.key(path: $0.home.path, identity: p.memberIdentity) == p.member }
            receipts.append(
                try conclude(
                    p, m: m, cli: nil, response: related.last(where: { $0.kind == .response })?.response, interrupted: true))
        }
        return receipts
    }
}
