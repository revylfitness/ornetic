import Darwin
import Foundation
import Testing
@testable import ProfileKit

final class Tally: @unchecked Sendable { var n = 0 }

/// A Codex account in a throwaway home, changed through the plan executor.
final class CodexRig {
    let h: TestHome
    let id: Identity
    let check = RecordingCodexCheck()
    let ex: PlanExecutor
    let systemFile: URL
    /// Runs on every backend the executor makes (hooks, a pretend owner).
    var configure: (CodexBackend) -> Void = { _ in }

    init(_ toml: String?, mode: mode_t = 0o600) throws {
        let h = try TestHome()
        self.h = h
        let dir = h.root.appendingPathComponent(".codex_one")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        id = Identity(slug: "codex-one", dir: dir, isDefault: false, displayName: "one")
        systemFile = h.root.appendingPathComponent("etc-codex/config.toml")
        ex = PlanExecutor(env: h.env, runner: FakeClaude(home: h.root), identities: [id])
        if let toml { try write(toml, mode: mode) }
        let check = self.check, sys = systemFile, env = h.env
        ex.makeBackend = { [weak self] i in
            let b = CodexBackend(env: env, check: check, identity: i)
            b.systemFile = sys
            self?.configure(b)
            return b
        }
    }

    var file: URL { id.dir.appendingPathComponent("config.toml") }
    var bytes: Data { (try? Data(contentsOf: file)) ?? Data() }
    var text: String { String(decoding: bytes, as: UTF8.self) }
    var mode: Int { permissions(file) }
    func backend() -> CodexBackend { ex.backend(for: id) as! CodexBackend }
    func servers() -> [String: JSONValue] { backend().read().mcpServers }

    /// Replaces the file the way an editor does: a new file renamed over it.
    func write(_ s: String, mode: mode_t = 0o600) throws {
        let tmp = id.dir.appendingPathComponent(".outside-\(UUID().uuidString.prefix(6))")
        try Data(s.utf8).write(to: tmp)
        chmod(tmp.path, mode)
        guard rename(tmp.path, file.path) == 0 else { throw PDError.io("rename failed") }
    }

    /// Another app's edit, keeping the file's mode.
    func edit(_ change: (String) -> String) throws { try write(change(text), mode: mode_t(mode)) }

    func op(_ kind: OpKind, _ name: String, _ def: JSONValue? = nil) -> PlanOp {
        PlanOp(kind: kind, identitySlug: id.slug, name: name, newDef: def, oldDef: kind == .mcpAdd ? nil : servers()[name])
    }

    @discardableResult
    func apply(_ ops: [PlanOp]) -> (plan: ChangePlan, report: ApplyReport) {
        var plan = ChangePlan(title: "t", ops: ops)
        let r = ex.apply(&plan)
        return (plan, r)
    }

    @discardableResult
    func undo(_ plan: ChangePlan) throws -> ApplyReport {
        #expect(ex.undoBlocker(for: plan) == nil)
        var u = try #require(ex.undoPlan(for: plan))
        return ex.apply(&u)
    }

    func postEntryHash(_ plan: ChangePlan, _ name: String) -> String? {
        Journal(url: h.env.journalFile).lines().last { $0.planId == plan.id && $0.name == name && $0.status == .done }?.postEntryHash
    }
}

