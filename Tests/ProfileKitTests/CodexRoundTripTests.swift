import Darwin
import Foundation
import Testing
@testable import ProfileKit

/// `pdctl codex-roundtrip`: add → remove → Undo → Undo of a turned-off `pd-check`, through the executor,
/// in a made-up home. The file must come back byte for byte and the output must never hold its text.
@Suite struct CodexRoundTripTests {
    static let toml = """
    model = "gpt-5"

    [mcp_servers.alpha]
    command = "npx"
    args = ["-y", "alpha-mcp"]

    [mcp_servers.alpha.env]
    ALPHA_TOKEN = "not issued (SECRET123)"

    [projects."/tmp/x"]
    trust_level = "trusted"

    """

    final class Lines: @unchecked Sendable {
        var all: [String] = []
        var text: String { all.joined(separator: "\n") }
    }

    struct Rig {
        let h: TestHome
        let check = RecordingCodexCheck()
        let lines = Lines()
        var home: URL { h.root.appendingPathComponent(".codex") }
        var file: URL { home.appendingPathComponent("config.toml") }
        var bytes: Data { (try? Data(contentsOf: file)) ?? Data() }
        var mode: Int { permissions(file) }

        init(_ text: String?, mode: mode_t = 0o600) throws {
            h = try TestHome()
            try FileManager.default.createDirectory(at: h.root.appendingPathComponent(".codex"), withIntermediateDirectories: true)
            if let text {
                let f = h.root.appendingPathComponent(".codex/config.toml")
                try Data(text.utf8).write(to: f)
                chmod(f.path, mode)
            }
        }

        func trip(_ configure: @escaping (CodexBackend, Int) -> Void = { _, _ in },
                  beforeStep: @escaping (Int) -> Void = { _ in }) -> Int32 {
            let lines = self.lines
            var t = CodexRoundTrip(env: h.env, runner: FakeClaude(home: h.root), check: check, out: { lines.all.append($0) })
            t.configure = configure
            t.beforeStep = beforeStep
            return t.run(home: home)
        }

        /// Another app's edit outside every server (a comment at the top): a new file renamed over it, keeping its mode.
        func otherAppWrites() {
            let tmp = home.appendingPathComponent(".other-\(UUID().uuidString.prefix(6))")
            var d = Data("# another app\n".utf8)
            d.append(bytes)
            try? d.write(to: tmp)
            chmod(tmp.path, mode_t(mode))
            rename(tmp.path, file.path)
        }

        func plans() -> [ChangePlan] { ChangePlan.all(h.env).sorted { ($0.appliedMillis ?? 0) < ($1.appliedMillis ?? 0) } }
    }

    static let shapes: [(String, mode_t)] = [
        (toml, 0o600),
        (String(toml.dropLast()), 0o644),                                   // no final line ending
        (toml.replacingOccurrences(of: "\n", with: "\r\n"), 0o600),         // CRLF
    ]

