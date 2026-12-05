import Foundation
import Testing
@testable import ProfileKit

@Suite struct ChangeWatcherTests {
    @Test func fingerprintNoticesEditsAndNewFiles() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two", servers: ["a": .stdio("a")])
        let files = ChangeWatcher.watchedFiles(env: h.env, identities: [two])
        #expect(files.contains(two.configFile(home: h.root)))
        #expect(Set(files.map(\.path)).count == files.count)

        let before = ChangeWatcher.fingerprint(files)
        // A missing file is recorded as distantPast, so creating it changes the fingerprint.
        let settings = two.dir.appendingPathComponent("settings.json")
        #expect(before[settings.path] == .distantPast)
        try h.writeJSON(["model": "sonnet"], to: settings)
        #expect(ChangeWatcher.fingerprint(files) != before)

        // Touching an existing file changes it too.
        let mid = ChangeWatcher.fingerprint(files)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: two.configFile(home: h.root).path)
        #expect(ChangeWatcher.fingerprint(files) != mid)
    }

    @Test func sharedFoldersAreWatchedTwoLevelsDeep() throws {
        let h = try TestHome()
        let fm = FileManager.default
        let two = try h.makeProfile("two")
        let skills = h.env.defaultFolder.appendingPathComponent("skills")
        let deep = skills.appendingPathComponent("alpha/node_modules/pkg")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: skills.appendingPathComponent("alpha/SKILL.md"))
        try Data().write(to: deep.appendingPathComponent("index.js"))
        try fm.createSymbolicLink(at: two.dir.appendingPathComponent("skills"), withDestinationURL: skills)

        let files = ChangeWatcher.watchedFiles(env: h.env, identities: [h.defaultIdentity, two])
        let paths = Set(files.map(\.path))
        let real = FileOps.realPath(skills)
        #expect(paths.contains(real))
        #expect(paths.contains(real + "/alpha"))
        #expect(paths.contains(real + "/alpha/SKILL.md"))
        #expect(paths.contains(real + "/alpha/node_modules"))
        #expect(paths.contains(two.dir.appendingPathComponent("skills").path))
        #expect(!paths.contains { $0.contains("node_modules/") })

        // Deep edits aren't checked; SKILL.md edits and new skills are.
        let past = Date().addingTimeInterval(-60)
        try fm.setAttributes([.modificationDate: past], ofItemAtPath: real)
        let before = ChangeWatcher.fingerprint(files)
        try Data("x".utf8).write(to: deep.appendingPathComponent("index.js"))
        try Data().write(to: deep.appendingPathComponent("more.js"))
        #expect(ChangeWatcher.fingerprint(files) == before)
        try Data("b".utf8).write(to: skills.appendingPathComponent("alpha/SKILL.md"))
        let edited = ChangeWatcher.fingerprint(files)
        #expect(edited != before)
        // A new skill in the shared folder, when every account only links to it.
        try fm.createDirectory(at: skills.appendingPathComponent("beta"), withIntermediateDirectories: false)
        let added = ChangeWatcher.fingerprint(files)
        #expect(added != edited)
        // An edit three levels down isn't checked (adding a file there changes its folder's time, which is).
        try fm.createDirectory(at: skills.appendingPathComponent("alpha/scripts"), withIntermediateDirectories: false)
        try Data("print(1)".utf8).write(to: skills.appendingPathComponent("alpha/scripts/x.py"))
        let withScripts = ChangeWatcher.fingerprint(ChangeWatcher.watchedFiles(env: h.env, identities: [h.defaultIdentity, two]))
        try Data("print(2)".utf8).write(to: skills.appendingPathComponent("alpha/scripts/x.py"))
        #expect(ChangeWatcher.fingerprint(ChangeWatcher.watchedFiles(env: h.env, identities: [h.defaultIdentity, two])) == withScripts)
    }

    @Test func switchingALinkToAnOwnCopyIsNoticed() throws {
        let h = try TestHome()
        let fm = FileManager.default
        let two = try h.makeProfile("two")
        let skills = h.env.defaultFolder.appendingPathComponent("skills/alpha")
        try fm.createDirectory(at: skills, withIntermediateDirectories: true)
        let link = two.dir.appendingPathComponent("skills")
        try fm.createSymbolicLink(at: link, withDestinationURL: skills.deletingLastPathComponent())
        let ids = [h.defaultIdentity, two]
        let before = ChangeWatcher.fingerprint(ChangeWatcher.watchedFiles(env: h.env, identities: ids))
        try fm.removeItem(at: link)
        try fm.createDirectory(at: link.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        let after = ChangeWatcher.watchedFiles(env: h.env, identities: ids)
        #expect(after.contains { $0.path == FileOps.realPath(link) + "/alpha" })
        #expect(ChangeWatcher.fingerprint(after) != before)
    }

    @Test func busyFoldersFallBackToFewerEntries() throws {
        let h = try TestHome()
        let fm = FileManager.default
        let folder = h.root.appendingPathComponent("busy")
        let inner = folder.appendingPathComponent("one")
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent(".hidden"))
        for n in 0..<ChangeWatcher.entryCeiling { try Data().write(to: inner.appendingPathComponent("f\(n)")) }
        // Too many at the second level: only the top level.
        #expect(ChangeWatcher.entries(folder.path).map(\.lastPathComponent) == ["one"])
        // Too many at the top level: nothing (the folder's own time still counts).
        #expect(ChangeWatcher.entries(inner.path).count == ChangeWatcher.entryCeiling)
        try Data().write(to: inner.appendingPathComponent("extra"))
        #expect(ChangeWatcher.entries(inner.path).isEmpty)
        // A shared folder that big is still watched by its own time, so an added entry is noticed.
        let skills = h.env.defaultFolder.appendingPathComponent("skills")
        try fm.createDirectory(at: h.env.defaultFolder, withIntermediateDirectories: true)
        try fm.moveItem(at: inner, to: skills)
        let files = ChangeWatcher.watchedFiles(env: h.env, identities: [h.defaultIdentity])
        #expect(files.contains { $0.path == FileOps.realPath(skills) })
        #expect(!files.contains { $0.lastPathComponent == "extra" })
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: skills.path)
        let before = ChangeWatcher.fingerprint(files)
        try Data().write(to: skills.appendingPathComponent("one-more"))
        #expect(ChangeWatcher.fingerprint(files) != before)
    }

    @Test func modificationDateIsTheEntrysOwn() throws {
        let h = try TestHome()
        let fm = FileManager.default
        let target = h.root.appendingPathComponent("target")
        try Data().write(to: target)
        let link = h.root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: target.path)
        #expect(FileOps.modificationDate(target) == old)
        // A link reports its own time, not its target's.
        #expect(FileOps.modificationDate(link) != old)
        try fm.removeItem(at: target)
        #expect(FileOps.modificationDate(link) != nil)
        #expect(FileOps.modificationDate(target) == nil)
    }

    @Test func settlesBeforeReporting() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let file = two.configFile(home: h.root)
        let count = Counter()
        let w = ChangeWatcher(files: { [file] }, settle: 0, onChange: { count.bump() })
        w.tick()                      // baseline: empty -> first fingerprint counts as a change
        w.tick()                      // stable -> report
        let afterBaseline = count.value
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: file.path)
        w.tick()                      // change seen, not reported yet
        #expect(count.value == afterBaseline)
        w.tick()                      // stable again -> reported once
        #expect(count.value == afterBaseline + 1)
        w.tick()
        #expect(count.value == afterBaseline + 1)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func bump() { lock.withLock { n += 1 } }
}

