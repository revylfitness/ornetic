import Foundation
import Testing

@testable import ProfileKit

struct CodexPluginContractTests {
    @Test(.enabled(if: Self.integration))
    func emilAndOnlyPstackAcrossTwoPhysicalAccounts() throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        let claude = try PluginFixture(home: fx.env.home)
        try claude.addAccount(nil)
        let work = fx.env.home.appendingPathComponent(".codex_work")
        try FileOps.atomicWrite(Data("# work account\n".utf8), to: work.appendingPathComponent("config.toml"))
        let wanted = ["emil@emil-design", "pstack@cursor-plugins"]
        var service = CodexPluginService(env: fx.env)
        service.helper = fx.helper
        var declarations = [String: JSONValue]()
        func write(_ json: JSONValue, _ file: URL) throws {
            try FileOps.atomicWrite(Data(json.canonicalString.utf8), to: file)
        }
        for (name, market, origin) in [("emil", "emil-design", "emilkowalski/skills"), ("pstack", "cursor-plugins", "cursor/plugins")] {
            let root = fx.stage.appendingPathComponent(market)
            let cursor = name == "pstack"
            let rel = cursor ? "./harness/pstack/claude-code" : "./"
            let pkg = cursor ? root.appendingPathComponent("harness/pstack/claude-code") : root
            var entry: JSONValue = ["name": .string(name), "description": "Fixture"]
            if cursor { entry = ["name": "pstack", "version": "1.0.0", "description": "Fixture"] }
            try write(entry, pkg.appendingPathComponent(".claude-plugin/plugin.json"))
            try FileOps.atomicWrite(Data("fixture".utf8), to: pkg.appendingPathComponent("skills/review/SKILL.md"))
            var entries: [JSONValue] = [["name": .string(name), "source": .string(rel)]]
            if cursor {
                for agent in ["first", "second"] {
                    try FileOps.atomicWrite(Data("fixture".utf8), to: pkg.appendingPathComponent("agents/" + agent + ".md"))
                }
                entries.append(["name": "not-selected", "source": "./sibling"])
                try write(["name": "not-selected", "version": "1.0.0"], root.appendingPathComponent("sibling/.cursor-plugin/plugin.json"))
            }
            try write(["name": .string(market), "owner": ["name": "Fixture"], "plugins": .array(entries)],
                      root.appendingPathComponent(cursor ? ".cursor-plugin/marketplace.json" : ".claude-plugin/marketplace.json"))
            try fx.git(["init", "-qb", "main"], in: root)
            try fx.git(["add", "--all"], in: root)
            try fx.git(["commit", "-qm", name], in: root)
            let src = PluginFixture.github(origin)
            try claude.addMarketplace(market, source: src, plugins: [.init(name, source: .string(rel))], to: [nil])
            declarations[market] = PluginFixture.declaration(src)
            service.fixture["https://github.com/" + origin + ".git"] = root
        }
        try claude.setSettings(enabled: Dictionary(uniqueKeysWithValues: wanted.map { ($0, .bool(true)) }), declared: declarations)
        let members = CodexPluginReport.read(fx.env).members
        try #require(members.count == 2 && members[0].id != members[1].id)
        for (index, member) in members.enumerated() {
            let otherHome = members[1 - index].home
            let untouched = try CPFiles.tree(otherHome)
            for id in wanted {
                let add = try service.prepare(member: member.id, desired: id, action: .addMarketplace)
                #expect(add.lines.contains("Adds this marketplace only. No plugin is installed."))
                try #require(try service.apply(add).outcome == .done)
                #expect(try CPConfig(member.home).plugins[id] == nil)
                let install = try service.prepare(member: member.id, desired: id, action: .install)
                #expect(install.text == (try service.review(install.id)).text)
                #expect(!install.text.contains("not-selected"))
                if id.hasPrefix("pstack@") { #expect(install.lines.contains("Codex ignores 2 Claude agents.")) }
                try #require(try service.apply(install).outcome == .done)
            }
            #expect(try CPFiles.tree(otherHome) == untouched)
            #expect(try CPConfig(member.home).plugins == ["emil@emil-design": true, "pstack@cursor-plugins": true])
            #expect(try CodexPluginReport.installedDir(member.home, id: PluginID("not-selected@cursor-plugins")!) == nil)
        }
        #expect(CodexPluginReport.read(fx.env).members.allSatisfy {
            Set($0.rows.filter { $0.state == "installed" }.map(\.codexID)) == Set(wanted)
        })
    }

    @Test(.enabled(if: Self.integration))
    func prepareBindsOnlyTheNamedSourceAndDoesNotWriteMember() throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        let (service, id) = try fx.service()
        let before = try CPFiles.tree(fx.member)
        let review = try service.prepare(member: id, desired: "demo@probe", action: .addMarketplace)
        #expect(review.lines.contains("Adds this marketplace only. No plugin is installed."))
        #expect(try service.review(review.id).text == review.text)
        #expect(try CPFiles.tree(fx.member) == before)
        let added = try service.apply(review)
        #expect(added.outcome == .done)
        let install = try service.prepare(member: id, desired: "demo@probe", action: .install)
        #expect(try service.apply(install).outcome == .done)
        try fx.release("2.0.0")
        let update = try service.prepare(member: id, desired: "demo@probe", action: .updateMarketplace)
        try fx.release("3.0.0")
        let result = try service.apply(update)
        #expect(result.outcome == .done, "Final fixture outcome: \(result)")
        #expect(try CodexPluginReport.installedDir(fx.member, id: PluginID("demo@probe")!)?.lastPathComponent == "2.0.0")
    }

    static var integration: Bool { ProcessInfo.processInfo.environment["PD_CODEX_PLUGIN_INTEGRATION"] == "1" }
    @Test(.enabled(if: Self.integration))
    func actualLauncherReadsWithoutWritingAndReplaysOffline() throws {
        let fx = try CPTestFixture()
        defer { fx.clean() }
        let runner = try fx.runner()
        let build = try runner.run(
            runner.binary, ["--version"], home: fx.stage.appendingPathComponent("version"), access: .scratch)
        try #require(
            build.ok && build.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "codex-cli 0.172.0",
            "fixture version: \(build.status) \(build.stderr)")
        let remote = try CPRemote(fx.url)
        let op = CodexPluginCLI.Operation(action: .addMarketplace, market: "probe", plugin: "demo", remote: remote)
        var capture = try CPCapture(runner, "frozen")
        try capture.add(remote)
        let shadow = fx.stage.appendingPathComponent("shadow")
        try FileOps.ensureDirectory(shadow)
        let preview = try runner.mutation(op, home: shadow, mirrors: capture.mirrors, shadow: true)
        try #require(
            CodexPluginCLI.response(preview, op: op, home: shadow) == "ok",
            "private replay: \(preview.status) \(preview.stderr) \(preview.stdout)")
        let map = [fx.url: fx.repo]
        let before = try CPFiles.tree(fx.member)
        let raw = try runner.run(
            runner.binary, ["plugin", "marketplace", "list", "--json"], home: fx.member, access: .inspect)
        try #require(raw.ok, "fixture list: \(raw.status) \(raw.stderr)")
        let l = try runner.list(fx.member)
        #expect(before == (try CPFiles.tree(fx.member)))
        #expect(l.markets.isEmpty)
        let add = try runner.mutation(op, home: fx.member, mirrors: map, shadow: false)
        try #require(add.ok, "fixture add: \(add.stderr)")
        let listing = try runner.list(fx.member)
        #expect(listing.markets.contains { $0["name"]?.stringValue == "probe" })
        let install = try runner.mutation(
            .init(action: .install, market: "probe", plugin: "demo", remote: remote), home: fx.member, mirrors: map,
            shadow: false)
        try #require(install.ok, "fixture install: \(install.stderr)")
        #expect(try CPConfig(fx.member).plugins["demo@probe"] == true)
        #expect(!FileManager.default.fileExists(atPath: fx.member.appendingPathComponent("private-canary-write").path))
        try fx.release("2.0.0")
        let upgrade = CodexPluginCLI.Operation(action: .updateMarketplace, market: "probe", plugin: "demo", remote: remote)
        let changed = try runner.mutation(upgrade, home: fx.member, mirrors: map, shadow: false)
        try #require(
            CodexPluginCLI.response(changed, op: upgrade, home: fx.member) == "ok",
            "fixture upgrade: \(changed.status) \(changed.stderr) \(changed.stdout)")
        let denied = try runner.run(
            URL(fileURLWithPath: "/bin/sh"), ["-c", "cat \"$1\" > /dev/null || exit 17; exit 0", "fixture", fx.secret.path],
            home: fx.member, access: .inspect)
        #expect(!denied.ok)
    }
}
final class CPTestFixture {
    let root: URL, member: URL, stage: URL, repo: URL, secret: URL
    var helper: URL { stage.appendingPathComponent("OrneticPluginSupervisor") }
    let url = "https://github.com/ornetic-fixture/probe.git"
    var env: PDEnvironment
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/ornetic-native-" + UUID().uuidString)
        member = root.appendingPathComponent("account/.codex")
        stage = root.appendingPathComponent("staging")
        repo = stage.appendingPathComponent("repository")
        secret = root.appendingPathComponent("second/denied")
        for d in [root, member, stage, repo, secret.deletingLastPathComponent()] { try FileOps.ensureDirectory(d) }
        try Data("fabricated".utf8).write(to: secret)
        env = PDEnvironment(home: root.appendingPathComponent("account"), appSupport: root.appendingPathComponent("support"))
        let candidates = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map {
            URL(fileURLWithPath: String($0)).appendingPathComponent("codex")
        }
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw CPError.refused("Missing Codex test binary.")
        }
        env.codexCommand = stage.appendingPathComponent("codex")
        try FileManager.default.copyItem(at: CPFiles.canonical(binary), to: env.codexCommand!)
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        try FileManager.default.copyItem(
            at: CPFiles.canonical(checkout.appendingPathComponent(".build/debug/OrneticPluginSupervisor")), to: helper)
        let sign = try Subprocess.run(
            "/usr/bin/codesign", ["--force", "--options", "runtime", "--sign", "-", "--timestamp=none", helper.path],
            environment: ["HOME": root.path, "PATH": "/usr/bin:/bin"], cwd: root.path)
        try cpRequire(sign.ok, "Could not sign disposable supervisor.")
        try git(["init", "-qb", "main"])
        try release("1.0.0")
    }
    func release(_ version: String) throws {
        let files = [
            ".claude-plugin/marketplace.json":
                "{\"name\":\"probe\",\"owner\":{\"name\":\"Probe\"},\"plugins\":[{\"name\":\"demo\",\"source\":\"./pkg\"}]}",
            "pkg/.claude-plugin/plugin.json": "{\"name\":\"demo\",\"version\":\"\(version)\",\"description\":\"Fixture\"}",
            "pkg/skills/demo/SKILL.md": "---\nname: demo\ndescription: demo\n---\n\(version)",
        ]
        for (path, s) in files {
            let u = repo.appendingPathComponent(path)
            try FileOps.ensureDirectory(u.deletingLastPathComponent())
            try Data(s.utf8).write(to: u)
        }
        try git(["add", "--all"])
        try git(["commit", "-qm", version])
    }
    func git(_ args: [String], in dir: URL? = nil) throws {
        let e = [
            "PATH": "/usr/bin:/bin", "HOME": root.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_ALLOW_PROTOCOL": "file", "GIT_AUTHOR_NAME": "Fixture", "GIT_COMMITTER_NAME": "Fixture",
            "GIT_AUTHOR_EMAIL": "fixture@example.invalid", "GIT_COMMITTER_EMAIL": "fixture@example.invalid",
        ]
        try cpRequire(
            try Subprocess.run("/usr/bin/git", args, environment: e, cwd: (dir ?? repo).path, timeout: 8).ok, "Fixture Git failed.")
    }
    func service() throws -> (CodexPluginService, String) {
        let fx = try PluginFixture(home: env.home)
        try fx.addAccount(nil)
        let source = PluginFixture.github("ornetic-fixture/probe")
        try fx.setSettings(enabled: ["demo@probe": true], declared: ["probe": PluginFixture.declaration(source)])
        let witness = fx.clonePath("probe", in: nil)
        try FileOps.ensureDirectory(witness.deletingLastPathComponent())
        try FileManager.default.copyItem(at: repo, to: witness)
        try fx.know("probe", in: nil, source: source, installLocation: witness.path)
        var service = CodexPluginService(env: env)
        service.fixture = [url: repo]
        service.helper = try runner().supervisor
        let report = CodexPluginReport.read(env)
        guard let m = report.members.first, m.rows.first?.actions.isEmpty == false else {
            throw CPError.refused(
                "Fixture missing selection: "
                    + (report.members.first?.blocked ?? report.members.first?.rows.first?.detail ?? "no rows"))
        }
        return (service, m.id)
    }
    func runner() throws -> CodexPluginCLI {
        return try CodexPluginCLI(env: env, area: stage, helper: helper, fixture: [url: repo])
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
}
