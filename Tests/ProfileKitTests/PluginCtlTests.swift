import Foundation
import Testing
@testable import ProfileKit

/// `pdctl` plugin commands, in process against a throwaway home and the fake CLI (plan §2.11, §2.13).
@Suite struct PluginCtlTests {
    typealias CP = PluginFixture.CatalogPlugin

    /// Captured output and queued answers for one or more commands.
    final class IO {
        var out: [String] = []
        var err: [String] = []
        var answers: [String] = []
        var text: String { (out + err).joined(separator: "\n") }
        var outText: String { out.joined(separator: "\n") }
        var errText: String { err.joined(separator: "\n") }
        func reset() { out = []; err = [] }
    }

    static func ctl(_ r: PluginRun, _ io: IO, claude: Bool = true) -> PluginCtl {
        PluginCtl(env: r.env, claude: claude ? r.fake : nil, cliVersion: { [r] in r.cliVersion }, readWorld: r.readWorld,
                  now: r.nowFn, lockDeadline: 1, cache: FileDigestCache(), liveness: .dead,
                  out: { io.out.append($0) }, err: { io.err.append($0) },
                  stdinReader: { io.answers.isEmpty ? nil : io.answers.removeFirst() })
    }

    /// Runs one command with fresh output.
    @discardableResult
    static func run(_ r: PluginRun, _ io: IO, _ args: [String], claude: Bool = true) -> Int32 {
        io.reset()
        return ctl(r, io, claude: claude).run(args)
    }

    /// Every file under `dir`, relative, with its size and modification date.
    static func tree(_ dir: URL) -> [String: String] {
        var t: [String: String] = [:]
        guard let e = FileManager.default.enumerator(atPath: dir.path) else { return t }
        for case let rel as String in e {
            let a = try? FileManager.default.attributesOfItem(atPath: dir.path + "/" + rel)
            t[rel] = "\(a?[.size] ?? 0) \((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        return t
    }

    static func json(_ io: IO) throws -> [String: JSONValue] {
        try #require(try JSONValue.parse(io.outText).objectValue)
    }

    /// a is 1.1.0 in the marketplace; Default has 1.0.0, Account 2 has nothing.
    static func behindAndMissing() throws -> PluginRun {
        let r = try PluginRun(names: [nil, "2"], plugins: [CP("a", version: "1.1.0")])
        try r.fx.install("a@m", in: nil, version: "1.0.0", manifest: ["name": "a", "version": "1.0.0"])
        return r
    }

    // MARK: Routing

    @Test func routesOnlyPluginCommands() {
        #expect(PluginCtl.handles(["plugins"]))
        #expect(PluginCtl.handles(["plugins", "--json"]))
        #expect(PluginCtl.handles(["plugins", "check", "--profile", "2"]))
        #expect(PluginCtl.handles(["plan", "plugins"]))
        #expect(PluginCtl.handles(["plan", "--profile", "2", "plugins", "--save"]))
        #expect(!PluginCtl.handles(["plan", "match"]))
        #expect(!PluginCtl.handles(["plan", "--profile", "plugins", "match"]))
        #expect(PluginCtl.handles(["apply", "pp-abc"]))
        #expect(PluginCtl.handles(["apply", "--yes", "--profile", "2", "pp-abc"]))
        #expect(!PluginCtl.handles(["apply", "p-abc"]))
        #expect(!PluginCtl.handles(["apply", "--profile", "pp-abc", "p-1"]))
        #expect(PluginCtl.handles(["show", "pp-abc"]))
        #expect(PluginCtl.handles(["undo", "pp-abc", "--apply"]))
        #expect(!PluginCtl.handles(["undo", "abc"]))
        #expect(!PluginCtl.handles(["plans"]))
        #expect(!PluginCtl.handles([]))
    }

    @Test func pdctlHandsPluginCommandsOver() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let io = IO()
        let pd = PDCtl(env: r.env, runner: r.fake, out: { io.out.append($0) }, err: { io.err.append($0) }, stdinReader: { nil })
        #expect(pd.run(["undo", plan.id]) == 1)
        #expect(io.errText == PluginCtl.noUndoText)
        io.reset()
        #expect(pd.run(["plans"]) == 0)
        #expect(io.outText.contains(plan.id))
        #expect(io.outText.contains("Plugin installs and updates"))
        #expect(io.outText.contains("1 install"))
        #expect(io.outText.contains("pending"))
        #expect(r.fake.pluginCalls.isEmpty)
    }