@Suite struct DemoTests {
    @Test func demoHomeScansAndDrifts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-demo-test-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = try DemoHome.build(root: root)
        var reg = Registry.load(env)
        let scan = MachineScan.run(env, registry: &reg, probes: DemoHome.demoProbes)
        #expect(Set(scan.identities.map(\.slug)) == ["default", "personal", "client", "api"])
        #expect(scan.identity("client")?.displayName == "client")
        let cat = try #require(Catalog.load(env))
        let report = PlanBuilder.driftReport(env: env, scan: scan, catalog: cat, canonicalizer: nil)
        #expect(report.driftCount("client") == 3)
        #expect(report.driftCount("default") == 0)
        // Nothing in the demo points at the real home.
        #expect(env.home.path.hasPrefix(root.path))
    }

    @Test func demoClaudeAddsAndRemoves() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-demo-test-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let env = try DemoHome.build(root: root)
        let c = DemoClaude(home: env.home)
        let target = ConfigTarget.dir(env.home.appendingPathComponent(".claude_api"))
        let ok = try c.run(["mcp", "add-json", "x", #"{"command":"echo"}"#, "-s", "user"], target: target, allowCreate: false, timeout: 5)
        #expect(ok.status == 0)
        let dup = try c.run(["mcp", "add-json", "x", #"{"command":"echo"}"#, "-s", "user"], target: target, allowCreate: false, timeout: 5)
        #expect(dup.status != 0)
        let cfg = ClaudeConfig.read(env.home.appendingPathComponent(".claude_api/.claude.json"))
        #expect(cfg.mcpServers["x"]?["type"] == "stdio")
        let rm = try c.run(["mcp", "remove", "x", "-s", "user"], target: target, allowCreate: false, timeout: 5)
        #expect(rm.status == 0)
        #expect(ClaudeConfig.read(env.home.appendingPathComponent(".claude_api/.claude.json")).mcpServers["x"] == nil)
    }
}

@Suite struct UnresolvedTests {
    @Test func perProfileSecretsResolvePerProfile() throws {
        let h = try TestHome()
        let def: JSONValue = .stdio("gh", env: ["TOKEN": "${GH}"])
        try h.makeProfile(nil, servers: ["gh": def])
        try h.makeProfile("two", servers: ["gh": def])
        let scan = h.scan()
        let cat = Importer.propose(scan: scan, exclude: [:]).catalog
        let store = MemorySecretStore()
        try store.set("GH", value: "v", identitySlug: "two")
        let report = PlanBuilder.driftReport(env: h.env, scan: scan, catalog: cat, canonicalizer: nil) { slug, name, d in
            EnvHelper.unresolved(name: name, def: d, identitySlug: slug, store: store)
        }
        func badges(_ slug: String) -> [DriftBadge] { report.rows[slug]?.first { $0.name == "gh" }?.badges ?? [] }
        #expect(badges("default").contains(.unresolvedSecret(["GH"])))
        #expect(!badges("two").contains(.unresolvedSecret(["GH"])))
    }
}

@Suite struct SecretChangeTests {
    func setup() throws -> (PDEnvironment, MemorySecretStore, Catalog) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-sc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let env = PDEnvironment(home: root, appSupport: root.appendingPathComponent("support"))
        var cat = Catalog()
        let gh = cat.addServer(name: "github", def: ["type": "http", "url": "https://x", "headers": ["Authorization": "Bearer ${GH_TOKEN}"]])
        let core = cat.addSet(name: "Core", serverIds: [gh])
        cat.profiles["work"] = .init(setIds: [core])
        return (env, MemorySecretStore(), cat)
    }

    func identity(_ env: PDEnvironment, _ slug: String) -> Identity {
        Identity(slug: slug, dir: env.home.appendingPathComponent(".claude_\(slug)"), isDefault: false, displayName: slug)
    }

    @Test func fingerprintsNeverHoldValuesAndHideTheKey() throws {
        let (env, store, _) = try setup()
        try store.set("GH_TOKEN", value: "super-secret-value", identitySlug: nil)
        try SecretChanges.recordSet(env, store: store, name: "GH_TOKEN", slug: nil, value: "super-secret-value")
        let text = try String(contentsOf: env.secretFingerprintsFile, encoding: .utf8)
        #expect(!text.contains("super-secret-value"))
        #expect(store.list().map(\.name) == ["GH_TOKEN"]) // HMAC key item is hidden
    }

    @Test func sessionStartedBeforeChangeIsStale() throws {
        let (env, store, cat) = try setup()
        let i = identity(env, "work")
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        try store.set("GH_TOKEN", value: "v1", identitySlug: nil)
        try SecretChanges.recordSet(env, store: store, name: "GH_TOKEN", slug: nil, value: "v1", at: t0)
        let session = ClaudeSession(pid: 42, configDir: i.dir.path, bundleID: "com.apple.Terminal", cwd: nil, startedAt: t0.addingTimeInterval(60))
        var fp = SecretChanges.refresh(env, store: store)
        #expect(SecretChanges.staleSessions(identities: [(i, [session])], catalog: cat, fingerprints: fp).isEmpty)

        // Saving the same value again isn't a change.
        try SecretChanges.recordSet(env, store: store, name: "GH_TOKEN", slug: nil, value: "v1", at: t0.addingTimeInterval(120))
        fp = SecretFingerprints.load(env)
        #expect(SecretChanges.staleSessions(identities: [(i, [session])], catalog: cat, fingerprints: fp).isEmpty)

        try store.set("GH_TOKEN", value: "v2", identitySlug: nil)
        try SecretChanges.recordSet(env, store: store, name: "GH_TOKEN", slug: nil, value: "v2", at: t0.addingTimeInterval(120))
        fp = SecretFingerprints.load(env)
        let stale = SecretChanges.staleSessions(identities: [(i, [session])], catalog: cat, fingerprints: fp)
        #expect(stale.map(\.variables) == [["GH_TOKEN"]])
    }

    @Test func changeOutsideTheAppIsNoticedByRefresh() throws {
        let (env, store, cat) = try setup()
        let i = identity(env, "work")
        try store.set("GH_TOKEN", value: "v1", identitySlug: nil)
        // First sighting: change time unknown, so nothing is flagged.
        var fp = SecretChanges.refresh(env, store: store, now: Date(timeIntervalSince1970: 2_000_000))
        let session = ClaudeSession(pid: 7, configDir: i.dir.path, bundleID: nil, cwd: nil, startedAt: Date(timeIntervalSince1970: 1_000_000))
        #expect(SecretChanges.staleSessions(identities: [(i, [session])], catalog: cat, fingerprints: fp).isEmpty)
        // Changed behind the app's back (e.g. with `security`).
        try store.set("GH_TOKEN", value: "v2", identitySlug: nil)
        fp = SecretChanges.refresh(env, store: store, now: Date(timeIntervalSince1970: 3_000_000))
        #expect(SecretChanges.staleSessions(identities: [(i, [session])], catalog: cat, fingerprints: fp).count == 1)
    }

    @Test func profileValueWinsOverShared() throws {
        let (env, store, cat) = try setup()
        let i = identity(env, "work")
        let t = Date(timeIntervalSince1970: 1_000_000)
        try SecretChanges.recordSet(env, store: store, name: "GH_TOKEN", slug: "work", value: "own", at: t)
        try SecretChanges.recordSet(env, store: store, name: "GH_TOKEN", slug: nil, value: "shared", at: t.addingTimeInterval(500))
        let session = ClaudeSession(pid: 9, configDir: i.dir.path, bundleID: nil, cwd: nil, startedAt: t.addingTimeInterval(100))
        // The shared value changed after the session started, but this profile uses its own value.
        #expect(SecretChanges.staleSessions(identities: [(i, [session])], catalog: cat, fingerprints: SecretFingerprints.load(env)).isEmpty)
    }
}