func permissions(_ u: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

func sha(_ s: String) -> String { Hashing.sha256Hex(Data(s.utf8)) }

func appendInPlace(_ u: URL, _ s: String) {
    guard let fh = try? FileHandle(forWritingTo: u) else { return }
    _ = try? fh.seekToEnd()
    try? fh.write(contentsOf: Data(s.utf8))
    try? fh.close()
}

/// Shaped like a real `~/.codex/config.toml`, with made-up values.
enum CodexFixture {
    static let aSpan = "\n# servers\n[mcp_servers.a]\ncommand = \"npx\"\nargs = [\"-y\", \"@acme/a\"]\n"
    static let bSpan = "\n[mcp_servers.b]\nurl = \"https://b.example.com/mcp\"\nbearer_token_env_var = \"B_TOKEN\"\n"
    static let cSpan = "\n[mcp_servers.c]\ncommand = \"c-server\"\nenabled = false\nstartup_timeout_sec = 20\n\n[mcp_servers.c.env]\nLEVEL = \"debug\"\n"
    static let head = "model = \"gpt-5\"\nmodel_reasoning_effort = \"high\"\n\n[features]\nweb_search = true\n\n[projects.\"/tmp/somewhere\"]\ntrust_level = \"untrusted\"\n"
    static let tail = "\n[model_providers.x]\nname = \"X\"\nbase_url = \"https://x.example.com\"\n"
    static let file = head + aSpan + bSpan + cSpan + tail
}

@Suite struct CodexBackendTests {
    let newDef: JSONValue = .stdio("npx", args: ["srv"])
    let newText = "\n[mcp_servers.new]\ncommand = \"npx\"\nargs = [\"srv\"]\n"

    // MARK: Reading

    @Test func readsServersInClaudesForm() throws {
        let r = try CodexRig(CodexFixture.file)
        let b = r.backend()
        let s = b.read().mcpServers
        #expect(Set(s.keys) == ["a", "b", "c"])
        #expect(b.same(s["a"]!, .stdio("npx", args: ["-y", "@acme/a"])))
        #expect(b.same(s["b"]!, .http("https://b.example.com/mcp", headers: ["Authorization": "Bearer ${B_TOKEN}"])))
        #expect(b.same(s["c"]!, .stdio("c-server", env: ["LEVEL": "debug"])))
        #expect(!b.same(s["a"]!, .stdio("npx", args: ["-y", "@acme/other"])))
        #expect(b.entryHashes()["b"] == sha(CodexFixture.bSpan))
        #expect(b.entryHashes()["c"] == sha(CodexFixture.cSpan))
        #expect(b.entryHashes()["zz"] == nil)
        #expect(b.file == r.file)
    }

    @Test func aMissingFolderOrFileReads() throws {
        let r = try CodexRig(nil)
        #expect(r.backend().read().status == .ok)
        #expect(r.servers().isEmpty)
        try FileManager.default.removeItem(at: r.id.dir)
        #expect(r.backend().read().status == .missing)
        let report = r.apply([r.op(.mcpAdd, "new", newDef)]).report
        #expect(report.failures.first?.message == "Codex's folder for one isn't there.")
    }

    @Test func aFileThatWontParseIsNeverWritten() throws {
        let r = try CodexRig("[mcp_servers.a]\ncommand = \"a\"\ncommand = \"b\"\n")
        guard case .unreadable(let why) = r.backend().read().status else { Issue.record("should be unreadable"); return }
        #expect(why.hasPrefix("Codex's settings file couldn't be read ("))
        let before = r.bytes
        #expect(!r.apply([r.op(.mcpAdd, "new", newDef)]).report.ok)
        #expect(r.bytes == before)
    }

    // MARK: Round trips

    @Test func addThenUndoGivesBackTheSameBytesAndMode() throws {
        let r = try CodexRig(CodexFixture.file, mode: 0o640)
        let (plan, report) = r.apply([r.op(.mcpAdd, "new", newDef)])
        #expect(report.ok, "\(report.failures)")
        #expect(r.text == CodexFixture.head + CodexFixture.aSpan + CodexFixture.bSpan + CodexFixture.cSpan + newText + CodexFixture.tail)
        #expect(r.mode == 0o640)
        // Codex was asked about the new table alone, as written.
        #expect(r.check.calls.map { String(decoding: $0.serverText, as: UTF8.self) } == [String(newText.dropFirst())])
        #expect(r.check.calls.allSatisfy { $0.layer == nil })
        #expect(r.postEntryHash(plan, "new") == sha(newText))
        #expect(try r.undo(plan).ok)
        #expect(r.text == CodexFixture.file)
        #expect(r.mode == 0o640)
        #expect(r.check.calls.count == 1, "removing isn't checked")
        #expect(r.postEntryHash(plan, "new") == sha(newText))
    }

    @Test func removingThreeThenUndoGivesBackTheSameBytes() throws {
        let r = try CodexRig(CodexFixture.file)
        let (plan, report) = r.apply(["a", "b", "c"].map { r.op(.mcpRemove, $0) })
        #expect(report.ok, "\(report.failures)")
        #expect(r.text == CodexFixture.head + CodexFixture.tail)
        #expect(r.check.calls.isEmpty)
        #expect(r.postEntryHash(plan, "b") == JournalEntry.absent)
        let undo = try r.undo(plan)
        #expect(undo.ok, "\(undo.failures)")
        #expect(r.text == CodexFixture.file)
    }

    @Test func replaceKeepsCodexOnlyKeysAndUndoGivesBackTheSameBytes() throws {
        let r = try CodexRig(CodexFixture.file)
        let def: JSONValue = .stdio("c-server", args: ["--v2"], env: ["LEVEL": "info"])
        let (plan, report) = r.apply([r.op(.mcpReplace, "c", def)])
        #expect(report.ok, "\(report.failures)")
        let body = "command = \"c-server\"\nargs = [\"--v2\"]\nenv = { LEVEL = \"info\" }\nenabled = false\nstartup_timeout_sec = 20\n"
        #expect(r.text == CodexFixture.head + CodexFixture.aSpan + CodexFixture.bSpan + "\n[mcp_servers.c]\n" + body + CodexFixture.tail)
        #expect(r.check.calls.count == 1)
        #expect(r.backend().same(r.servers()["c"]!, def))
        let undo = try r.undo(plan)
        #expect(undo.ok, "\(undo.failures)")
        #expect(r.text == CodexFixture.file)
    }

    @Test func replaceKeepsTheLoginCallbackAddress() throws {
        let toml = "[mcp_servers.h]\nurl = \"https://h.example.com/mcp\"\noauth = { client_id = \"c\", callback_url = \"http://localhost:9/cb\" }\n"
        let r = try CodexRig(toml)
        let def: JSONValue = ["type": "http", "url": "https://h.example.com/v2", "oauth": ["clientId": "c2"]]
        let (plan, report) = r.apply([r.op(.mcpReplace, "h", def)])
        #expect(report.ok, "\(report.failures)")
        guard case .standard(let span)? = CodexServers(try TOMLDocument(data: r.bytes)).entries["h"] else {
            Issue.record("h is gone"); return
        }
        #expect(span.value["url"] == .string("https://h.example.com/v2"))
        #expect(span.value["oauth"] == .table(["client_id": .string("c2"), "callback_url": .string("http://localhost:9/cb")]))
        #expect(try r.undo(plan).ok)
        #expect(r.text == toml)
    }

    @Test func fifteenAddsThenUndo() throws {
        let r = try CodexRig(CodexFixture.file)
        let names = (1...15).map { String(format: "s%02d", $0) }
        let (plan, report) = r.apply(names.map { r.op(.mcpAdd, $0, .stdio("cmd-\($0)")) })
        #expect(report.ok, "\(report.failures)")
        let doc = try TOMLDocument(data: r.bytes)
        #expect(CodexServers(doc).orderedNames == ["a", "b", "c"] + names)
        #expect(r.text.hasSuffix(CodexFixture.tail))
        let undo = try r.undo(plan)
        #expect(undo.ok, "\(undo.failures)")
        #expect(r.text == CodexFixture.file)
    }

    @Test func undoOfARemoveGoesBackAfterTheServerItFollowed() throws {
        let r = try CodexRig(CodexFixture.file)
        let plan = r.apply([r.op(.mcpRemove, "b")]).plan
        // Another app adds a key to `a`, so its text grows.
        let grown = "args = [\"-y\", \"@acme/a\"]\nstartup_timeout_sec = 5\n"
        try r.edit { $0.replacingOccurrences(of: "args = [\"-y\", \"@acme/a\"]\n", with: grown) }
        let undo = try r.undo(plan)
        #expect(undo.ok, "\(undo.failures)")
        #expect(r.text == CodexFixture.file.replacingOccurrences(of: "args = [\"-y\", \"@acme/a\"]\n", with: grown))
    }

    @Test func undoOfARemoveAfterItsNeighbourWasRenamedGoesAfterTheLastServer() throws {
        let r = try CodexRig(CodexFixture.file)
        let plan = r.apply([r.op(.mcpRemove, "b")]).plan
        try r.edit { $0.replacingOccurrences(of: "[mcp_servers.a]", with: "[mcp_servers.a2]") }
        let undo = try r.undo(plan)
        #expect(undo.ok, "\(undo.failures)")
        let aRenamed = CodexFixture.aSpan.replacingOccurrences(of: "[mcp_servers.a]", with: "[mcp_servers.a2]")
        #expect(r.text == CodexFixture.head + aRenamed + CodexFixture.cSpan + CodexFixture.bSpan + CodexFixture.tail)
    }

    @Test func undoIsBlockedOnlyWhenThatServerChanged() throws {
        let r = try CodexRig(CodexFixture.file)
        let plan = r.apply([r.op(.mcpAdd, "new", newDef)]).plan
        try r.edit { $0.replacingOccurrences(of: "model = \"gpt-5\"", with: "model = \"o3\"") }
        #expect(r.ex.undoBlocker(for: plan) == nil)
        try r.edit { $0.replacingOccurrences(of: "args = [\"srv\"]", with: "args = [\"srv2\"]") }
        #expect(r.ex.undoBlocker(for: plan) == "new on one changed since.")
    }

    @Test func undoWontPutBackABackupThatDoesNotMatch() throws {
        let r = try CodexRig(CodexFixture.file)
        let plan = r.apply([r.op(.mcpRemove, "b")]).plan
        let inverse = try #require(Journal(url: r.h.env.journalFile).entries(forPlan: plan.id).first { $0.name == "b" }?.inverse)
        let copy = URL(fileURLWithPath: try #require(inverse.backupPath))
        #expect(inverse.spanHashBefore == sha(CodexFixture.bSpan))
        #expect(inverse.anchor == ["mcp_servers", "a"])
        let tampered = String(decoding: try Data(contentsOf: copy), as: UTF8.self).replacingOccurrences(of: "b.example.com", with: "evil.example.com")
        try Data(tampered.utf8).write(to: copy)
        let undo = try r.undo(plan)
        #expect(undo.failures.first?.message == "The backup of b doesn't match what was there, so it can't be put back.")
        #expect(r.servers()["b"] == nil)
    }

    // MARK: Someone else changing the file

    @Test func aServerChangedByAnotherAppMidChangeIsRefused() throws {
        let r = try CodexRig(CodexFixture.file)
        let op = r.op(.mcpAdd, "new", newDef)
        let n = Tally()
        r.configure = { [unowned r] b in
            b.afterRead = { n.n += 1; if n.n == 1 { try? r.edit { $0.replacingOccurrences(of: "@acme/a\"", with: "@acme/a2\"") } } }
        }
        let report = r.apply([op]).report
        #expect(report.failures.first?.message == CodexWords.stale)
        #expect(r.text == CodexFixture.file.replacingOccurrences(of: "@acme/a\"", with: "@acme/a2\""))
    }

    @Test func otherSettingsChangedMidChangeAreKept() throws {
        let r = try CodexRig(CodexFixture.file)
        let op = r.op(.mcpAdd, "new", newDef)
        let n = Tally()
        r.configure = { [unowned r] b in
            b.afterRead = { n.n += 1; if n.n == 1 { try? r.edit { $0.replacingOccurrences(of: "model = \"gpt-5\"", with: "model = \"o3\"") } } }
        }
        let report = r.apply([op]).report
        #expect(report.ok, "\(report.failures)")
        #expect(r.text == (CodexFixture.head + CodexFixture.aSpan + CodexFixture.bSpan + CodexFixture.cSpan + newText + CodexFixture.tail)
            .replacingOccurrences(of: "model = \"gpt-5\"", with: "model = \"o3\""))
    }

    @Test func aServerChangedSinceTheSwitchWasBuiltIsLeftAlone() throws {
        let r = try CodexRig(CodexFixture.file)
        let remove = r.op(.mcpRemove, "a")
        let replace = r.op(.mcpReplace, "c", .stdio("c2"))
        try r.edit { $0.replacingOccurrences(of: "@acme/a\"", with: "@acme/a2\"").replacingOccurrences(of: "\"c-server\"", with: "\"c-server2\"") }
        let before = r.bytes
        #expect(r.apply([remove]).report.failures.first?.message == CodexWords.stale)
        #expect(r.apply([replace]).report.failures.first?.message == CodexWords.stale)
        #expect(r.bytes == before)
    }

    @Test func aFileBeingWrittenIsBusyUntilItSettles() throws {
        let r = try CodexRig(CodexFixture.file)
        let b = r.backend()
        b.afterRead = { [file = r.file] in appendInPlace(file, "# more\n") }
        #expect(throws: PDError.refused(CodexWords.busy)) { try b.prepare(planId: "p") }
        let n = Tally()
        b.afterRead = { [file = r.file] in n.n += 1; if n.n == 1 { appendInPlace(file, "# more\n") } }
        #expect(try b.prepare(planId: "p") == nil)
        #expect(n.n == 2)
    }

    @Test func aWriteRacingTheSwapIsTriedAgainOnce() throws {
        let r = try CodexRig(CodexFixture.file)
        let op = r.op(.mcpAdd, "new", newDef)
        let n = Tally()
        r.configure = { [unowned r] b in
            b.beforeSwap = { n.n += 1; if n.n == 1 { try? r.write("# outside\n" + r.text) } }
        }
        let report = r.apply([op]).report
        #expect(report.ok, "\(report.failures)")
        #expect(n.n == 2)
        #expect(r.text == "# outside\n" + CodexFixture.head + CodexFixture.aSpan + CodexFixture.bSpan + CodexFixture.cSpan + newText + CodexFixture.tail)
        #expect(r.check.calls.count == 1, "Codex is asked once")
        #expect(r.h.root.appendingPathComponent(".codex_one").listing.allSatisfy { !$0.hasSuffix(".tmp") })
    }

    @Test func twoRacesInARowGiveUpWithoutWriting() throws {
        let r = try CodexRig(CodexFixture.file)
        let op = r.op(.mcpAdd, "new", newDef)
        let n = Tally()
        r.configure = { [unowned r] b in
            b.beforeSwap = { n.n += 1; try? r.write("# outside \(n.n)\n" + r.text) }
        }
        let report = r.apply([op]).report
        #expect(report.failures.first?.message == CodexWords.busy)
        #expect(r.text == "# outside 2\n# outside 1\n" + CodexFixture.file)
        #expect(r.id.dir.listing.allSatisfy { !$0.hasSuffix(".tmp") })
    }

    @Test func aWriteRightAfterOursIsMentioned() throws {
        let r = try CodexRig(CodexFixture.file)
        let op = r.op(.mcpAdd, "new", newDef)
        let n = Tally()
        r.configure = { [unowned r] b in
            b.afterSwap = { n.n += 1; if n.n == 1 { try? r.write("# outside\n" + r.text) } }
        }
        let report = r.apply([op]).report
        #expect(report.ok, "\(report.failures)")
        #expect(report.results.first?.message == CodexWords.alsoChanged)
        #expect(r.text.hasPrefix("# outside\n"))
        // Without the outside write there's nothing to mention.
        let quiet = r.apply([r.op(.mcpAdd, "new2", .stdio("x"))]).report
        #expect(quiet.ok && quiet.results.first?.message == nil)
    }

    // MARK: Files Ornetic won't touch

    func refusal(_ setUp: (CodexRig) throws -> Void) throws -> String? {
        let r = try CodexRig(CodexFixture.file)
        try setUp(r)
        let before = try? Data(contentsOf: r.file)
        let report = r.apply([PlanOp(kind: .mcpAdd, identitySlug: r.id.slug, name: "new", newDef: newDef)]).report
        #expect((try? Data(contentsOf: r.file)) == before)
        #expect(r.check.calls.isEmpty)
        return report.failures.first?.message
    }

    @Test func filesThatArentSafeToChangeAreRefused() throws {
        #expect(try refusal { r in
            try FileManager.default.removeItem(at: r.file)
            symlink("missing.toml", r.file.path)
        } == CodexWords.brokenLink)
        #expect(try refusal { r in link(r.file.path, r.id.dir.appendingPathComponent("other.toml").path) } == CodexWords.manyNames)
        #expect(try refusal { r in r.configure = { $0.ownerUID = getuid() + 1 } } == CodexWords.otherOwner)
        #expect(try refusal { r in
            try FileManager.default.removeItem(at: r.file)
            try FileManager.default.createDirectory(at: r.file, withIntermediateDirectories: false)
        } == CodexWords.notAFile)
        #expect(try refusal { r in truncate(r.file.path, off_t(CodexBackend.maxBytes + 1)) } == CodexWords.tooBig)
    }

    @Test func aLinkedFileIsChangedThroughTheLink() throws {
        let r = try CodexRig(nil)
        let real = r.h.root.appendingPathComponent("dotfiles/codex.toml")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(CodexFixture.file.utf8).write(to: real)
        chmod(real.path, 0o600)
        #expect(symlink(real.path, r.file.path) == 0)
        let (plan, report) = r.apply([r.op(.mcpAdd, "new", newDef)])
        #expect(report.ok, "\(report.failures)")
        #expect(FileOps.isSymlink(r.file))
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self).contains("[mcp_servers.new]"))
        #expect(try r.undo(plan).ok)
        #expect(FileOps.isSymlink(r.file))
        #expect(try Data(contentsOf: real) == Data(CodexFixture.file.utf8))
    }

    @Test func aServerWrittenInlineIsLeftAlone() throws {
        let toml = "[mcp_servers]\ninline = { command = \"x\" }\n\n[mcp_servers.ok]\ncommand = \"ok\"\n"
        let r = try CodexRig(toml)
        let b = r.backend()
        let s = b.read().mcpServers
        #expect(CodexPlaceholder.reason(s["inline"]!) == CodexWords.unsafeForm)
        #expect(b.entryHashes()["inline"] == "unsafe")
        #expect(!b.same(s["inline"]!, .stdio("x")))
        #expect(r.apply([r.op(.mcpRemove, "inline")]).report.failures.first?.message == CodexWords.unsafeForm)
        #expect(r.apply([r.op(.mcpReplace, "inline", .stdio("y"))]).report.failures.first?.message == CodexWords.unsafeForm)
        #expect(r.text == toml)
        // The rest of the file can still change, and the inline server stays as it was.
        #expect(r.apply([r.op(.mcpAdd, "new", newDef)]).report.ok)
        #expect(r.text == toml + newText)
    }

    @Test func aServerOnlyCodexUnderstandsCanStillBeRemovedAndPutBack() throws {
        let toml = "[mcp_servers.w]\ncommand = \"w\"\ncwd = \"/tmp\"\n"
        let r = try CodexRig(toml)
        let b = r.backend()
        let w = try #require(r.servers()["w"])
        #expect(CodexPlaceholder.reason(w) == "Claude can't choose the folder this server runs in.")
        #expect(!b.same(w, .stdio("w")))
        #expect(b.same(w, w))
        let (plan, report) = r.apply([r.op(.mcpRemove, "w")])
        #expect(report.ok, "\(report.failures)")
        #expect(r.text.isEmpty)
        #expect(try r.undo(plan).ok)
        #expect(r.text == toml)
    }

    @Test func aNewFileIsCreatedPrivately() throws {
        let r = try CodexRig(nil)
        let (plan, report) = r.apply([r.op(.mcpAdd, "new", newDef)])
        #expect(report.ok, "\(report.failures)")
        #expect(r.text == String(newText.dropFirst()))
        #expect(r.mode == 0o600)
        let first = try #require(BackupStore.firstWriteBackup(r.h.env, slug: r.id.slug))
        #expect(FileOps.exists(first.appendingPathComponent("config.toml.absent")))
        #expect(try r.undo(plan).ok)
        #expect(r.text.isEmpty)
    }

    // MARK: Text details

    @Test func aFileWithoutAFinalLineEndingRoundTrips() throws {
        let toml = "model = \"gpt-5\"\n\n[mcp_servers.a]\ncommand = \"a\""
        let r = try CodexRig(toml)
        let (plan, report) = r.apply([r.op(.mcpAdd, "new", newDef)])
        #expect(report.ok, "\(report.failures)")
        #expect(r.text == toml + "\n" + newText)
        #expect(try r.undo(plan).ok)
        #expect(r.text == toml)

        let two = "[mcp_servers.a]\ncommand = \"a\"\n\n[mcp_servers.b]\ncommand = \"b\""
        let r2 = try CodexRig(two)
        let p2 = r2.apply([r2.op(.mcpRemove, "b")]).plan
        #expect(r2.text == "[mcp_servers.a]\ncommand = \"a\"\n")
        #expect(try r2.undo(p2).ok)
        #expect(r2.text == two)
    }

    @Test func windowsLineEndingsAreKept() throws {
        let crlf = CodexFixture.file.replacingOccurrences(of: "\n", with: "\r\n")
        let r = try CodexRig(crlf)
        let (plan, report) = r.apply([r.op(.mcpAdd, "new", newDef)])
        #expect(report.ok, "\(report.failures)")
        #expect(r.text == (CodexFixture.head + CodexFixture.aSpan + CodexFixture.bSpan + CodexFixture.cSpan + newText + CodexFixture.tail)
            .replacingOccurrences(of: "\n", with: "\r\n"))
        #expect(try r.undo(plan).ok)
        #expect(r.text == crlf)
        let p2 = r.apply([r.op(.mcpRemove, "b")]).plan
        #expect(try r.undo(p2).ok)
        #expect(r.text == crlf)
    }

    @Test func aDottedNameRoundTrips() throws {
        let r = try CodexRig(CodexFixture.file)
        #expect(r.apply([r.op(.mcpAdd, "a.b", newDef)]).report.ok)
        #expect(r.text.contains("\n[mcp_servers.\"a.b\"]\n"))
        #expect(r.backend().same(r.servers()["a.b"]!, newDef))
        #expect(r.backend().same(r.servers()["a"]!, .stdio("npx", args: ["-y", "@acme/a"])))
        let added = r.text
        let plan = r.apply([r.op(.mcpRemove, "a.b")]).plan
        #expect(r.text == CodexFixture.file)
        #expect(try r.undo(plan).ok)
        #expect(r.text == added)
    }

    @Test func aDefinitionCodexCantUseIsRefusedBeforeWriting() throws {
        let r = try CodexRig(CodexFixture.file)
        let sse: JSONValue = .object(["type": "sse", "url": "https://x.example.com"])
        #expect(r.apply([r.op(.mcpAdd, "s", sse)]).report.failures.first?.message == "Codex can't connect to this kind of server.")
        #expect(r.apply([r.op(.mcpAdd, "f", .http("ftp://x.example.com"))]).report.failures.first?.message
            == "Invalid server definition: the address must start with http:// or https://")
        #expect(r.text == CodexFixture.file)
        #expect(r.check.calls.isEmpty)
    }

    // MARK: Asking Codex

    @Test func codexIsAskedOnAddAndReplaceButNotRemove() throws {
        let r = try CodexRig(CodexFixture.file)
        let report = r.apply([r.op(.mcpAdd, "new", newDef), r.op(.mcpReplace, "a", .stdio("npx", args: ["-y", "@acme/a@2"])), r.op(.mcpRemove, "b")]).report
        #expect(report.ok, "\(report.failures)")
        #expect(r.check.calls.count == 2)
        #expect(String(decoding: r.check.calls[1].serverText, as: UTF8.self) == "[mcp_servers.a]\ncommand = \"npx\"\nargs = [\"-y\", \"@acme/a@2\"]\n")
    }

    @Test func whenCodexCantReadItNothingIsWritten() throws {
        let r = try CodexRig(CodexFixture.file)
        r.check.result = .failed
        #expect(r.apply([r.op(.mcpAdd, "new", newDef)]).report.failures.first?.message == CodexWords.checkFailed)
        #expect(r.apply([r.op(.mcpReplace, "a", .stdio("x"))]).report.failures.first?.message == CodexWords.checkFailed)
        #expect(r.text == CodexFixture.file)
        r.check.result = .notChecked
        #expect(r.apply([r.op(.mcpAdd, "new", newDef)]).report.ok, "no Codex to ask still writes")
    }

    @Test func aSameNameServerElsewhereIsCaught() throws {
        let other = "[mcp_servers.new]\nurl = \"https://other.example.com\"\n"
        func run(_ setUp: (CodexRig) throws -> String) throws -> (CodexRig, String?) {
            let r = try CodexRig(nil)
            try r.write(try setUp(r))
            r.check.failWhenContaining = ["other.example.com"]
            return (r, r.apply([r.op(.mcpAdd, "new", newDef)]).report.failures.first?.message)
        }
        func put(_ text: String, at u: URL) throws {
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: u)
        }

        // A trusted project.
        let (r1, m1) = try run { r in
            let proj = r.h.root.appendingPathComponent("proj")
            try put(other, at: proj.appendingPathComponent(".codex/config.toml"))
            return "[projects.\"\(proj.path)\"]\ntrust_level = \"trusted\"\n"
        }
        #expect(m1 == CodexWords.sameName("new", kind: .project))
        #expect(r1.check.calls.last?.layer == CodexOtherLayer(kind: .project, table: Data(other.utf8)))
        #expect(!r1.text.contains("[mcp_servers.new]"))

        // A project that isn't trusted is ignored.
        let (r2, m2) = try run { r in
            let proj = r.h.root.appendingPathComponent("proj")
            try put(other, at: proj.appendingPathComponent(".codex/config.toml"))
            return "[projects.\"\(proj.path)\"]\ntrust_level = \"untrusted\"\n"
        }
        #expect(m2 == nil)
        #expect(r2.check.calls.allSatisfy { $0.layer == nil })

        // A profile file next to config.toml.
        let (r3, m3) = try run { r in
            try put(other, at: r.id.dir.appendingPathComponent("work.config.toml"))
            return "model = \"gpt-5\"\n"
        }
        #expect(m3 == CodexWords.sameName("new", kind: .profile))
        #expect(r3.check.calls.last?.layer?.kind == .profile)

        // The system file.
        let (_, m4) = try run { r in
            try put(other, at: r.systemFile)
            return "model = \"gpt-5\"\n"
        }
        #expect(m4 == CodexWords.sameName("new", kind: .project))

        // A same-name server of the same kind is fine.
        let (r5, m5) = try run { r in
            try put("[mcp_servers.new]\ncommand = \"npx\"\n", at: r.systemFile)
            return ""
        }
        #expect(m5 == nil)
        #expect(r5.check.calls.count == 2)
    }

    // MARK: Backups

    @Test func eachWriteIsBackedUpFirst() throws {
        let r = try CodexRig(CodexFixture.file)
        let plan = r.apply([r.op(.mcpRemove, "b")]).plan
        let dir = r.h.env.backupsDir.appendingPathComponent(plan.id)
        #expect(dir.listing == ["codex-one.1.config.toml"])
        let copy = dir.appendingPathComponent("codex-one.1.config.toml")
        #expect(try Data(contentsOf: copy) == Data(CodexFixture.file.utf8))
        #expect(permissions(copy) == 0o600)
        #expect(permissions(dir) == 0o700)
        let first = try #require(BackupStore.firstWriteBackup(r.h.env, slug: r.id.slug))
        #expect(try Data(contentsOf: first.appendingPathComponent("config.toml")) == Data(CodexFixture.file.utf8))
        #expect(permissions(first.appendingPathComponent("config.toml")) == 0o600)
        #expect(permissions(first) == 0o700)

        // Two steps in one change: one copy before each.
        let p2 = r.apply([r.op(.mcpRemove, "a"), r.op(.mcpRemove, "c")]).plan
        #expect(r.h.env.backupsDir.appendingPathComponent(p2.id).listing == ["codex-one.1.config.toml", "codex-one.2.config.toml"])
        // The first copy is taken once.
        #expect(r.h.env.backupsDir.listing.filter { $0.hasPrefix("first-codex-one-") }.count == 1)
        #expect(BackupStore.firstWriteBackup(r.h.env, slug: r.id.slug) == first)

        // An add keeps no copy for Undo, but the file is still backed up before it's written.
        let beforeAdd = r.bytes
        let p3 = r.apply([r.op(.mcpAdd, "new", newDef)]).plan
        let addCopy = r.h.env.backupsDir.appendingPathComponent(p3.id).appendingPathComponent("codex-one.1.config.toml")
        #expect(try Data(contentsOf: addCopy) == beforeAdd)
    }

    /// Step 6 on its own: an edit that does more than asked never reaches the file.
    @Test func anEditThatDoesMoreThanAskedIsCaught() throws {
        let r = try CodexRig(CodexFixture.file)
        let b = r.backend()
        let f = try b.load()
        let file = CodexFixture.file
        let headEnd = CodexFixture.head.utf8.count
        let bStart = headEnd + CodexFixture.aSpan.utf8.count
        let cStart = bStart + CodexFixture.bSpan.utf8.count
        let cEnd = cStart + CodexFixture.cSpan.utf8.count

        func attempt(_ range: Range<Int>, _ inserted: String, data: String? = nil, target: CodexBackend.Target = .absent) -> PDError? {
            let ins = Data(inserted.utf8)
            var out = Data(file.utf8)
            out.replaceSubrange(range, with: ins)
            let edit = TOMLEdit(data: data.map { Data($0.utf8) } ?? out, replacedRange: range, inserted: ins, addedFinalNewline: false)
            do { _ = try b.verify(f, CodexBackend.Planned(edit: edit, target: target), "c"); return nil }
            catch { return error as? PDError }
        }
        let otherB = CodexFixture.bSpan.replacingOccurrences(of: "b.example.com", with: "evil.example.com")

        // What a right edit looks like: c's span removed.
        #expect(attempt(cStart..<cEnd, "") == nil)
        // b rewritten in the same stretch of bytes.
        #expect(attempt(bStart..<cEnd, otherB) == .verifyMismatch("c: another server changed"))
        // b rewritten somewhere the edit doesn't claim to touch.
        let sneaky = CodexFixture.head + CodexFixture.aSpan + otherB + CodexFixture.tail
        #expect(attempt(cStart..<cEnd, "", data: sneaky) == .verifyMismatch("c: the change touched more than one place"))
        // A setting outside [mcp_servers] changed along the way.
        let otherHead = CodexFixture.head.replacingOccurrences(of: "gpt-5", with: "gpt-4")
        #expect(attempt(0..<cEnd, otherHead + CodexFixture.aSpan + CodexFixture.bSpan) == .verifyMismatch("c: another setting changed"))
        // A server appeared.
        #expect(attempt(cStart..<cEnd, "\n[mcp_servers.d]\ncommand = \"d\"\n") == .verifyMismatch("c: another server appeared or went"))
        // Nothing wrong with the rest, but c is still there.
        #expect(attempt(cEnd..<cEnd, "# hi\n") == .verifyMismatch("c: it wouldn't read back as asked"))
        // The result isn't TOML.
        #expect(attempt(cEnd..<cEnd, "[[[\n") == .verifyMismatch("c: the result wouldn't parse"))
        #expect(r.text == file)
    }
}

extension URL {
    /// The names in a folder, sorted.
    var listing: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted() }
}