    // MARK: plugins

    @Test func jsonEnvelope() throws {
        let r = try Self.behindAndMissing()
        let plan = try r.plan([r.step("s1", "a@m", in: "2")])
        let io = IO()
        #expect(Self.run(r, io, ["plugins", "--json"]) == 0)
        let o = try Self.json(io)
        #expect(o["v"] == .int(1))
        #expect(o["cliVersion"] == "2.1.400")
        #expect(o["cliSupported"] == true)
        #expect(o["historyDamaged"] == false)
        #expect(o["prefsReadable"] == true)
        #expect(o["halted"] == false)

        let groups = try #require(o["groups"]?.arrayValue)
        #expect(groups.count == 1)
        let g = groups[0]
        #expect(g["id"]?.stringValue == r.scene.group.id)
        #expect(g["settingsPath"] == "~/.claude/settings.json")
        let defaultId = PluginMember.id(forKey: r.memberKey()), twoId = PluginMember.id(forKey: r.memberKey("2"))
        #expect(g["members"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == [defaultId, twoId])
        #expect(g["members"]?.arrayValue?.first?["accounts"] == ["default"])

        let plugin = try #require(g["plugins"]?.arrayValue?.first)
        #expect(plugin["id"] == "a@m")
        let pairs = try #require(plugin["members"]?.arrayValue)
        #expect(pairs.map { $0["member"]?.stringValue } == [defaultId, twoId])
        #expect(pairs.map { $0["headline"]?.stringValue } == ["ok", "missing"])
        #expect(pairs[0]["version"] == "1.0.0")
        #expect(pairs[0]["update"]?["code"] == "updateAvailable")
        #expect(pairs[0]["update"]?["target"] == "1.1.0")
        #expect(pairs[0]["update"]?["proven"] == true)
        #expect(pairs[1]["installTarget"] == "1.1.0")
        #expect(pairs[1]["message"] == "Not installed. Install puts 1.1.0 there.")

        let plans = try #require(o["plans"]?.arrayValue)
        #expect(plans.map { $0["id"]?.stringValue } == [plan.id])
        #expect(plans[0]["status"] == "pending")
        #expect(plans[0]["steps"]?.arrayValue?.first?["member"]?.stringValue == twoId)
        #expect(plans[0]["steps"]?.arrayValue?.first?["state"] == "pending")
        #expect(plans[0]["steps"]?.arrayValue?.first?["target"] == "1.1.0")

        // Read-only: nothing but the version question reaches Claude.
        #expect(r.fake.pluginCalls.isEmpty)
        #expect(r.fake.allArgs.isEmpty)
    }

    @Test func textListing() throws {
        let r = try Self.behindAndMissing()
        let io = IO()
        #expect(Self.run(r, io, ["plugins"]) == 0)
        #expect(io.out.first == "Claude Code 2.1.400")
        #expect(io.out.contains("Settings: ~/.claude/settings.json"))
        #expect(io.out.contains("    Default: Installed 1.0.0."))
        #expect(io.out.contains("      Update to 1.1.0 available."))
        #expect(io.out.contains("    Account 2: Not installed. Install puts 1.1.0 there."))
    }

    @Test func demoScenarios() throws {
        let r = try PluginRun()
        let io = IO()
        #expect(Self.run(r, io, ["plugins", "--demo"], claude: false) == 0)
        #expect(io.out.first == "Claude Code \(PluginCtl.demoCLIVersion)")
        #expect(io.outText.contains("Account 3: Not installed. Install puts 2.0.0 there."))
        #expect(Self.run(r, io, ["plugins", "--demo", "split", "--json"], claude: false) == 0)
        #expect(try Self.json(io)["groups"]?.arrayValue?.count == 2)
        #expect(Self.run(r, io, ["plugins", "--demo", "nope"], claude: false) == 2)
        #expect(io.errText == "Unknown demo nope. Try: mixed, split.")
        #expect(Self.run(r, io, ["plugins", "--demo", "--save"], claude: false) == 2)
    }

