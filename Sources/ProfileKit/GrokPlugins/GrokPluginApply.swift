import Darwin
import Foundation

extension GrokPluginService {
    public func receipts(member: String) throws -> [GrokPluginReceipt] {
        try store.events().filter { $0.member == member }.compactMap(\.receipt)
    }

    public func incidents(member: String) throws -> [GrokPluginReceipt] {
        GPStore.activeIncidents(try store.events(), member: member)
    }

    public func acknowledge(member: String, displayed: [GrokPluginReceipt]) throws {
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
                    acknowledgment: GPStore.token(receipt)))
        }
    }

    func writeResult(
        _ plan: GrokPluginPlan, _ outcome: GrokPluginOutcome, _ seen: GPImage?,
        accountIssue: GrokPluginReceipt.AccountIssue? = nil
    ) throws -> GrokPluginReceipt {
        let ids = Set(plan.before.image.installed.keys)
            .union(plan.after.image.installed.keys)
            .union(seen?.installed.keys.map { $0 } ?? [])
        var effects = [String: String]()
        for id in ids {
            effects[id] =
                seen?.installed[id].map { "\($0.enabled ? "on" : "off") · \($0.version) · \($0.digest.prefix(16))" }
                ?? "not verified"
        }
        let r = GrokPluginReceipt(
            id: plan.id, member: plan.member, market: plan.grokMarketName, at: Date(), outcome: outcome,
            observations: effects, accountIssue: accountIssue)
        try store.append(.init(kind: .result, plan: plan.id, member: plan.member, market: plan.grokMarketName, receipt: r))
        return r
    }

    private func verifiedAlternate(_ p: GrokPluginPlan, _ image: GPImage) throws -> GPImage? {
        for name in try CPFiles.children(store.plans) where GrokPluginPlan.isID(name) && name != p.id {
            guard let other = try? store.load(name),
                  other.memberIdentity == p.memberIdentity,
                  other.grokMarketName == p.grokMarketName,
                  other.remote == p.remote,
                  other.action == .updateMarketplace,
                  other.after.image == image
            else { continue }
            let staged = try CPFiles.path(store.folder(name), "stage/reviewed")
            if var read = try? GPImage.read(
                staged, market: p.grokMarketName, wanted: p.plugin,
                configuredURL: p.configuredURL, expectedCacheID: p.cacheID)
            {
                read.otherInstalled = other.after.image.otherInstalled
                if read == image { return image }
            }
        }
        return nil
    }

    private func conclude(
        _ p: GrokPluginPlan, m member: GrokPluginMember?, cli: GrokPluginCLI?, response: String?, interrupted: Bool
    ) throws -> GrokPluginReceipt {
        func lost(_ issue: GrokPluginReceipt.AccountIssue) throws -> GrokPluginReceipt {
            try writeResult(p, issue == .changed || response == "wrong" ? .partial : .unresolved, nil, accountIssue: issue)
        }
        guard let m = member else { return try lost(.unavailable) }

        func bindingIssue() -> GrokPluginReceipt.AccountIssue? {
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

        func capture() -> GPEvidence? {
            try? observation(
                m, market: p.grokMarketName, name: p.plugin, remote: p.remote,
                configuredURL: p.configuredURL, expectedCacheID: p.before.image.cacheID == nil ? nil : p.cacheID,
                key: key)
        }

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
        if let digest = try? GPConfig(m.home).digest(key), digest != p.before.config && digest != p.after.config {
            return try writeResult(p, .partial, observed?.image)
        }
        if let c = observed, let cli {
            do {
                try c.image.checkListing(
                    cli.list(m.home), home: m.home, market: p.grokMarketName,
                    configuredURL: p.configuredURL, remote: p.remote)
            } catch {
                if let issue = bindingIssue() { return try lost(issue) }
                return try writeResult(p, .unresolved, c.image)
            }
        }
        let alternative = try observed.flatMap { c -> GPImage? in
            guard c.image.head != p.after.image.head && c.image.head != p.before.image.head else { return nil }
            return try verifiedAlternate(p, c.image)
        }
        let status = GPClassify.outcome(
            before: p.before, target: p.after, observed: observed, response: response, interrupted: interrupted,
            ref: p.remote.ref, coherent: alternative)
        if let issue = bindingIssue() { return try lost(issue) }
        return try writeResult(p, status, observed?.image)
    }

    private func knownWriter(_ cli: GrokPluginCLI, _ m: GrokPluginMember) -> Bool {
        let downloadsDir = env.defaultGrokHome.appendingPathComponent("downloads")
        let downloadsReal = (try? FileOps.strictRealPath(downloadsDir)) ?? downloadsDir.path
        let mutatingVerbs: Set<String> = ["install", "uninstall", "remove", "update", "enable", "disable", "marketplace"]
        for pid in SessionProbe.allPIDs() {
            guard let exe = SessionProbe.executablePath(pid) else { continue }
            let isGrok = exe == cli.originalBinary.path
                || (exe.hasPrefix(downloadsReal + "/") && URL(fileURLWithPath: exe).lastPathComponent.hasPrefix("grok-"))
            guard isGrok, let proc = SessionProbe.processArgs(pid),
                  proc.args.contains("plugin"),
                  proc.args.contains(where: { mutatingVerbs.contains($0) })
            else { continue }
            let path = proc.env["GROK_HOME"] ?? env.defaultGrokHome.path
            if (try? FileOps.strictRealPath(URL(fileURLWithPath: path))) == m.home.path { return true }
        }
        return false
    }

    /// Called only from a foreground review after the shared-home notice was affirmed.
    public func apply(_ displayed: GrokPluginReview) throws -> GrokPluginReceipt {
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
        try store.gate(member: p.member, market: p.grokMarketName)
        let m = try member(p.member)
        let key = try store.key()
        try cpRequire(p.helperDigest == cli.helperDigest, "The helper changed. Prepare a new review.")
        let anchors = try Self.anchors(m.home)
        try cpRequire(p.anchors.allSatisfy { anchors[$0.key] == $0.value }, "An account directory changed since review.")
        try checkPrerequisites(p, member: m, key: key)
        let fresh = try review(id)
        try cpRequire(
            fresh.consent == displayed.consent && fresh.account == displayed.account && fresh.folder == displayed.folder,
            "The displayed review changed.")
        let checked = try observation(
            m, market: p.grokMarketName, name: p.plugin, remote: p.remote,
            configuredURL: p.configuredURL, expectedCacheID: p.before.image.cacheID, key: key)
        guard m.identity == p.memberIdentity && checked == p.before else {
            return try writeResult(p, .stale, checked.image)
        }
        let s = try GPSelection(env, member: p.member, desired: p.desired, action: p.action)
        try cpRequire(
            s.scope == p.scopeDigest && s.member.group == p.group && s.remote == p.remote
                && s.configuredURL == p.configuredURL && s.row.witness == p.witness
                && s.row.competitors == p.competitors,
            "The Claude list, competing copy or account selection changed.")
        try cpRequire(try s.competingEvidence(key) == p.competitorProof, "A competing plugin changed since review.")
        let sources = try mirrorPaths(p, cli)
        try p.before.image.checkListing(
            cli.list(m.home), home: m.home, market: p.grokMarketName,
            configuredURL: p.configuredURL, remote: p.remote)
        try cpRequire(!knownWriter(cli, m), "Another Grok Build plugin operation is running for this account.")
        guard try observation(
            m, market: p.grokMarketName, name: p.plugin, remote: p.remote,
            configuredURL: p.configuredURL, expectedCacheID: p.before.image.cacheID, key: key) == checked
        else { return try writeResult(p, .stale, nil) }
        if p.before == p.after { return try writeResult(p, .noChange, checked.image) }

        // Per-plan binary sealing: verify BOTH original binary and runtime copy (if cloned) plus signed helper.
        try cpRequire(
            Hashing.fileSHA256(cli.originalBinary) == p.binaryDigest
                && Hashing.fileSHA256(cli.binary) == p.binaryDigest
                && Hashing.fileSHA256(cli.supervisor) == p.helperDigest,
            "The reviewed executable changed. Prepare a new review.")

        try store.append(.init(kind: .intent, plan: id, member: p.member, market: p.grokMarketName))
        var group: pid_t?
        var recordFailed = false
        let result = try? cli.mutation(
            p.op, home: m.home, mirrors: sources, shadow: false, lock: lock.fd,
            onSpawn: { pid in
                group = pid
                do {
                    try store.append(
                        .init(
                            kind: .start, plan: id, member: p.member, market: p.grokMarketName, pid: pid,
                            start: Subprocess.startTime(pid)))
                } catch { recordFailed = true }
            })
        if let group, Subprocess.groupAlive(group) {
            throw CPError.refused("The Grok Build operation is still running.")
        }
        let wire = result.map { GrokPluginCLI.response($0, op: p.op, home: m.home, target: p.after.image) } ?? "unknown"
        try store.append(.init(kind: .response, plan: id, member: p.member, market: p.grokMarketName, response: wire))
        if !fixture.isEmpty { try fixtureAfterReturn?() }
        if recordFailed { return try writeResult(p, .unresolved, nil) }
        return try conclude(p, m: m, cli: cli, response: wire, interrupted: false)
    }

    /// Read-only crash recovery: no subprocess, fetch, or replay; repeat calls append nothing once terminal evidence exists.
    @discardableResult public func recover() throws -> [GrokPluginReceipt] {
        guard let lock = AppLock.tryAcquire(env).lock else { throw CPError.refused(AppLock.busyMessage) }
        defer { lock.release() }
        let es = try store.events()
        let ended = Set(es.filter { $0.kind == .result }.map(\.plan))
        var receipts = [GrokPluginReceipt]()
        let pending = es.filter { $0.kind == .intent && !ended.contains($0.plan) }
        if pending.isEmpty { return [] }
        let members = GrokPluginReport.physicalMembers(env, registry: Registry.load(env))
        for intent in pending {
            let related = es.filter { $0.plan == intent.plan }
            if let launch = related.last(where: { $0.kind == .start }), let group = launch.pid, Subprocess.groupAlive(group) {
                throw CPError.refused("A Grok Build operation may still be running.")
            }
            let p = try store.load(intent.plan)
            try cpRequire(
                p.member == intent.member && p.grokMarketName == intent.market,
                "The interrupted review does not match its intent.")
            let m = members.first { GrokPluginMember.key(path: $0.home.path, identity: p.memberIdentity) == p.member }
            receipts.append(
                try conclude(
                    p, m: m, cli: nil, response: related.last(where: { $0.kind == .response })?.response,
                    interrupted: true))
        }
        return receipts
    }
}