    @Test(arguments: 0..<3)
    func comesBackByteForByteWithFourStepsInHistory(_ shape: Int) throws {
        let (text, mode) = Self.shapes[shape]
        let r = try Rig(text, mode: mode)
        let before = r.bytes
        #expect(r.trip() == 0)
        #expect(r.bytes == before)
        #expect(r.mode == Int(mode))
        #expect(r.lines.all.last == "Same bytes and mode as before.")

        let plans = r.plans()
        #expect(plans.map(\.title) == ["Add pd-check (check)", "Remove pd-check (check)",
                                       "Undo “Remove pd-check (check)”", "Undo “Add pd-check (check)”"])
        #expect(plans.allSatisfy { $0.status == .applied })
        #expect(plans[2].undoes == plans[1].id && plans[3].undoes == plans[0].id)
        // The account as the app knows it.
        #expect(plans.allSatisfy { $0.identitySlugs == ["codex"] })
        // Codex was asked about the add and the put-back, never the removes; the server went in turned off.
        #expect(r.check.calls.count == 2)
        let asked = String(decoding: try #require(r.check.calls.first).serverText, as: UTF8.self)
        #expect(asked.contains("enabled = false") && asked.contains("/usr/bin/true"))
        // Only fingerprints and modes: none of the file's text.
        let sha = Hashing.sha256Hex(before)
        #expect(r.lines.text.contains("sha256 \(sha)  mode \(String(format: "%04o", Int(mode)))"))
        for word in ["SECRET123", "ALPHA_TOKEN", "alpha", "npx", "gpt-5", "trust_level", "/tmp/x", "/usr/bin/true"] {
            #expect(!r.lines.text.contains(word), "output names \(word)")
        }
    }

    /// Through `pdctl`: `--support` puts the steps, backups and History in that folder, not Ornetic's own,
    /// and its value isn't taken for the Codex folder.
    @Test func pdctlKeepsEverythingInTheSupportFolder() throws {
        let r = try Rig(Self.toml)
        let before = r.bytes
        let support = r.h.root.appendingPathComponent("check-support")
        let lines = r.lines
        let ctl = PDCtl(env: r.h.env, runner: FakeClaude(home: r.h.root), store: MemorySecretStore(),
                        out: { lines.all.append($0) }, err: { lines.all.append($0) })
        #expect(ctl.run(["codex-roundtrip", "--support", support.path, r.home.path]) == 0)
        #expect(r.bytes == before)
        var there = r.h.env
        there.appSupport = support
        #expect(ChangePlan.all(there).count == 4)
        #expect(ChangePlan.all(r.h.env).isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: r.h.env.backupsDir.path)) ?? []).isEmpty)
        #expect(!((try? FileManager.default.contentsOfDirectory(atPath: there.backupsDir.path)) ?? []).isEmpty)
        #expect(ctl.run(["codex-roundtrip"]) == 2)
        #expect(!PDCtl.usage.contains("codex-roundtrip"))
    }

    @Test func aTakenNameIsRefusedAndNothingChanges() throws {
        let r = try Rig(Self.toml + "\n[mcp_servers.pd-check]\ncommand = \"x\"\n")
        let before = r.bytes
        #expect(r.trip() == 1)
        #expect(r.bytes == before)
        #expect(r.lines.text.contains("pd-check is already in config.toml. Nothing changed."))
        #expect(r.plans().isEmpty)
        #expect(r.check.calls.isEmpty)
    }

    @Test func noSettingsFileIsRefused() throws {
        let r = try Rig(nil)
        #expect(r.trip() == 2)
        #expect(!FileManager.default.fileExists(atPath: r.file.path))
        #expect(r.plans().isEmpty)
    }

    @Test func codexRefusingTheServerStopsBeforeAnyWrite() throws {
        let r = try Rig(Self.toml)
        r.check.result = .failed
        let before = r.bytes
        #expect(r.trip() == 1)
        #expect(r.bytes == before)
        #expect(r.lines.text.contains("1. Added pd-check, turned off: stopped. \(CodexWords.checkFailed)"))
    }

    @Test func anotherWriteAfterTheSwapStops() throws {
        let r = try Rig(Self.toml)
        let once = Tally()
        #expect(r.trip { b, step in
            if step == 1 { b.afterSwap = { if once.n == 0 { once.n = 1; r.otherAppWrites() } } }
        } == 1)
        #expect(r.lines.text.contains("1. Added pd-check, turned off, but another app wrote config.toml during this step. Stopped."))
        #expect(r.lines.text.contains("pd-check is still in config.toml, turned off."))
        #expect(r.plans().count == 1)
    }

    @Test func anotherWriteBeforeTheSwapStopsEvenThoughTheRetryWorked() throws {
        let r = try Rig(Self.toml)
        let once = Tally()
        #expect(r.trip { b, step in
            if step == 2 { b.beforeSwap = { if once.n == 0 { once.n = 1; r.otherAppWrites() } } }
        } == 1)
        #expect(r.lines.text.contains("2. Removed pd-check, but another app wrote config.toml during this step. Stopped."))
        #expect(r.plans().count == 2)
    }

    @Test func aWriteBetweenStepsStops() throws {
        let r = try Rig(Self.toml)
        #expect(r.trip(beforeStep: { if $0 == 3 { r.otherAppWrites() } }) == 1)
        #expect(r.lines.text.contains("3. Another app changed config.toml before this step. Stopped."))
        #expect(r.plans().count == 2)
    }

    @Test func aWriteThatSlipsInIsCaughtByTheEndComparison() throws {
        let r = try Rig(Self.toml)
        let once = Tally()
        // As step 2's backend is made, after the start check and before the step reads the file.
        #expect(r.trip { _, step in if step == 2 && once.n == 0 { once.n = 1; r.otherAppWrites() } } == 1)
        #expect(r.lines.all.last == "config.toml isn't the same as before.")
    }
}