    @Test func damagedHistory() throws {
        let r = try PluginRun()
        try Data("not json\n".utf8).write(to: r.env.pluginJournalFile)
        let io = IO()
        #expect(Self.run(r, io, ["plugins"]) == 1)
        #expect(io.out.contains(PluginJournal.damagedMessage))
        #expect(Self.run(r, io, ["plugins", "--json"]) == 1)
        #expect(try Self.json(io)["historyDamaged"] == true)
        #expect(Self.run(r, io, ["plan", "plugins"]) == 1)
        #expect(io.errText == PluginJournal.damagedMessage)
        #expect(Self.run(r, io, ["plugins", "resume", "--yes"]) == 1)
    }

    @Test func oldClaude() throws {
        let r = try PluginRun()
        r.cliVersion = "2.1.100"
        let io = IO()
        #expect(Self.run(r, io, ["plugins"]) == 0)
        #expect(io.out.contains(PluginCLI.tooOldMessage))
        #expect(Self.run(r, io, ["plan", "plugins", "--save"]) == 1)
        #expect(io.errText == PluginCLI.tooOldMessage)
        #expect(PluginPlan.all(r.env).isEmpty)
        #expect(Self.run(r, io, ["plugins", "check"]) == 1)
        #expect(r.fake.pluginCalls.isEmpty)
    }

    // MARK: plan plugins

    @Test func planPreviewSavesNothing() throws {
        let r = try PluginRun(names: [nil, "2"])
        try? FileManager.default.removeItem(at: r.env.pluginFingerprintKey)
        let before = Self.tree(r.env.appSupport)
        let io = IO()
        #expect(Self.run(r, io, ["plan", "plugins"]) == 0)
        #expect(io.out.contains("  s1  Install a@m in Default → 1.0.0"))
        #expect(io.out.contains("  s2  Install a@m in Account 2 → 1.0.0"))
        #expect(io.out.contains(PluginCtl.noUndoText))
        #expect(io.out.last == "Nothing was saved. Run again with --save to save this plan.")
        #expect(Self.tree(r.env.appSupport) == before)
        #expect(r.fake.pluginCalls.isEmpty)

        #expect(Self.run(r, io, ["plan", "plugins", "--save"]) == 0)
        let plans = PluginPlan.all(r.env)
        #expect(plans.count == 1)
        #expect(plans.first?.steps.map(\.stepId) == ["s1", "s2"])
        #expect(plans.first?.origin == .manual)
        let id = try #require(plans.first?.id)
        #expect(io.out.last == "Saved plan \(id) (steps s1, s2). Run: pdctl apply \(id)")
        #expect(FileOps.exists(r.env.pluginFingerprintKey))
        #expect(r.fake.pluginCalls.isEmpty)
    }

    @Test func planUpdatesOnlyWhenAsked() throws {
        let r = try Self.behindAndMissing()
        let io = IO()
        #expect(Self.run(r, io, ["plan", "plugins"]) == 0)
        #expect(io.out.contains("  s1  Install a@m in Account 2 → 1.1.0"))
        #expect(!io.outText.contains("Update"))

        #expect(Self.run(r, io, ["plan", "plugins", "--update"]) == 0)
        #expect(io.out.contains("  s1  Update a@m in Default: 1.0.0 → 1.1.0"))
        #expect(io.out.contains("  s2  Install a@m in Account 2 → 1.1.0"))

        #expect(Self.run(r, io, ["plan", "--profile", "default", "plugins", "--update"]) == 0)
        #expect(io.out.contains("  s1  Update a@m in Default: 1.0.0 → 1.1.0"))
        #expect(!io.outText.contains("Account 2"))
        #expect(PluginPlan.all(r.env).isEmpty)
    }

