import Foundation
import Testing
@testable import ProfileKit

@Suite struct PluginDriftTests {
    typealias CP = PluginFixture.CatalogPlugin
    static let hex12 = "abcdef123456"

    func rec(_ v: String? = nil, _ sha: String? = nil) -> PluginRecord { PluginRecord(version: v, gitCommitSha: sha) }
    func key(_ s: PluginScene, _ name: String?, _ id: String) -> PairKey { PairKey(member: s.member(name).key, plugin: .of(id)) }

    // MARK: Versions

    @Test func versionCompare() {
        #expect(PluginVersions.compare(rec("1.0.0", "AB12"), rec("2.0.0", "ab12")) == .same, "commits decide first")
        #expect(PluginVersions.compare(rec(nil, "ab12"), rec(nil, "cd34")) == .differs)
        #expect(PluginVersions.compare(rec("1.0.0"), rec("1.0.0")) == .same)
        #expect(PluginVersions.compare(rec("1.0.0"), rec("1.0.1")) == .differs)
        #expect(PluginVersions.compare(rec("1.0.0-\(Self.hex12)"), rec("1.0.0-\(Self.hex12.uppercased())")) == .same)
        #expect(PluginVersions.compare(rec("1.0.0-\(Self.hex12)"), rec("1.0.0")) == .differs)
        #expect(PluginVersions.compare(rec("beta"), rec("beta")) == .same)
        #expect(PluginVersions.compare(rec("beta"), rec("gamma")) == .unknown)
        #expect(PluginVersions.compare(rec("1.0.0"), rec(nil, "ab12")) == .unknown)
        #expect(PluginVersions.compare(rec(), rec()) == .unknown)
    }

