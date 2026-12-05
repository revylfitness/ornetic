import Foundation
import Testing
@testable import ProfileKit

/// Plugin sync against the real `claude` (plan §2.13), inside a throwaway home (`RealPluginHome`). Runs only with
/// `scripts/test.sh --plugin-integration`, which sets `PD_PLUGIN_INTEGRATION=1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PD_PLUGIN_INTEGRATION"] == "1"), .serialized)
struct PluginIntegrationTests {
    typealias H = RealPluginHome

    func name(_ n: String?) -> String { n ?? "default" }

    func install(_ h: H, _ id: String, in n: String?) throws -> PluginWire.InstallResult? {
        H.result(try h.plugin(PluginCommand.install(PluginID.of(id)), in: n), id, update: false)
    }

    func update(_ h: H, _ id: String, in n: String?) throws -> (ProcessResult, PluginWire.InstallResult?) {
        let r = try h.plugin(PluginCommand.update(PluginID.of(id)), in: n)
        return (r, H.result(r, id, update: true))
    }

    // MARK: A. Install

    @Test func installsInEveryAccountOnTheSharedSettings() throws {
        let h = try H(enabled: ["base@m": true])
        let cBefore = h.tree(h.fx.folder("c"))
        let configBefore = H.all.map { h.configKeys($0) }
        #expect(h.pair("base@m", in: nil)?.headline == .missing)

        let (_, apply, planId) = try h.planAndApply()
        #expect(apply.status == 0, "\(apply.text)")
        for n in H.sharing {
            let r = try #require(h.userRecord("base@m", in: n), "\(name(n)): \(h.records(n))")
            #expect(r["version"] as? String == "1.0.0")
            #expect(r["gitCommitSha"] as? String == h.marketHead)
            let path = try #require(r["installPath"] as? String)
            #expect(h.isInside(path), "\(path)")
            #expect(h.data(path + "/skills/base/SKILL.md") == h.data(h.market.appendingPathComponent("plugins/base/skills/base/SKILL.md")))
            #expect(h.pair("base@m", in: n)?.headline == .ok, "\(name(n)): \(String(describing: h.pair("base@m", in: n)))")
        }
        let plan = try PluginPlan.load(h.env, planId)
        #expect(plan.steps.count == 2)
        let history = try #require(PluginHistory.load(h.env))
        for s in plan.steps { #expect(history.stepState(planId, s.stepId) == .finished, "\(s.stepId)") }

        h.checkInvariants()
        // Claude's anonymous ID, written on its first plugin install. Nothing else may change.
        let allowed: Set<String> = ["userID"]
        for (i, n) in H.all.enumerated() {
            let changed = H.changedKeys(configBefore[i], h.configKeys(n)).subtracting(allowed)
            #expect(changed.isEmpty, "\(name(n))'s .claude.json changed: \(changed.sorted())")
        }
        #expect(h.tree(h.fx.folder("c")) == cBefore, "c lists nothing, so nothing there changes")
        let again = try h.pdctl(["plan", "plugins"])
        #expect(again.out.contains("Nothing to install."), "\(again.text)")
    }

    // MARK: B. Dependencies

    @Test func dependencyTurnedOffBlocks() throws {
        let h = try H(enabled: ["depp@m": true, "depq@m": false])
        for n in H.sharing {
            #expect(h.pair("depp@m", in: n)?.headline == .blocked(.dependencyOff(PluginID.of("depq@m"))),
                    "\(name(n)): \(String(describing: h.pair("depp@m", in: n)?.headline))")
        }
        let plan = try h.pdctl(["plan", "plugins"])
        #expect(plan.out.contains("Nothing to install."), "\(plan.text)")

        // Why: the CLI itself turns a dependency back on and installs it, without asking.
        #expect(try install(h, "base@m", in: nil)?.outcome == .ok)
        let base = try #require(h.recordData("base@m", in: nil))
        #expect(try install(h, "depp@m", in: nil)?.outcome == .ok)
        for d in ["depq@m", "leaf@m", "base@m"] { #expect(h.enabled[d] as? Bool == true, "\(d): \(h.enabled)") }
        #expect(h.recordData("base@m", in: nil) == base, "base's record didn't change")
        for d in ["depp@m", "depq@m", "leaf@m"] { #expect(h.userRecord(d, in: nil) != nil, "\(d)") }
    }

    @Test func dependenciesWithConsent() throws {
        let h = try H(enabled: ["depp@m": true])
        let (plan, apply, planId) = try h.planAndApply()
        #expect(plan.out.contains { $0.contains("List change:") }, "\(plan.text)")
        #expect(try PluginPlan.load(h.env, planId).steps.count == 2)
        #expect(apply.status == 0, "\(apply.text)")
        for n in H.sharing {
            for d in ["depp@m", "depq@m", "leaf@m", "base@m"] {
                #expect(h.userRecord(d, in: n) != nil, "\(name(n)): \(d)")
            }
            #expect(h.pair("depp@m", in: n)?.headline == .ok, "\(name(n)): \(String(describing: h.pair("depp@m", in: n)?.headline))")
        }
        for d in ["depp@m", "depq@m", "leaf@m", "base@m"] { #expect(h.enabled[d] as? Bool == true, "\(d): \(h.enabled)") }
        h.checkInvariants()
        let again = try h.pdctl(["plan", "plugins"])
        #expect(again.out.contains("Nothing to install."), "\(again.text)")
    }

    // MARK: C. Already installed

    @Test func installingTwiceChangesNothing() throws {
        let h = try H(enabled: ["base@m": true])
        #expect(try install(h, "base@m", in: nil)?.outcome == .ok)
        let file = h.installedFile(nil)
        let (bytes, ino) = (h.data(file), h.inode(file))
        let second = try #require(try install(h, "base@m", in: nil))
        #expect(second.outcome == .ok)
        #expect(second.message?.contains("already installed") == true, "\(String(describing: second.message))")
        #expect(h.data(file) == bytes && h.inode(file) == ino)
        #expect(h.pair("base@m", in: nil)?.headline == .ok)
    }

    // MARK: D. Options

    @Test func optionsAreNeverRead() throws {
        let sentinel = "SENTINEL-\(UUID().uuidString)"
        let h = try H(enabled: ["opt@m": true], extra: ["pluginConfigs": ["opt@m": ["options": ["note": .string(sentinel)]]]])
        let configsBefore = h.settingsValue("pluginConfigs")
        #expect(configsBefore != nil)

        let (plan, apply, _) = try h.planAndApply()
        #expect(apply.status == 0, "\(apply.text)")
        for n in H.sharing {
            #expect(h.userRecord("opt@m", in: n) != nil, "\(name(n))")
            #expect(h.pair("opt@m", in: n)?.headline == .needsSetup(["region"]), "\(name(n)): \(String(describing: h.pair("opt@m", in: n)?.headline))")
        }
        #expect(h.settingsValue("pluginConfigs") == configsBefore)
        h.checkInvariants(optionsExpected: true)

        let list = try h.pdctl(["plugins", "--json"])
        for c in [plan, apply, list] { #expect(!c.text.contains(sentinel)) }
        #expect(h.files(under: h.env.appSupport, containing: sentinel).isEmpty, "\(h.files(under: h.env.appSupport, containing: sentinel))")

        // Why it's never kept: configure echoes stored values.
        let raw = try h.plugin(PluginCommand.configure(PluginID.of("opt@m")), in: nil)
        #expect(PluginWire.parseConfigure(stdout: Data(raw.stdout.utf8), expected: PluginID.of("opt@m")) == .required(["region"]))
        #expect(raw.stdout.contains(sentinel))
    }

    // MARK: E. Updates

    @Test func updates() throws {
        let h = try H(enabled: ["base@m": true])
        for n in H.sharing { #expect(try install(h, "base@m", in: n)?.outcome == .ok) }
        let oldPath = try #require(h.userRecord("base@m", in: nil)?["installPath"] as? String)

        try h.change("base") { $0.version = "1.1.0" }
        #expect(try update(h, "base@m", in: nil).1?.updateOutcome == .upToDate, "the CLI doesn't fetch on update")

        let settingsBefore = h.data(h.fx.sharedSettings)
        let installedBefore = H.sharing.map { h.data(h.installedFile($0)) }
        let knownBefore = H.sharing.map { h.data(h.knownFile($0)) }
        let check = try h.pdctl(["plugins", "check"])
        #expect(check.status == 0, "\(check.text)")
        #expect(check.out.filter { $0.hasSuffix("Checked. The marketplace has changes.") }.count == 2, "\(check.text)")
        #expect(h.data(h.fx.sharedSettings) == settingsBefore)
        #expect(H.sharing.map { h.data(h.installedFile($0)) } == installedBefore)
        #expect(H.sharing.map { h.data(h.knownFile($0)) } != knownBefore)

        for n in H.sharing {
            guard case .updateAvailable(_, true)? = h.pair("base@m", in: n)?.update else {
                Issue.record("\(name(n)): \(String(describing: h.pair("base@m", in: n)?.update))"); continue
            }
        }
        let (_, apply, _) = try h.planAndApply(update: true)
        #expect(apply.status == 0, "\(apply.text)")
        for n in H.sharing { #expect(h.userRecord("base@m", in: n)?["version"] as? String == "1.1.0", "\(name(n))") }
        #expect(FileManager.default.fileExists(atPath: oldPath), "the old copy stays for running sessions")
        h.checkInvariants()

        // Same version, new content: the CLI won't take it, so Ornetic doesn't offer it.
        try h.change("base") { $0.skill = "# base, reworded\n" }
        #expect(try h.pdctl(["plugins", "check"]).status == 0)
        #expect(h.pair("base@m", in: nil)?.update == .upToDate, "\(String(describing: h.pair("base@m", in: nil)?.update))")
        let plan = try h.pdctl(["plan", "plugins", "--update"])
        #expect(plan.out.contains("Nothing to install or update."), "\(plan.text)")
        #expect(try update(h, "base@m", in: nil).1?.updateOutcome == .upToDate)
        let installed = try #require(h.userRecord("base@m", in: nil)?["installPath"] as? String)
        #expect(h.data(installed + "/skills/base/SKILL.md") != h.data(h.fx.clonePath(H.m, in: nil).appendingPathComponent("plugins/base/skills/base/SKILL.md")))

        // An older version: Ornetic says so; the CLI would go back.
        try h.change("base") { $0.version = "0.9.0" }
        #expect(try h.pdctl(["plugins", "check"]).status == 0)
        #expect(h.pair("base@m", in: nil)?.update == .targetOlder(offered: "0.9.0", installed: "1.1.0"),
                "\(String(describing: h.pair("base@m", in: nil)?.update))")
        let back = try update(h, "base@m", in: nil).1
        #expect(back?.updateOutcome == .updated && back?.newVersion == "0.9.0", "\(String(describing: back))")

        let (raw, notInstalled) = try update(h, "leaf@m", in: nil)
        #expect(raw.status == 1)
        #expect(notInstalled?.outcome == .failed && notInstalled?.failureCode == "not_installed", "\(String(describing: notInstalled)) \(raw.stdout)")
    }

    // MARK: F. Manifest and catalog versions differ

    @Test func manifestVersionWins() throws {
        let h = try H(enabled: ["ver@m": true])
        let (_, apply, _) = try h.planAndApply()
        #expect(apply.status == 0, "\(apply.text)")
        for n in H.sharing {
            #expect(h.userRecord("ver@m", in: n)?["version"] as? String == "1.5.0", "\(name(n)): \(h.records(n))")
            #expect(h.pair("ver@m", in: n)?.headline == .ok, "\(name(n)): \(String(describing: h.pair("ver@m", in: n)?.headline))")
        }
    }

    // MARK: G. Pinned

    @Test func pinnedInstallsAtThePin() throws {
        let h = try H(enabled: ["pin@m": true])
        #expect(try install(h, "pin@m", in: nil)?.outcome == .ok)
        #expect(h.pair("pin@m", in: "b")?.headline == .missing, "\(String(describing: h.pair("pin@m", in: "b")?.headline))")
        h.shimOn = true
        h.clearShimLog()
        let (_, apply, _) = try h.planAndApply()
        #expect(apply.status == 0, "\(apply.text)")
        let r = try #require(h.userRecord("pin@m", in: "b"), "\(h.records("b"))")
        #expect(r["version"] as? String == "3.0.0")
        let sha = r["gitCommitSha"] as? String ?? ""
        #expect(!sha.isEmpty && h.pin.hasPrefix(sha), "\(sha) vs \(h.pin)")
        #expect(!h.shimLines.isEmpty && h.shimLines.allSatisfy { $0 == "nofd3" }, "\(h.shimLines)")
        #expect(AppLock.acquire(h.env, deadline: 1).lock != nil, "the lock was released")
        h.checkInvariants()
    }

    // MARK: H. A project record at home

    @Test func projectRecordAtHomeIsKept() throws {
        let h = try H(enabled: ["base@m": true])
        #expect(try install(h, "base@m", in: nil)?.outcome == .ok)
        try h.editInstalled(nil) { plugins in
            guard var list = plugins["base@m"] as? [[String: Any]], !list.isEmpty else { return }
            list[0]["scope"] = "project"
            list[0]["projectPath"] = h.root.path
            plugins["base@m"] = list
        }
        let before = try #require(h.pair("base@m", in: nil))
        #expect(before.labels.contains { $0.atHome }, "\(before.labels)")
        #expect(before.headline == .missing)

        let (_, apply, _) = try h.planAndApply()
        #expect(apply.status == 0, "\(apply.text)")
        let list = h.records(nil)["base@m"] ?? []
        #expect(list.contains { $0["scope"] as? String == "user" }, "\(list)")
        #expect(list.contains { $0["scope"] as? String == "project" && ($0["projectPath"] as? String).map(H.canon) == H.canon(h.root.path) }, "\(list)")
        #expect(h.pair("base@m", in: nil)?.headline == .ok)
        #expect(h.pair("base@m", in: nil)?.labels.isEmpty == true, "the home record's label goes once there's a user record")
        h.checkInvariants()
    }

    // MARK: I. The lock's descriptor

    @Test func gitNeverGetsTheLock() throws {
        let h = try H(enabled: [:])
        h.shimOn = true
        #expect(try h.shimSeesFD3(), "the shim can tell")
        let lock = try #require(AppLock.acquire(h.env, deadline: 5).lock)
        h.clearShimLog()
        let r = try h.plugin(PluginCommand.check(H.m), in: nil, lockFD: lock.fd)
        lock.release()
        #expect(r.ok, "\(r.stdout) \(r.stderr)")
        #expect(!h.shimLines.isEmpty && h.shimLines.allSatisfy { $0 == "nofd3" }, "\(h.shimLines)")
        #expect(AppLock.acquire(h.env, deadline: 1).lock != nil)
        h.checkInvariants()
    }
}