    @Test func planShowsListChangesAndNothingToDo() throws {
        let r = try PluginRun(plugins: [CP("a", dependencies: ["b"]), CP("b")], enabled: ["a@m": true])
        let io = IO()
        #expect(Self.run(r, io, ["plan", "plugins"]) == 0)
        #expect(io.out.contains("          Also installs b@m → 1.0.0"))
        #expect(io.outText.contains("List change: Turns on b for Default"))

        let done = try PluginRun()
        try done.fx.install("a@m", in: nil, version: "1.0.0")
        #expect(Self.run(done, io, ["plan", "plugins"]) == 0)
        #expect(io.out.last == "Nothing to install.")
        #expect(Self.run(done, io, ["plan", "plugins", "--update"]) == 0)
        #expect(io.out.last == "Nothing to install or update.")
    }

    @Test func planSkipsSyncOff() throws {
        let r = try PluginRun(names: [nil, "2"])
        let two = r.memberKey("2")
        try r.setPrefs { $0.syncOff = [two] }
        let io = IO()
        #expect(Self.run(r, io, ["plan", "plugins"]) == 0)
        #expect(io.out.contains("  s1  Install a@m in Default → 1.0.0"))
        #expect(io.out.contains("  Skipped: sync is off for Account 2."))
        #expect(!io.outText.contains("s2"))
    }

    @Test func usageErrorsComeFirstAndSaveNothing() throws {
        let r = try PluginRun()
        let io = IO()
        for args in [["plan", "plugins", "--profile"], ["plan", "plugins", "--bogus"], ["plan", "plugins", "--profile", "nope"],
                     ["plan", "plugins", "extra"], ["plugins", "--update"], ["plugins", "check", "--yes"], ["plugins", "frob"],
                     ["apply"], ["apply", "pp-x", "--save"], ["apply", "pp-x", "--profile", "nope"], ["show"],
                     ["undo", "pp-x", "extra"]] {
            #expect(Self.run(r, io, args, claude: false) == 2, "\(args)")
            #expect(io.err.last == PluginCtl.usage, "\(args)")
        }
        #expect(Self.run(r, io, ["plan", "plugins", "--profile", "nope"]) == 2)
        #expect(io.err.first == "Unknown profile nope.")
        #expect(PluginPlan.all(r.env).isEmpty)
        #expect(r.fake.pluginCalls.isEmpty)
    }