    @Test func versionHelpers() {
        #expect(PluginVersions.plain("1.2.3") == [1, 2, 3])
        for bad in ["1.2", "1.2.3.4", "1.2.x", "1..3", "", "1234567890.0.0", "1.2.3 ", "١.٢.٣"] { #expect(PluginVersions.plain(bad) == nil, "\(bad)") }

        #expect(PluginVersions.stripHashSuffix("1.0.0-\(Self.hex12)") == "1.0.0")
        #expect(PluginVersions.stripHashSuffix("1.0.0-beta") == "1.0.0-beta")
        #expect(PluginVersions.stripHashSuffix("1.0.0-abcdef12345") == "1.0.0-abcdef12345")
        #expect(PluginVersions.stripHashSuffix("abc") == "abc")

        #expect(!PluginVersions.isPin("abcdef12345"))
        #expect(PluginVersions.isPin(Self.hex12))
        #expect(PluginVersions.isPin(String(repeating: "a", count: 64)))
        #expect(!PluginVersions.isPin(String(repeating: "a", count: 65)))
        #expect(!PluginVersions.isPin(String(repeating: "g", count: 12)))

        #expect(PluginVersions.order("1.2.0", "1.10.0") == .orderedAscending)
        #expect(PluginVersions.order("2.0.0", "1.9.9") == .orderedDescending)
        #expect(PluginVersions.order("1.0.0-\(Self.hex12)", "1.0.0") == .orderedSame)
        #expect(PluginVersions.order("beta", "1.0.0") == nil)
    }

    @Test func atTarget() {
        let v = ProofNode.Target.version("1.0.0")
        #expect(PluginVersions.isAtTarget(rec("1.0.0"), target: v, kind: .relative))
        #expect(PluginVersions.isAtTarget(rec("1.0.0-\(Self.hex12)"), target: v, kind: .relative))
        #expect(!PluginVersions.isAtTarget(rec("1.0.1"), target: v, kind: .relative))
        #expect(!PluginVersions.isAtTarget(rec(nil, PluginFixture.commitA), target: v, kind: .relative))

        let pin = ProofNode.Target.commit(Self.hex12)
        #expect(PluginVersions.isAtTarget(rec(nil, (Self.hex12 + "0000").uppercased()), target: pin, kind: .pinned))
        #expect(!PluginVersions.isAtTarget(rec(nil, Self.hex12 + "0000"), target: pin, kind: .relative), "relative commits must be equal")
        #expect(!PluginVersions.isAtTarget(rec("1.0.0"), target: pin, kind: .pinned))

        let head = ProofNode.Target.commit(PluginFixture.commitA)
        #expect(PluginVersions.isAtTarget(rec(nil, PluginFixture.commitA.uppercased()), target: head, kind: .relative))
    }

    // MARK: Headlines

    @Test func missingThenOk() throws {
        let s = try PluginScene().standard(names: [nil, "2"])
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        let d = s.pair("a@m")
        #expect(d.headline == .ok)
        #expect(d.update == .upToDate)
        #expect(d.record?.version == "1.0.0")
        #expect(d.installTarget == .version("1.0.0"))
        let e = s.pair("a@m", in: "2")
        #expect(e.headline == .missing)
        #expect(e.update == nil && e.record == nil)
        #expect(e.proof?.proof != nil)
        #expect(e.installTarget == .version("1.0.0"))
    }

    @Test func syncOffSkipsEverything() throws {
        let s = try PluginScene().standard(enabled: ["a@m": "yes"])
        var c = DriftContext()
        c.syncOff = [s.member(nil).key]
        c.cliOK = false
        let d = s.pair("a@m", c)
        #expect(d.headline == .syncOff)
        #expect(d.proof == nil)
        #expect(s.drift(c).groups[0].members[0].syncOff)
    }

    @Test func blockedOnDisk() throws {
        var s = try PluginScene().standard(enabled: ["a@m": "yes"])
        #expect(s.pair("a@m").headline == .blocked(.settingsUnreadable))
        #expect(s.drift().groups[0].plugins == [.of("a@m")], "entries that aren't true or false get a row")

        s = try PluginScene().standard()
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        try s.fx.writeText("{", to: s.fx.pluginsDir(nil).appendingPathComponent("installed_plugins.json"))
        var d = s.pair("a@m")
        #expect(d.headline == .blocked(.registryUnreadable))
        #expect(d.record == nil && d.labels.isEmpty && d.proof == nil)

        s = try PluginScene().standard()
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        d = s.pair("a@m")
        #expect(d.headline == .blocked(.duplicateRecords))
        #expect(d.record == nil)

        s = try PluginScene().standard()
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        var c = DriftContext()
        c.otherIdConflict = [key(s, nil, "a@m")]
        #expect(s.pair("a@m", c).headline == .blocked(.otherIdConflict), "even when installed")
    }

    @Test func unreadableSettingsHaveNoRowsOrExtras() throws {
        let s = try PluginScene().standard()
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        try s.fx.writeText("[]", to: s.fx.sharedSettings)
        let g = s.drift().groups[0]
        #expect(!g.settingsReadable)
        #expect(g.plugins.isEmpty)
        #expect(g.members[0].extra.isEmpty)
    }

    @Test func installedHeadlines() throws {
        let s = try PluginScene().standard()
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        let k = key(s, nil, "a@m")
        var c = DriftContext()
        c.needsSetup = [k: ["token"]]
        #expect(s.pair("a@m", c).headline == .needsSetup(["token"]))
        c.unresolved = [k]
        #expect(s.pair("a@m", c).headline == .unresolved, "unresolved comes first")
        c = DriftContext()
        c.needsSetup = [k: []]
        #expect(s.pair("a@m", c).headline == .ok)
        c = DriftContext()
        c.cliOK = false
        let d = s.pair("a@m", c)
        #expect(d.headline == .ok, "installed and current: nothing to block")
        #expect(d.update == .upToDate)
    }

    @Test func missingHeadlines() throws {
        var s = try PluginScene().standard()
        var c = DriftContext()
        c.cliOK = false
        #expect(s.pair("a@m", c).headline == .blocked(.cliTooOld))
        c = DriftContext()
        c.unresolved = [key(s, nil, "a@m")]
        #expect(s.pair("a@m", c).headline == .unresolved)

        try s.fx.install("a@\(builtInDirectoryMarketplace)", in: nil, version: "1.0.0")
        #expect(s.pair("a@m").headline == .blocked(.directoryCopyPresent))

        s = try PluginScene().standard(enabled: ["zz@m": true])
        #expect(s.pair("zz@m").headline == .blocked(.artifactUnproven))

        s = try PluginScene()
        try s.fx.addAccount(nil)
        try s.fx.addAccount("2", setUp: false)
        try s.fx.setSettings(enabled: ["a@m": true], declared: ["m": PluginFixture.declaration(PluginScene.mSource)])
        try s.fx.addMarketplace("m", source: PluginScene.mSource, plugins: [CP("a")], to: [nil, "2"])
        #expect(s.pair("a@m").headline == .missing)
        #expect(s.pair("a@m", in: "2").headline == .blocked(.folderNotSetUp))
    }

    // MARK: Update notes

    @Test func relativeVersionUpdates() throws {
        var s = try PluginScene().standard(plugins: [CP("a", version: "1.1.0")])
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        #expect(s.pair("a@m").update == .updateAvailable(target: .version("1.1.0"), proven: true))
        var c = DriftContext()
        c.cliOK = false
        let blocked = s.pair("a@m", c)
        #expect(blocked.update == .updateBlocked(.cliTooOld))
        #expect(blocked.headline == .ok)

        s = try PluginScene().standard()
        try s.fx.install("a@m", in: nil, version: "1.2.0")
        #expect(s.pair("a@m").update == .targetOlder(offered: "1.0.0", installed: "1.2.0"))

        s = try PluginScene().standard()
        try s.fx.install("a@m", in: nil, version: "1.0.0-\(Self.hex12)")
        #expect(s.pair("a@m").update == .upToDate)

        s = try PluginScene().standard(plugins: [CP("a", version: "beta")])
        try s.fx.install("a@m", in: nil, version: "1.0.0")
        #expect(s.pair("a@m").update == .updateAvailable(target: .version("beta"), proven: false))
    }

    @Test func relativeCommitUpdates() throws {
        var s = try PluginScene().standard(plugins: [CP("a", version: nil)])
        try s.fx.install("a@m", in: nil, version: nil, sha: PluginFixture.commitB)
        #expect(s.pair("a@m").update == .updateAvailable(target: .commit(PluginFixture.commitA), proven: false))

        s = try PluginScene().standard(plugins: [CP("a", version: nil)])
        try s.fx.install("a@m", in: nil, version: nil, sha: PluginFixture.commitA)
        #expect(s.pair("a@m").update == .upToDate)
    }

    @Test func pinnedUpdates() throws {
        let pinned: JSONValue = ["source": "github", "repo": "o/p", "sha": .string(PluginFixture.commitB)]
        var s = try PluginScene().standard(plugins: [CP("p", source: pinned)], enabled: ["p@m": true])
        let elsewhere = s.root.appendingPathComponent("elsewhere/p")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try s.fx.install("p@m", in: nil, version: "1.0.0", sha: PluginFixture.commitB, installPath: elsewhere.path)
        let d = s.pair("p@m")
        #expect(d.proof?.reason == .artifactUnproven, "no witness: the install folder is outside the cache")
        #expect(d.update == .upToDate, "at the pin Ornetic can see")
        #expect(d.headline == .ok)

        s = try PluginScene().standard(plugins: [CP("p", source: pinned)], enabled: ["p@m": true])
        try s.fx.install("p@m", in: nil, version: "1.0.0", sha: PluginFixture.commitA)
        #expect(s.pair("p@m").update == .updateBlocked(.artifactUnproven))

        s = try PluginScene().standard(plugins: [CP("p", source: pinned)], enabled: ["p@m": true])
        try s.fx.install("p@m", in: nil, version: "1.0.0", sha: PluginFixture.commitB)
        let w = s.pair("p@m")
        #expect(w.proof?.proof?.rootNode.kind == .pinned)
        #expect(w.update == .upToDate)
    }

    // MARK: Across members

    @Test func sameVersionDifferentCommit() throws {
        let s = try PluginScene().standard(names: [nil, "2", "3"])
        try s.fx.install("a@m", in: nil, version: "1.0.0", sha: PluginFixture.commitA)
        try s.fx.install("a@m", in: "2", version: "1.0.0", sha: PluginFixture.commitB)
        try s.fx.install("a@m", in: "3", version: "1.0.0", sha: PluginFixture.commitA.uppercased())
        #expect(s.pair("a@m").sameVersionDifferentCommit == ["Account 2"])
        #expect(Set(s.pair("a@m", in: "2").sameVersionDifferentCommit) == ["Default", "Account 3"])
        #expect(s.pair("a@m", in: "3").sameVersionDifferentCommit == ["Account 2"])
    }

    @Test func extrasAndRows() throws {
        let s = try PluginScene().standard(plugins: [CP("a"), CP("b"), CP("c"), CP("d"), CP("e")],
                                           enabled: ["a@m": true, "c@m": false, "d@m": "x"])
        for id in ["a@m", "b@m", "c@m", "d@m"] { try s.fx.install(id, in: nil, version: "1.0.0") }
        try s.fx.install("e@m", in: nil, version: "1.0.0", scope: "project", projectPath: s.root.appendingPathComponent("proj").path)
        let g = s.drift().groups[0]
        #expect(g.plugins == [.of("a@m"), .of("d@m")])
        #expect(g.members[0].extra == [.of("b@m"), .of("c@m")])

        try s.fx.writeText("{", to: s.fx.pluginsDir(nil).appendingPathComponent("installed_plugins.json"))
        #expect(s.drift().groups[0].members[0].extra.isEmpty)
    }

    @Test func projectLabelsRideAlong() throws {
        let s = try PluginScene().standard()
        try s.fx.install("a@m", in: nil, version: "1.0.0", scope: "project", projectPath: s.root.appendingPathComponent("proj").path)
        let d = s.pair("a@m")
        #expect(d.headline == .missing, "a project record isn't an install for the account")
        #expect(d.labels.map(\.text) == ["Installed only for one project"])

        try s.fx.install("a@m", in: nil, version: "1.0.0")
        let both = s.pair("a@m")
        #expect(both.record != nil)
        #expect(both.labels.isEmpty, "with a user record too, \"only\" isn't true")
    }

    @Test func marketplaceNotes() throws {
        var s = try PluginScene().standard(names: [nil, "2"])
        try s.fx.setSettings(enabled: ["a@m": true], declared: ["m": PluginFixture.declaration(PluginScene.mSource),
                                                               "n": PluginFixture.declaration(PluginFixture.github("o/n"))])
        #expect(s.drift().groups[0].marketplaceNotes == [.declaredUnused("n")])

        s = try PluginScene().standard(names: [nil, "2"])
        try s.fx.know("m", in: nil, source: PluginScene.mSource, installLocation: s.fx.clonePath("m", in: nil).path, autoUpdate: true)
        let notes = s.drift().groups[0].marketplaceNotes
        #expect(notes == [.autoUpdateMixed("m", on: ["Default"])])
        #expect(notes[0].text == "m updates automatically only in Default.")

        try s.fx.know("m", in: "2", source: PluginScene.mSource, installLocation: s.fx.clonePath("m", in: "2").path, autoUpdate: true)
        #expect(s.drift().groups[0].marketplaceNotes.isEmpty, "on everywhere")

        s = try PluginScene().standard(names: [nil, "2"])
        try s.fx.setSettings(enabled: ["a@m": true], declared: ["m": PluginFixture.declaration(PluginScene.mSource, autoUpdate: true)])
        try s.fx.know("m", in: nil, source: PluginScene.mSource, installLocation: s.fx.clonePath("m", in: nil).path, autoUpdate: true)
        #expect(s.drift().groups[0].marketplaceNotes.isEmpty, "the declaration turns it on for everyone")
    }

    // MARK: Text

    @Test func reasonsAndNotesText() throws {
        let all: [BlockReason] = [
            .marketplaceNotKnown(.declared), .marketplaceNotKnown(.undeclared(source: "o/n")), .noSource, .sourceConflict,
            .artifactUnproven, .dependencyUnproven(.of("b@m")), .dependencyOff(.of("b@m")), .directoryCopyPresent, .otherIdConflict,
            .duplicateRecords, .sharedStore, .folderChanged, .folderNotSetUp, .hiddenOnly, .registryUnreadable, .settingsUnreadable,
            .cliTooOld, .historyDamaged, .prefsUnreadable,
        ]
        #expect(Set(all.map(\.code)).count == all.count - 1, "one code per case")
        for r in all {
            #expect(!r.message(for: .of("a@m")).isEmpty)
            #expect(try JSONDecoder().decode(BlockReason.self, from: JSONEncoder().encode(r)) == r)
        }
        #expect(BlockReason.marketplaceNotKnown(.undeclared(source: "o/n")).message(for: .of("a@n")).contains("`/plugin marketplace add o/n`"))
        #expect(BlockReason.cliTooOld.message(for: .of("a@m")).contains("2.1.332"))
        #expect(BlockReason.dependencyOff(.of("b@m")).message(for: .of("a@m")) == "a needs b, which is turned off. Turn b on in Claude, or turn a off.")

        let id = PluginID.of("a@m")
        #expect(UpdateNote.updateAvailable(target: .version("1.1.0"), proven: true).text(for: id) == "Update to 1.1.0 available.")
        let commit = UpdateNote.updateAvailable(target: .commit(PluginFixture.commitA), proven: false).text(for: id)
        #expect(commit.contains(String(PluginFixture.commitA.prefix(12))) && !commit.contains(PluginFixture.commitA))
        #expect(commit.contains("can't tell which is newer"))
        #expect(UpdateNote.updateBlocked(.cliTooOld).text(for: id) == BlockReason.cliTooOld.message(for: id))
        #expect(UpdateNote.targetOlder(offered: "1.0.0", installed: "1.2.0").text(for: id).contains("offers 1.0.0, but it has 1.2.0"))
        #expect(Set([Headline.syncOff, .blocked(.noSource), .unresolved, .needsSetup([]), .missing, .ok].map(\.code)).count == 6)
    }
}
