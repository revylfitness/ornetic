import Foundation
import Testing
@testable import ProfileKit

@Suite struct PluginProofTests {
    typealias CP = PluginFixture.CatalogPlugin
    static let pinned: JSONValue = ["source": "github", "repo": "o/p", "sha": .string(PluginFixture.commitB)]

    func expectUnproven(_ r: ProofResult, _ reason: BlockReason, hint: ProofNode.Target? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        guard case .unproven(let got, let h) = r else { Issue.record("expected unproven \(reason), got \(r)", sourceLocation: sourceLocation); return }
        #expect(got == reason, sourceLocation: sourceLocation)
        #expect(h == hint, sourceLocation: sourceLocation)
    }

    // MARK: Clone revision

    @Test func cloneRevisionForms() throws {
        let s = try PluginScene()
        let dir = s.root.appendingPathComponent("clone")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func rev(_ r: PluginFixture.Revision) throws -> CloneRevision? {
            try s.fx.setRevision(r, clone: dir)
            return CloneRevision.read(clone: dir.path)
        }
        #expect(try rev(.looseRef(PluginFixture.commitA)) == CloneRevision(kind: .git, value: PluginFixture.commitA))
        #expect(try rev(.packedRef(PluginFixture.commitB)) == CloneRevision(kind: .git, value: PluginFixture.commitB))
        #expect(try rev(.detached(PluginFixture.commitA)) == CloneRevision(kind: .git, value: PluginFixture.commitA))
        #expect(try rev(.looseRef(PluginFixture.commitA.uppercased())) == CloneRevision(kind: .git, value: PluginFixture.commitA))
        let sha256 = String(repeating: "c3", count: 32)
        #expect(try rev(.detached(sha256)) == CloneRevision(kind: .git, value: sha256))
        #expect(try rev(.gcs("v-123_abc")) == CloneRevision(kind: .gcs, value: "v-123_abc"))
        #expect(try rev(.gcs("bad value")) == nil)
        #expect(try rev(.none) == nil)
        #expect(try rev(.detached("not-a-sha")) == nil)

        try s.fx.setRevision(.none, clone: dir)
        try s.fx.writeText("gitdir: /elsewhere\n", to: dir.appendingPathComponent(".git"))
        #expect(CloneRevision.read(clone: dir.path) == nil, "a .git file isn't followed")

        try FileManager.default.removeItem(at: dir.appendingPathComponent(".git"))
        try s.fx.writeText("ref: refs/heads/../../evil\n", to: dir.appendingPathComponent(".git/HEAD"))
        #expect(CloneRevision.read(clone: dir.path) == nil)
        try s.fx.writeText("ref: refs/heads/gone\n", to: dir.appendingPathComponent(".git/HEAD"))
        #expect(CloneRevision.read(clone: dir.path) == nil, "a ref that's in neither place")
    }

    // MARK: Fingerprints

    @Test func fingerprintTracksContentModeAndNames() throws {
        let s = try PluginScene()
        let clone = s.root.appendingPathComponent("c")
        let dir = clone.appendingPathComponent("p")
        try s.fx.writeText("one", to: dir.appendingPathComponent("a.md"))
        try s.fx.writeText("two", to: dir.appendingPathComponent("sub/b.md"))
        func fp() throws -> String { try PluginFingerprint.compute(dir: dir.path, clone: clone.path, cache: FileDigestCache()) }
        let base = try fp()
        #expect(base.count == 64)
        #expect(try fp() == base)

        try s.fx.writeText("ignored", to: dir.appendingPathComponent(".git/config"))
        #expect(try fp() == base, ".git is left out")

        let copy = s.root.appendingPathComponent("c2/p")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: dir, to: copy)
        #expect(try PluginFingerprint.compute(dir: copy.path, clone: copy.deletingLastPathComponent().path) == base, "same files elsewhere, same fingerprint")

        try s.fx.writeText("ONE", to: dir.appendingPathComponent("a.md"))
        let changed = try fp()
        #expect(changed != base)
        try s.fx.writeText("one", to: dir.appendingPathComponent("a.md"))
        #expect(try fp() == base)

        chmod(dir.appendingPathComponent("a.md").path, 0o755)
        #expect(try fp() != base, "mode counts")
        chmod(dir.appendingPathComponent("a.md").path, 0o644)