    @Test func missingClaude() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let io = IO()
        for args in [["plugins"], ["plugins", "--json"], ["plan", "plugins"], ["plugins", "check"], ["apply", plan.id, "--yes"]] {
            #expect(Self.run(r, io, args, claude: false) == 1, "\(args)")
            #expect(io.errText == PluginCtl.cantFindClaude, "\(args)")
        }
        // Commands that need no Claude still work.
        #expect(Self.run(r, io, ["plugins", "resume", "--yes"], claude: false) == 0)
        #expect(Self.run(r, io, ["show", plan.id], claude: false) == 0)
        #expect(Self.run(r, io, ["plugins", "--demo"], claude: false) == 0)
    }

    // MARK: apply

    @Test func applyFiltersAndExitCodes() throws {
        let r = try PluginRun(names: [nil, "2"])
        let plan = try r.plan([r.step("s1", "a@m"), r.step("s2", "a@m", in: "2")])
        let io = IO()

        #expect(Self.run(r, io, ["apply", plan.id, "--yes", "--profile", "2"]) == 0)
        #expect(io.out.contains("  s2  a@m in Account 2: Installed."))
        #expect(io.out.contains("  s1  not run (not selected)"))
        #expect(r.history.stepState(plan.id, "s2") == .finished)
        #expect(r.history.stepState(plan.id, "s1") == .pending)
        #expect(r.fake.pluginCalls.filter { $0.args[1] == "install" }.count == 1)

        r.fake.applyEffect = false
        #expect(Self.run(r, io, ["apply", plan.id, "--yes"]) == 1)
        #expect(r.history.stepState(plan.id, "s1") == .failed)
        #expect(io.outText.contains("[finished]"))

        r.fake.applyEffect = nil
        #expect(Self.run(r, io, ["apply", plan.id, "--yes"]) == 0)
        #expect(r.history.stepState(plan.id, "s1") == .finished)

        #expect(Self.run(r, io, ["apply", plan.id]) == 0)
        #expect(io.out.last == "Nothing to run.")
        #expect(Self.run(r, io, ["apply", "pp-missing", "--yes"]) == 1)
        #expect(io.errText == "No plugin plan pp-missing.")
        #expect(r.fake.pluginCalls.filter { $0.args[1] == "install" }.count == 3)
    }

    @Test func applyAsksFirst() throws {
        let r = try PluginRun(plugins: [CP("a", dependencies: ["b"]), CP("b")], enabled: ["a@m": true])
        let plan = try r.installPlan()
        let io = IO()
        io.answers = ["n"]
        #expect(Self.run(r, io, ["apply", plan.id]) == 1)
        #expect(io.outText.contains("List change: Turns on b for Default"))
        #expect(io.out.contains(PluginCtl.noUndoText))
        #expect(io.out.contains("Run 1 step? [y/N]"))
        #expect(io.out.last == "Cancelled.")
        #expect(r.fake.pluginCalls.isEmpty)
        #expect(r.history.stepState(plan.id, "s1") == .pending)

        // No answer at all is a no.
        #expect(Self.run(r, io, ["apply", plan.id]) == 1)
        #expect(r.fake.pluginCalls.isEmpty)

        io.answers = ["y"]
        #expect(Self.run(r, io, ["apply", plan.id]) == 0)
        #expect(r.history.stepState(plan.id, "s1") == .finished)
        #expect(r.settings()["enabledPlugins"] == ["a@m": true, "b@m": true])
    }

    @Test func showPlan() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let io = IO()
        #expect(Self.run(r, io, ["show", plan.id]) == 0)
        #expect(io.out.first == "\(plan.id)  pending  1 install")
        #expect(io.out.contains("  s1  Install a@m in Default → 1.0.0  [pending]"))
        #expect(Self.run(r, io, ["apply", plan.id, "--yes"]) == 0)
        #expect(Self.run(r, io, ["show", plan.id]) == 0)
        #expect(io.out.first == "\(plan.id)  applied  1 install")
        #expect(io.out.contains("      Installed."))
        #expect(Self.run(r, io, ["show", "pp-missing"]) == 1)
    }

    @Test func undoIsRefused() throws {
        let r = try PluginRun()
        let plan = try r.installPlan()
        let io = IO()
        #expect(Self.run(r, io, ["undo", plan.id]) == 1)
        #expect(io.errText == PluginCtl.noUndoText)
        #expect(io.errText == "Can't be undone in Ornetic. Uninstalling in Claude can turn this plugin off and clear its shared options for every account using this settings file. Other folders may keep their installed copies.")
        #expect(Self.run(r, io, ["undo", plan.id, "--apply", "--yes"]) == 1)
        #expect(r.fake.pluginCalls.isEmpty)
    }

    // MARK: check, resume

    @Test func checkAndResume() throws {
        let r = try PluginRun()
        let io = IO()
        #expect(Self.run(r, io, ["plugins", "check"]) == 0)
        #expect(io.out == ["Default, m: Checked. No changes."])
        #expect(r.fake.pluginCalls.map(\.args) == [["plugin", "marketplace", "update", "m", "--json"]])

        r.fake.checkStatus = 3
        #expect(Self.run(r, io, ["plugins", "check", "--profile", "default"]) == 1)
        #expect(io.out == ["Default, m: Couldn't check (exit 3)."])
        r.fake.checkStatus = 0

        #expect(Self.run(r, io, ["plugins", "resume"]) == 0)
        #expect(io.out == ["Plugin sync isn't stopped."])

        r.fake.checkEffect = { [r] in
            var s = r.settings()
            s["enabledPlugins"] = ["a@m": true, "b@m": true]
            try? r.writeSettings(s)
        }
        #expect(Self.run(r, io, ["plugins", "check"]) == 1)
        #expect(io.out == ["Default, m: \(PluginChecks.unexpectedMessage)"])
        r.fake.checkEffect = nil

        #expect(Self.run(r, io, ["plugins", "check"]) == 1)
        #expect(io.errText == PluginJournal.haltedMessage)
        #expect(Self.run(r, io, ["plugins"]) == 0)
        #expect(io.out.contains(PluginJournal.haltedMessage))
        #expect(io.outText.contains("Default: marketplace m"))

        io.answers = ["n"]
        #expect(Self.run(r, io, ["plugins", "resume"]) == 1)
        #expect(r.history.isHalted)
        io.answers = ["yes"]
        #expect(Self.run(r, io, ["plugins", "resume"]) == 0)
        #expect(io.out.last == "Plugin sync resumed.")
        #expect(!r.history.isHalted)
        #expect(Self.run(r, io, ["plugins", "check"]) == 0)
    }

    @Test func checkSkipsWhatItCannotCheck() throws {
        let r = try PluginRun()
        try r.setPrefs { $0.syncOff = [r.memberKey()] }
        let io = IO()
        #expect(Self.run(r, io, ["plugins", "check"]) == 0)
        #expect(io.out == ["Default: skipped, sync is off", "Nothing to check."])
        #expect(Self.run(r, io, ["plugins", "check", "--profile", "default"]) == 1)
        #expect(r.fake.pluginCalls.isEmpty)
    }

    // MARK: Privacy

    @Test func optionValuesAndStderrNeverShow() throws {
        let r = try PluginRun(names: [nil, "2"])
        let plan = try r.plan([r.step("s1", "a@m"), r.step("s2", "a@m", in: "2")])
        let io = IO()
        var all = ""
        #expect(Self.run(r, io, ["apply", plan.id, "--yes", "--profile", "default"]) == 0)
        all += io.text
        r.fake.reply = .failed(code: "other", message: "boom")
        #expect(Self.run(r, io, ["apply", plan.id, "--yes"]) == 1)
        all += io.text
        #expect(io.outText.contains("Claude said: boom"))
        for args in [["plugins"], ["plugins", "--json"], ["show", plan.id], ["plans"]] where PluginCtl.handles(args) {
            Self.run(r, io, args)
            all += io.text
        }
        #expect(all.contains("Needs setup: region"))
        #expect(!all.contains("SECRET-TOKEN"))
        #expect(!r.journalText.contains("SECRET-TOKEN"))
    }

    // MARK: Live routing

    /// `runLive` on a cold cache: no login shell, no files written, whether or not `claude` is on PATH.
    @Test func liveRunStartsNoShellAndSavesNothing() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("pd-ctl-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let home = URL(fileURLWithPath: try FileOps.strictRealPath(tmp))
        let marker = home.appendingPathComponent("shell-ran")
        try "touch '\(marker.path)'\n".write(to: home.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)

        // Positive control: a login shell in this home does leave the marker.
        _ = ClaudeLocator.askShell(home: home)
        #expect(FileOps.exists(marker))
        try fm.removeItem(at: marker)

        let io = IO()
        func live(_ args: [String], path: String) -> Int32 {
            io.reset()
            return PluginCtl.runLive(args, home: home, processPATH: path, out: { io.out.append($0) }, err: { io.err.append($0) },
                                     stdinReader: { nil })
        }
        var before = Self.tree(home)
        #expect(live(["plugins"], path: "") == 1)
        #expect(io.errText == PluginCtl.cantFindClaude)
        #expect(live(["plan", "plugins", "--save"], path: "/nonexistent") == 1)
        #expect(!FileOps.exists(marker))
        #expect(Self.tree(home) == before)

        let bin = home.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let claude = bin.appendingPathComponent("claude")
        try "#!/bin/sh\necho '2.1.400 (Claude Code)'\n".write(to: claude, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        before = Self.tree(home)
        #expect(live(["plugins", "--json"], path: bin.path) == 0)
        #expect(try Self.json(io)["cliVersion"] == "2.1.400")
        #expect(live(["plugins"], path: bin.path) == 0)
        #expect(io.out.contains("No Claude accounts found."))
        #expect(!FileOps.exists(marker))
        #expect(Self.tree(home) == before)
    }
}