        try FileManager.default.moveItem(at: dir.appendingPathComponent("a.md"), to: dir.appendingPathComponent("z.md"))
        #expect(try fp() != base, "names count")
    }

    @Test func fingerprintLinksAndLimits() throws {
        let s = try PluginScene()
        let clone = s.root.appendingPathComponent("c")
        let dir = clone.appendingPathComponent("p")
        try s.fx.writeText("0123456789", to: dir.appendingPathComponent("a.md"))
        try s.fx.writeText("shared", to: clone.appendingPathComponent("shared.md"))
        try s.fx.writeText("outside", to: s.root.appendingPathComponent("outside.md"))
        func fp(maxFiles: Int = PluginFingerprint.maxFiles, maxBytes: Int64 = PluginFingerprint.maxBytes) throws -> String {
            try PluginFingerprint.compute(dir: dir.path, clone: clone.path, cache: FileDigestCache(), maxFiles: maxFiles, maxBytes: maxBytes)
        }
        let fm = FileManager.default
        try fm.createSymbolicLink(at: dir.appendingPathComponent("in.md"), withDestinationURL: clone.appendingPathComponent("shared.md"))
        _ = try fp()

        #expect(throws: PluginFingerprint.Failure.tooLarge) { try fp(maxFiles: 1) }
        #expect(throws: PluginFingerprint.Failure.tooLarge) { try fp(maxBytes: 12) }
        _ = try fp(maxFiles: 2, maxBytes: 16)

        try fm.createSymbolicLink(at: dir.appendingPathComponent("loop"), withDestinationURL: dir)
        #expect(throws: PluginFingerprint.Failure.loop) { try fp() }
        try fm.removeItem(at: dir.appendingPathComponent("loop"))

        try fm.createSymbolicLink(at: dir.appendingPathComponent("out.md"), withDestinationURL: s.root.appendingPathComponent("outside.md"))
        #expect(throws: PluginFingerprint.Failure.leavesClone) { try fp() }
        try fm.removeItem(at: dir.appendingPathComponent("out.md"))

        try fm.createSymbolicLink(at: dir.appendingPathComponent("dangling"), withDestinationURL: clone.appendingPathComponent("none"))
        #expect(throws: PluginFingerprint.Failure.unreadable) { try fp() }
        try fm.removeItem(at: dir.appendingPathComponent("dangling"))

        #expect(mkfifo(dir.appendingPathComponent("fifo").path, 0o644) == 0)
        #expect(throws: PluginFingerprint.Failure.unreadable) { try fp() }
    }

    // MARK: Relative sources

    @Test func relativeWithVersion() throws {
        let s = try PluginScene().standard()
        guard case .proven(let p) = s.resolve("a@m") else { Issue.record("expected proven"); return }
        let n = p.rootNode
        #expect(p.root == .of("a@m") && p.nodes.count == 1)
        #expect(n.kind == .relative)
        #expect(n.target == .version("1.0.0"))
        #expect(n.fingerprint?.count == 64)
        #expect(n.cloneRevision == CloneRevision(kind: .git, value: PluginFixture.commitA))
        #expect(n.sourceDisplay == "o/m → plugins/a")
        #expect(n.state == ProofNode.State(listed: .on, installed: nil))
        #expect(n.deps.isEmpty)
        #expect(p.absent.isEmpty && p.newDependencies.isEmpty)
        #expect(s.real(s.fx.clonePath("m", in: nil)).hasPrefix(s.root.path))
    }

    @Test func relativeVersionComesFromManifestOnly() throws {
        let s = try PluginScene().standard(plugins: [CP("a", version: "2.0.0", catalogVersion: "1.0.0")])
        #expect(s.resolve("a@m").proof?.rootNode.target == .version("2.0.0"))
        try s.fx.addMarketplace("m", source: PluginScene.mSource, plugins: [CP("a", version: nil, catalogVersion: "1.0.0")], to: [nil])
        #expect(s.resolve("a@m").proof?.rootNode.target == .commit(PluginFixture.commitA), "no manifest version: the clone's commit")
        try s.fx.addMarketplace("m", source: PluginScene.mSource, plugins: [CP("a", writeManifest: false)], to: [nil])
        #expect(s.resolve("a@m").proof?.rootNode.target == .commit(PluginFixture.commitA), "no manifest at all")
        try s.fx.setRevision(.gcs("v1"), clone: s.fx.clonePath("m", in: nil))
        expectUnproven(s.resolve("a@m"), .artifactUnproven)
        try s.fx.setRevision(.none, clone: s.fx.clonePath("m", in: nil))
        expectUnproven(s.resolve("a@m"), .artifactUnproven)
    }

    @Test func relativeManifestProblems() throws {
        let s = try PluginScene().standard()
        let manifest = s.pluginDir("a").appendingPathComponent(".claude-plugin/plugin.json")
        try s.fx.writeText("{", to: manifest)
        expectUnproven(s.resolve("a@m"), .artifactUnproven)
        try s.fx.write(["name": "a", "version": 1], to: manifest)
        expectUnproven(s.resolve("a@m"), .artifactUnproven)
        try s.fx.write(["name": "a", "version": ""], to: manifest)
        #expect(s.resolve("a@m").proof?.rootNode.target == .commit(PluginFixture.commitA), "an empty version counts as none")
    }

    @Test func relativeSourceMustStayInsideClone() throws {
        let s = try PluginScene().standard(plugins: [CP("up", source: "../"), CP("abs", source: "/tmp"), CP("url", source: "https://x.example/p"),
                                                     CP("gone", source: "./plugins/gone"), CP("alias", source: "./alias"), CP("a")],
                                           enabled: ["a@m": true])
        try FileManager.default.createSymbolicLink(at: s.fx.clonePath("m", in: nil).appendingPathComponent("alias"),
                                                   withDestinationURL: s.pluginDir("a"))
        for name in ["up", "abs", "url", "gone"] { expectUnproven(s.resolve("\(name)@m"), .artifactUnproven) }
        guard let alias = s.resolve("alias@m").proof?.rootNode, let a = s.resolve("a@m").proof?.rootNode else {
            Issue.record("expected proofs"); return
        }
        #expect(alias.fingerprint == a.fingerprint)
        #expect(alias.sourceDisplay == "o/m → plugins/a", "the resolved path is shown")
    }

    @Test func relativeLinksInsidePluginFolder() throws {
        let s = try PluginScene().standard()
        let clone = s.fx.clonePath("m", in: nil)
        try s.fx.writeText("shared", to: clone.appendingPathComponent("shared.md"))
        try FileManager.default.createSymbolicLink(at: s.pluginDir("a").appendingPathComponent("in.md"), withDestinationURL: clone.appendingPathComponent("shared.md"))
        #expect(s.resolve("a@m").proof != nil)
        try s.fx.writeText("secret", to: s.root.appendingPathComponent("outside.md"))
        try FileManager.default.createSymbolicLink(at: s.pluginDir("a").appendingPathComponent("out.md"), withDestinationURL: s.root.appendingPathComponent("outside.md"))
        expectUnproven(s.resolve("a@m"), .artifactUnproven)
    }

    @Test func pluginRootMustBeTheCloneRoot() throws {
        let s = try PluginScene()
        try s.standard()
        for root in [".", "./"] {
            try s.fx.addMarketplace("m", source: PluginScene.mSource, plugins: [CP("a")], to: [nil], pluginRoot: root)
            #expect(s.resolve("a@m").proof != nil)
        }
        try s.fx.addMarketplace("m", source: PluginScene.mSource, plugins: [CP("a")], to: [nil], pluginRoot: "./plugins")
        expectUnproven(s.resolve("a@m"), .artifactUnproven)
    }

    @Test func catalogProblems() throws {
        let s = try PluginScene().standard(plugins: [CP("a"), CP("a", version: "2.0.0")])
        expectUnproven(s.resolve("a@m"), .artifactUnproven, hint: nil)
        expectUnproven(s.resolve("missing@m"), .artifactUnproven)
        try s.fx.writeText("{", to: s.fx.clonePath("m", in: nil).appendingPathComponent(".claude-plugin/marketplace.json"))
        expectUnproven(s.resolve("a@m"), .artifactUnproven)
    }

    @Test func sameFilesInTwoClonesProveTheSame() throws {
        let s = try PluginScene().standard(names: [nil, "2"])
        guard let x = s.resolve("a@m").proof?.rootNode, let y = s.resolve("a@m", in: "2").proof?.rootNode else {
            Issue.record("expected proofs"); return
        }
        #expect(x.sameIdentity(y))
        #expect(x.sourceDigest == y.sourceDigest && x.fingerprint == y.fingerprint)
        try s.fx.writeText("changed", to: s.pluginDir("a", in: "2").appendingPathComponent("skills/a/SKILL.md"))
        #expect(s.resolve("a@m", in: "2").proof?.rootNode.fingerprint != x.fingerprint)
    }

    // MARK: Pinned sources

    func pinnedScene(witness: Bool = true, manifest: JSONValue? = ["name": "p", "dependencies": ["a"]]) throws -> PluginScene {
        let s = try PluginScene().standard(names: [nil, "2"], plugins: [CP("a"), CP("p", source: Self.pinned)], enabled: ["p@m": true])
        if witness { try s.fx.install("p@m", in: "2", version: "1.0.0", sha: PluginFixture.commitB, manifest: manifest) }
        return s
    }

    @Test func pinnedWithWitness() throws {
        let s = try pinnedScene()
        guard case .proven(let p) = s.resolve("p@m") else { Issue.record("expected proven"); return }
        let n = p.rootNode
        #expect(n.kind == .pinned)
        #expect(n.target == .commit(PluginFixture.commitB))
        #expect(n.target.description == String(PluginFixture.commitB.prefix(12)))
        #expect(n.fingerprint == nil)
        #expect(n.sourceDisplay == "o/p")
        #expect(n.sourceDigest == Hashing.sha256Hex(Self.pinned.canonicalString))
        #expect(n.deps == [.of("a@m")])
        #expect(p.nodes.map(\.id) == [.of("a@m"), .of("p@m")])
        #expect(p.absent == [.of("a@m")])
        #expect(p.newDependencies == [.of("a@m")])
        #expect(n.state.installed == nil)
        #expect(s.resolve("p@m", in: "2").proof?.rootNode.state.installed == ProofNode.Installed(version: "1.0.0", commit: PluginFixture.commitB))
    }

    @Test func pinnedWithoutWitnessHasHint() throws {
        let s = try pinnedScene(witness: false)
        expectUnproven(s.resolve("p@m"), .artifactUnproven, hint: .commit(PluginFixture.commitB))
    }

    @Test func pinnedWitnessWithoutManifestHasNoDependencies() throws {
        let s = try pinnedScene(manifest: nil)
        #expect(s.resolve("p@m").proof?.nodes.map(\.id) == [.of("p@m")])
    }

    @Test func pinnedWitnessRules() throws {
        // Malformed manifest: not a witness.
        var s = try pinnedScene(manifest: ["name": "p", "dependencies": "a"])
        expectUnproven(s.resolve("p@m"), .artifactUnproven, hint: .commit(PluginFixture.commitB))

        // Record at another commit.
        s = try pinnedScene(witness: false)
        try s.fx.install("p@m", in: "2", version: "1.0.0", sha: PluginFixture.commitA)
        expectUnproven(s.resolve("p@m"), .artifactUnproven, hint: .commit(PluginFixture.commitB))

        // Install folder outside the member's own cache.
        s = try pinnedScene(witness: false)
        let elsewhere = s.root.appendingPathComponent("elsewhere/p")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try s.fx.install("p@m", in: "2", version: "1.0.0", sha: PluginFixture.commitB, installPath: elsewhere.path)
        expectUnproven(s.resolve("p@m"), .artifactUnproven, hint: .commit(PluginFixture.commitB))

        // The witness's catalog entry differs.
        s = try pinnedScene()
        var other = Self.pinned.objectValue!
        other["path"] = "sub"
        try s.fx.writeClone(at: s.fx.clonePath("m", in: "2"), marketplace: "m", plugins: [CP("a"), CP("p", source: .object(other))])
        expectUnproven(s.resolve("p@m"), .artifactUnproven, hint: .commit(PluginFixture.commitB))

        // Two user records: not a witness.
        s = try pinnedScene()
        try s.fx.install("p@m", in: "2", version: "1.0.0", sha: PluginFixture.commitB)
        expectUnproven(s.resolve("p@m"), .artifactUnproven, hint: .commit(PluginFixture.commitB))
    }

    @Test func pinnedMemberCanBeItsOwnWitness() throws {
        let s = try pinnedScene(witness: false)
        try s.fx.install("p@m", in: nil, version: "1.0.0", sha: PluginFixture.commitB.uppercased(), manifest: ["name": "p"])
        #expect(s.resolve("p@m").proof?.rootNode.state.installed?.commit == PluginFixture.commitB.uppercased())
    }

    @Test func shortPinAndUnpinnableSources() throws {
        let short: JSONValue = ["source": "github", "repo": "o/p", "sha": "abcdef12345"]
        let s = try PluginScene().standard(plugins: [
            CP("short", source: short),
            CP("floating", source: ["source": "github", "repo": "o/f"]),
            CP("cmd", source: ["source": "npm", "package": "x"]),
            CP("dir", source: ["source": "directory", "path": "/opt/x"]),
            CP("odd", source: 7),
        ], enabled: [:])
        for name in ["short", "floating", "cmd", "dir", "odd"] { expectUnproven(s.resolve("\(name)@m"), .artifactUnproven, hint: nil) }
        expectUnproven(s.resolve("x@\(builtInDirectoryMarketplace)"), .artifactUnproven, hint: nil)
    }

    // MARK: Dependencies

    @Test func parseDependencyForms() {
        #expect(PluginProof.parseDependencies(nil, marketplace: "m") == [])
        #expect(PluginProof.parseDependencies(["b", "x@n"], marketplace: "m") == [.of("b@m"), .of("x@n")])
        #expect(PluginProof.parseDependencies("b", marketplace: "m") == nil)
        #expect(PluginProof.parseDependencies([["name": "b"]], marketplace: "m") == nil)
        #expect(PluginProof.parseDependencies(["a@b@c"], marketplace: "m") == nil)
        #expect(PluginProof.parseDependencies([""], marketplace: "m") == nil)
        #expect(PluginProof.parseDependencies(["-x"], marketplace: "m") == nil)
        #expect(PluginProof.parseDependencies(["b@"], marketplace: "m") == nil)
    }

    @Test func closureFromCatalogManifestAndBoth() throws {
        var s = try PluginScene().standard(plugins: [CP("a", catalogDependencies: ["b"]), CP("b")])
        #expect(s.resolve("a@m").proof?.nodes.map(\.id) == [.of("a@m"), .of("b@m")])

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b"]), CP("b")])
        #expect(s.resolve("a@m").proof?.rootNode.deps == [.of("b@m")])

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["c"], catalogDependencies: ["b"]), CP("b"), CP("c")])
        let p = s.resolve("a@m").proof
        #expect(p?.rootNode.deps == [.of("b@m"), .of("c@m")])
        #expect(p?.absent == [.of("b@m"), .of("c@m")])
    }

    @Test func closureTransitiveCyclicAndCrossMarketplace() throws {
        var s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b"]), CP("b", dependencies: ["c"]), CP("c")])
        #expect(s.resolve("a@m").proof?.nodes.map(\.id) == [.of("a@m"), .of("b@m"), .of("c@m")])

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b"]), CP("b", dependencies: ["a"])], enabled: ["a@m": true, "b@m": true])
        let cyc = s.resolve("a@m").proof
        #expect(cyc?.nodes.map(\.id) == [.of("a@m"), .of("b@m")])
        #expect(cyc?.absent == [], "b is listed")

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["x@n"])])
        try s.fx.addMarketplace("n", source: PluginFixture.github("o/n"), plugins: [CP("x")], to: [nil])
        let cross = s.resolve("a@m").proof
        #expect(cross?.nodes.map(\.id) == [.of("a@m"), .of("x@n")])
        #expect(cross?.node(.of("x@n"))?.sourceDisplay == "o/n → plugins/x")
    }

    @Test func closureFailures() throws {
        var s = try PluginScene().standard(plugins: [CP("a", dependencies: ["a@b@c"])])
        expectUnproven(s.resolve("a@m"), .artifactUnproven)

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["zz"])])
        expectUnproven(s.resolve("a@m"), .dependencyUnproven(.of("zz@m")))

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b"]), CP("b", dependencies: ["c"]), CP("c")],
                                       enabled: ["a@m": true, "c@m": false])
        expectUnproven(s.resolve("a@m"), .dependencyOff(.of("c@m")))

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b", "zz"]), CP("b")], enabled: ["a@m": true, "b@m": false])
        expectUnproven(s.resolve("a@m"), .dependencyOff(.of("b@m")), hint: nil)

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b"]), CP("b")], enabled: ["a@m": true, "b@m": "yes"])
        expectUnproven(s.resolve("a@m"), .settingsUnreadable)

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b"]), CP("b")])
        try s.fx.install("b@m", in: nil, version: "1.0.0")
        try s.fx.install("b@m", in: nil, version: "1.0.0")
        expectUnproven(s.resolve("a@m"), .duplicateRecords)

        s = try PluginScene().standard(plugins: [CP("a", dependencies: ["x@n"])])
        expectUnproven(s.resolve("a@m"), .dependencyUnproven(.of("x@n")), hint: nil)
    }

    @Test func rootTurnedOffStillResolves() throws {
        let s = try PluginScene().standard(enabled: ["a@m": false])
        #expect(s.resolve("a@m").proof?.rootNode.state.listed == .off)
    }

    // MARK: Recheck

    @Test func recheckAcceptsOnlyRecordedEffects() throws {
        let s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b"]), CP("b")])
        guard let reviewed = s.resolve("a@m").proof else { Issue.record("expected proof"); return }
        #expect(PluginProof.recheck(reviewed: reviewed, current: reviewed, prior: PriorEffects()))

        // b turned on by an earlier step.
        try s.fx.setSettings(enabled: ["a@m": true, "b@m": true], declared: ["m": PluginFixture.declaration(PluginScene.mSource)])
        var current = s.resolve("a@m").proof!
        #expect(!PluginProof.recheck(reviewed: reviewed, current: current, prior: PriorEffects()))
        #expect(PluginProof.recheck(reviewed: reviewed, current: current, prior: PriorEffects(listOn: [.of("b@m")])))

        // b installed at the target by an earlier step.
        try s.fx.install("b@m", in: nil, version: "1.0.0")
        current = s.resolve("a@m").proof!
        let both = PriorEffects(listOn: [.of("b@m")], installed: [.of("b@m")])
        #expect(PluginProof.recheck(reviewed: reviewed, current: current, prior: both))
        #expect(!PluginProof.recheck(reviewed: reviewed, current: current, prior: PriorEffects(listOn: [.of("b@m")])))

        // Installed, but not at the target.
        try s.fx.uninstall("b@m", in: nil)
        try s.fx.install("b@m", in: nil, version: "0.9.0")
        current = s.resolve("a@m").proof!
        #expect(!PluginProof.recheck(reviewed: reviewed, current: current, prior: both))
    }

    @Test func recheckRejectsChangedArtifacts() throws {
        let s = try PluginScene().standard(plugins: [CP("a", dependencies: ["b"]), CP("b")])
        let reviewed = s.resolve("a@m").proof!
        try s.fx.writeText("changed", to: s.pluginDir("b").appendingPathComponent("skills/b/SKILL.md"))
        #expect(!PluginProof.recheck(reviewed: reviewed, current: s.resolve("a@m").proof!, prior: PriorEffects()))

        try s.fx.addMarketplace("m", source: PluginScene.mSource, plugins: [CP("a", dependencies: ["b"]), CP("b")], to: [nil],
                                revision: .looseRef(PluginFixture.commitB))
        #expect(!PluginProof.recheck(reviewed: reviewed, current: s.resolve("a@m").proof!, prior: PriorEffects()), "clone moved")

        try s.fx.addMarketplace("m", source: PluginScene.mSource, plugins: [CP("a", dependencies: ["b", "c"]), CP("b"), CP("c")], to: [nil])
        #expect(!PluginProof.recheck(reviewed: reviewed, current: s.resolve("a@m").proof!, prior: PriorEffects()), "more dependencies")

        try s.fx.addMarketplace("m", source: PluginScene.mSource, plugins: [CP("a", dependencies: ["b"]), CP("b")], to: [nil])
        let again = s.resolve("a@m").proof!
        #expect(PluginProof.recheck(reviewed: reviewed, current: again, prior: PriorEffects()), "back to the same files")
        #expect(!PluginProof.recheck(reviewed: reviewed, current: s.resolve("b@m").proof!, prior: PriorEffects()))
    }

    @Test func targetCoding() throws {
        for t in [ProofNode.Target.version("1.2.3"), .commit(PluginFixture.commitA)] {
            let data = try JSONEncoder().encode(t)
            #expect(try JSONDecoder().decode(ProofNode.Target.self, from: data) == t)
        }
        let p = try PluginScene().standard().resolve("a@m").proof!
        let back = try JSONDecoder().decode(Proof.self, from: JSONEncoder().encode(p))
        #expect(back == p)
    }
}
