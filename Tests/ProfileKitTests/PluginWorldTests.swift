import Foundation
import Testing
@testable import ProfileKit

@Suite struct PluginWorldTests {
    // MARK: Store files

    @Test func registryStates() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        let dir = s.fx.pluginsDir(nil)
        let file = dir.appendingPathComponent("installed_plugins.json")
        func state() -> PluginFileState { PluginStore.read(pluginsDir: dir.path, home: s.root).registry }

        #expect(state() == .absent)
        #expect(PluginStore.read(pluginsDir: nil, home: s.root).registry == .absent)
        try s.fx.writeText("not json", to: file)
        #expect(state() == .malformed)
        try s.fx.writeText("[]", to: file)
        #expect(state() == .malformed)
        try s.fx.write(["plugins": [:]], to: file)
        #expect(state() == .malformed)
        try s.fx.write(["version": 1, "plugins": [:]], to: file)
        #expect(state() == .unsupportedVersion)
        try s.fx.write(["version": "2", "plugins": [:]], to: file)
        #expect(state() == .unsupportedVersion)
        try s.fx.write(["version": 2, "plugins": ["a@m": [["version": "1.0.0"]]]], to: file)
        #expect(state() == .malformed, "an entry without a scope")
        try s.fx.write(["version": 2, "plugins": ["a@m": ["scope": "user"]]], to: file)
        #expect(state() == .malformed, "a list that isn't an array")
        try s.fx.write(["version": 2, "plugins": [:]], to: file)
        #expect(state() == .ok)

        chmod(file.path, 0)
        defer { chmod(file.path, 0o644) }
        guard case .unreadable(let why) = state() else { Issue.record("expected unreadable"); return }
        #expect(why.contains("installed_plugins.json"))
        #expect(!PluginFileState.unreadable(why).isKnown)
    }

    @Test func knownMarketplacesStates() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        let dir = s.fx.pluginsDir(nil)
        let file = dir.appendingPathComponent("known_marketplaces.json")
        func read() -> PluginStoreSnapshot { PluginStore.read(pluginsDir: dir.path, home: s.root) }

        #expect(read().marketplacesState == .absent)
        try s.fx.write(["m": "nope"], to: file)
        #expect(read().marketplacesState == .malformed)

        let clone = s.fx.clonePath("m", in: nil)
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
        try s.fx.know("m", in: nil, source: PluginFixture.github("o/m"), installLocation: clone.path, autoUpdate: true)
        try s.fx.know("gone", in: nil, source: PluginFixture.github("o/gone"), installLocation: s.root.appendingPathComponent("missing").path)
        try s.fx.writeText("x", to: s.root.appendingPathComponent("afile"))
        try s.fx.know("file", in: nil, source: PluginFixture.github("o/file"), installLocation: s.root.appendingPathComponent("afile").path)
        let snap = read()
        #expect(snap.marketplacesState == .ok)
        #expect(snap.marketplaces["m"]?.clonePath == s.real(clone))
        #expect(snap.marketplaces["m"]?.autoUpdate == true)
        #expect(snap.marketplaces["m"]?.source?.kind == "github")
        #expect(snap.marketplaces["gone"]?.clonePath == nil)
        #expect(snap.marketplaces["file"]?.clonePath == nil, "a clone path must be a folder")
        #expect(snap.marketplaces["gone"]?.autoUpdate == false)
    }

    @Test func userRecordsDuplicatesAndProjectLabels() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        try s.fx.install("a@m", in: nil, version: "1.0.0", sha: PluginFixture.commitA)
        try s.fx.install("d@m", in: nil, version: "1.0.0")
        try s.fx.install("d@m", in: nil, version: "1.1.0")
        try s.fx.install("b@m", in: nil, version: "1.0.0", scope: "project", projectPath: s.root.path)
        let link = s.root.appendingPathComponent("homelink")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: s.root)
        try s.fx.install("b@m", in: nil, version: "1.0.0", scope: "local", projectPath: link.path)
        try s.fx.install("c@m", in: nil, version: "1.0.0", scope: "project", projectPath: "/nonexistent/project")
        try s.fx.install("c@m", in: nil, version: nil, scope: "project")

        let snap = PluginStore.read(pluginsDir: s.fx.pluginsDir(nil).path, home: s.root)
        #expect(snap.registry == .ok)
        #expect(snap.user.keys.sorted() == [.of("a@m"), .of("d@m")])
        #expect(snap.user[.of("a@m")]?.version == "1.0.0")
        #expect(snap.user[.of("a@m")]?.gitCommitSha == PluginFixture.commitA)
        #expect(snap.user[.of("a@m")]?.installPath?.hasSuffix("cache/m/a/1.0.0") == true)
        #expect(snap.duplicateUser == [.of("d@m")])
        #expect(snap.labels[.of("b@m")]?.map(\.atHome) == [true, true], "a link to home is home")
        #expect(snap.labels[.of("b@m")]?.map(\.scope) == ["project", "local"])
        #expect(snap.labels[.of("c@m")]?.map(\.atHome) == [false, false])
        #expect(snap.labels[.of("b@m")]?.first?.text == "Installed only for sessions started in your home folder")
        #expect(snap.labels[.of("c@m")]?.first?.text == "Installed only for one project")
        #expect(snap.user[.of("b@m")] == nil, "project records never count as installed")
    }

    @Test func invalidIDsAreSkipped() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        let file = s.fx.pluginsDir(nil).appendingPathComponent("installed_plugins.json")
        try s.fx.write(["version": 2, "plugins": ["noat": [["scope": "user"]], "a@m": [["scope": "user", "version": "1.0.0"]]]], to: file)
        let snap = PluginStore.read(pluginsDir: s.fx.pluginsDir(nil).path, home: s.root)
        #expect(snap.registry == .ok)
        #expect(Array(snap.user.keys) == [.of("a@m")])
    }

    // MARK: Settings

    @Test func settingsKeepsOnlyPluginKeys() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        try s.fx.setSettings(
            enabled: ["a@m": true, "b@m": false, "c@m": "yes", "x@builtin": true, "noat": true],
            declared: ["m": PluginFixture.declaration(PluginFixture.github("o/m"), autoUpdate: true), "n": ["autoUpdate": true]],
            extra: ["env": ["SECRET": "value"]])
        let st = PluginSettings.read(s.fx.sharedSettings)
        #expect(st.state == .ok)
        #expect(st.entries == [.of("a@m"): true, .of("b@m"): false])
        #expect(st.nonBoolean == [.of("c@m")])
        #expect(st.listed == [.of("a@m")])
        #expect(st.listState(.of("a@m")) == .on)
        #expect(st.listState(.of("b@m")) == .off)
        #expect(st.listState(.of("z@m")) == .absent)
        #expect(st.declared["m"]?.source?.kind == "github")
        #expect(st.declared["m"]?.autoUpdate == true)
        #expect(st.declared["n"] != nil && st.declared["n"]?.source == nil)
        #expect(!String(describing: st).contains("SECRET"))
    }

    @Test func settingsStates() throws {
        let s = try PluginScene()
        let url = s.root.appendingPathComponent("settings.json")
        #expect(PluginSettings.read(url).state == .absent)
        try s.fx.writeText("{", to: url)
        #expect(PluginSettings.read(url).state == .malformed)
        try s.fx.writeText("[1]", to: url)
        #expect(PluginSettings.read(url).state == .malformed)
        try s.fx.write(["enabledPlugins": [1, 2]], to: url)
        #expect(PluginSettings.read(url).state == .malformed)
        try s.fx.write(["extraKnownMarketplaces": "x"], to: url)
        #expect(PluginSettings.read(url).state == .malformed)
        try s.fx.write([:], to: url)
        #expect(PluginSettings.read(url).state == .ok)
    }

    @Test func marketplaceSourceDropsAutoUpdate() {
        let a = MarketplaceSource(["source": "github", "repo": "o/m", "autoUpdate": true])!
        let b = MarketplaceSource(["repo": "o/m", "source": "github"])!
        #expect(a == b)
        #expect(a.canonical == b.canonical)
        #expect(a.digest.count == 64)
        #expect(MarketplaceSource(JSONValue.string("x")) == nil)
        #expect(MarketplaceSource(nil) == nil)
    }

    @Test func sourceDisplayNeverShowsCredentials() {
        #expect(MarketplaceSource.strippedURL("https://user:tok123@git.example.com/o/r.git?token=abc#frag") == "https://git.example.com/o/r.git")
        #expect(MarketplaceSource.strippedURL("git@github.com:o/r.git") == "github.com:o/r.git")
        #expect(MarketplaceSource.strippedURL("/Users/x/market") == "/Users/x/market")
        #expect(MarketplaceSource(PluginFixture.github("o/r"))?.display == "o/r")
        #expect(MarketplaceSource(PluginFixture.directory("/p/q"))?.display == "/p/q")
        let git = MarketplaceSource(PluginFixture.git("https://me:tok123@host.example/r.git"))!
        #expect(git.display == "https://host.example/r.git")
        let msg = BlockReason.marketplaceNotKnown(.undeclared(source: git.display)).message(for: .of("a@m"))
        #expect(msg.contains("/plugin marketplace add https://host.example/r.git"))
        #expect(!msg.contains("tok123"))
    }

    // MARK: Groups and members

    @Test func groupsBySettingsFileAndMembersByStore() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        try s.fx.addAccount("2")
        try s.fx.addAccount("3", settings: .own)
        try s.fx.addAccount("4", plugins: .linkedTo("2"))
        let w = s.world
        #expect(w.unreadableAccounts.isEmpty)
        #expect(w.groups.count == 2)
        let shared = w.groups[0], own = w.groups[1]
        #expect(shared.settingsPath == s.real(s.fx.sharedSettings))
        #expect(shared.id == PluginGroup.id(forSettingsPath: shared.settingsPath))
        #expect(shared.id.hasPrefix("g-") && shared.id.count == 14)
        #expect(shared.readers.map(\.slug) == ["default", "2", "4"])
        #expect(shared.members.count == 2)
        let m2 = s.member("2", in: shared)
        #expect(m2.accounts.map(\.slug) == ["2", "4"])
        #expect(m2.key == s.real(s.fx.pluginsDir("2")))
        #expect(m2.id == PluginMember.id(forKey: m2.key) && m2.id.hasPrefix("m-"))
        #expect(m2.pluginsID != nil)
        #expect(m2.cacheDir == m2.key + "/cache")
        #expect(own.readers.map(\.slug) == ["3"])
        #expect(own.settingsPath == s.real(s.fx.settingsFile("3")))
        #expect(shared.sharedStoreKeys.isEmpty && own.sharedStoreKeys.isEmpty)
        #expect(w.group(containing: m2.key)?.id == shared.id)
        #expect(w.group(own.id)?.readers.count == 1)
    }

    @Test func storeUsedByTwoGroupsIsMarked() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        try s.fx.addAccount("2", settings: .own, plugins: .linkedTo(nil))
        let w = s.world
        #expect(w.groups.count == 2)
        let key = s.real(s.fx.pluginsDir(nil))
        #expect(w.groups.allSatisfy { $0.sharedStoreKeys == [key] })
        let block = PluginDrift.actionBlock(w.groups[0].members[0], group: w.groups[0], context: DriftContext())
        #expect(block == .sharedStore)
    }

    @Test func missingPluginsFolderAndSettingsFile() throws {
        let s = try PluginScene()
        try s.fx.addAccount("2", settings: .none, plugins: .none)
        let w = s.world
        let g = w.groups[0]
        #expect(g.settingsPath == s.real(s.fx.folder("2")) + "/settings.json")
        #expect(g.settings.state == .absent)
        let m = g.members[0]
        #expect(m.pluginsID == nil)
        #expect(m.key == s.real(s.fx.folder("2")) + "/plugins")
        #expect(m.store.registry == .absent && m.store.marketplacesState == .absent)
    }

    @Test func unreadableAccounts() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        try s.fx.addAccount("2", settings: .linkedTo("ghost"))
        try s.fx.addAccount("3", plugins: .none)
        try FileManager.default.createSymbolicLink(at: s.fx.pluginsDir("3"), withDestinationURL: s.root.appendingPathComponent("nowhere"))
        try s.fx.addAccount("4", plugins: .none)
        try s.fx.writeText("x", to: s.fx.pluginsDir("4"))
        let missing = PluginAccount(slug: "gone", displayName: "Gone", hidden: false, isDefault: false,
                                    dir: s.root.appendingPathComponent(".claude_gone"), configFile: s.root.appendingPathComponent(".claude_gone/.claude.json"))
        let w = PluginWorld.read(accounts: s.fx.accounts + [missing], home: s.root)
        #expect(w.groups.flatMap(\.readers).map(\.slug) == ["default"])
        let reasons = Dictionary(uniqueKeysWithValues: w.unreadableAccounts.map { ($0.account.slug, $0.reason) })
        #expect(reasons["2"] == "The account's settings.json link doesn't lead anywhere.")
        #expect(reasons["3"] == "The account's plugins folder can't be read.")
        #expect(reasons["4"] == "The account's plugins folder can't be read.")
        #expect(reasons["gone"] == "The account's folder can't be found.")
    }

    @Test func hiddenAccountsAndRepresentative() throws {
        let s = try PluginScene()
        s.fx.hidden = ["2", "3"]
        try s.fx.addAccount(nil)
        try s.fx.addAccount("2", plugins: .linkedTo(nil))
        try s.fx.addAccount("3")
        let g = s.group
        let shared = s.member(nil, in: g)
        #expect(shared.accounts.map(\.slug) == ["default", "2"])
        #expect(shared.representative?.slug == "default")
        #expect(shared.name == "Default")
        let hiddenOnly = s.member("3", in: g)
        #expect(hiddenOnly.hiddenOnly && hiddenOnly.representative == nil)
        #expect(hiddenOnly.name == "Account 3 (hidden)")
        #expect(!hiddenOnly.isSetUp)
        #expect(PluginDrift.actionBlock(hiddenOnly, group: g, context: DriftContext()) == .hiddenOnly)
        #expect(PluginDrift.actionBlock(shared, group: g, context: DriftContext()) == nil)
    }

    @Test func folderNotSetUpBlocks() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        try s.fx.addAccount("2", setUp: false)
        let g = s.group
        let m = s.member("2", in: g)
        #expect(!m.isSetUp)
        #expect(PluginDrift.actionBlock(m, group: g, context: DriftContext()) == .folderNotSetUp)
        var c = DriftContext()
        c.cliOK = false
        #expect(PluginDrift.actionBlock(m, group: g, context: c) == .cliTooOld)
        c.prefsUnreadable = true
        #expect(PluginDrift.actionBlock(m, group: g, context: c) == .prefsUnreadable)
        c.historyDamaged = true
        #expect(PluginDrift.actionBlock(m, group: g, context: c) == .historyDamaged)
    }

    // MARK: Accounts from the scanner

    @Test func accountsFromScannerWithHidden() throws {
        let s = try PluginScene()
        try s.fx.addAccount("2", settings: .own)
        try s.fx.addAccount("3", setUp: false, settings: .own)
        var all = PluginAccounts.all(s.fx.env)
        #expect(all.map(\.slug) == ["2", "3"], "no default account without ~/.claude or ~/.claude.json")
        #expect(all.allSatisfy { !$0.hidden })

        // Let the app's scanner register the folders (it stores its own form of each path), then hide "2" there.
        var reg = Registry.load(s.fx.env)
        _ = ProfileScanner.scan(s.fx.env, registry: &reg, save: true)
        let i = try #require(reg.entries.firstIndex { $0.slug == "2" })
        reg.entries[i].hidden = true
        try reg.save(s.fx.env)
        var prefs = AppSettings.load(s.fx.env)
        prefs.hiddenAccounts.append("3")
        prefs.showHidden = true
        try prefs.save(s.fx.env)

        all = PluginAccounts.all(s.fx.env)
        #expect(all.map(\.slug) == ["2", "3"], "hidden accounts are still listed")
        #expect(all.map(\.hidden) == [true, true], "showHidden plays no part")
        #expect(Registry.load(s.fx.env).entries.first { $0.slug == "2" }?.hidden == true, "reading never writes the registry")

        try s.fx.write([:], to: s.fx.configFile(nil))
        all = PluginAccounts.all(s.fx.env)
        #expect(all.first?.slug == "default" && all.first?.isDefault == true)
        #expect(all.first?.configFile.standardizedFileURL.path == s.fx.configFile(nil).standardizedFileURL.path)
    }

    // MARK: Marketplace sources

    @Test func resolveMarketplaceRules() throws {
        let s = try PluginScene()
        try s.fx.addAccount(nil)
        try s.fx.addAccount("2")
        try s.fx.addAccount("3")
        try s.fx.setSettings(declared: ["d": PluginFixture.declaration(PluginFixture.github("o/d")), "nosrc": ["autoUpdate": true]])
        try s.fx.know("agree", in: nil, source: PluginFixture.github("o/agree"), installLocation: nil)
        try s.fx.know("agree", in: "2", source: ["source": "github", "repo": "o/agree", "autoUpdate": true], installLocation: nil)
        try s.fx.know("split", in: nil, source: PluginFixture.github("o/one"), installLocation: nil)
        try s.fx.know("split", in: "3", source: PluginFixture.github("o/two"), installLocation: nil)
        let g = s.group
        #expect(g.resolveMarketplace(builtInDirectoryMarketplace) == .builtIn)
        #expect(g.resolveMarketplace("d") == .declared(MarketplaceSource(PluginFixture.github("o/d"))!))
        #expect(g.resolveMarketplace("nosrc") == MarketplaceResolution.none)
        #expect(g.resolveMarketplace("agree") == .agreed(MarketplaceSource(PluginFixture.github("o/agree"))!))
        #expect(g.resolveMarketplace("split") == .conflict)
        #expect(g.resolveMarketplace("unknown") == MarketplaceResolution.none)
        #expect(g.resolveMarketplace("d").source?.display == "o/d")
        #expect(MarketplaceResolution.conflict.source == nil)
    }

    @Test func marketplaceCloneFailures() throws {
        let s = try PluginScene()
        try s.standard(names: [nil, "2", "3", "4"])
        // 2 doesn't know m; 3 knows it from elsewhere; 4's clone is gone.
        try FileManager.default.removeItem(at: s.fx.pluginsDir("2").appendingPathComponent("known_marketplaces.json"))
        try s.fx.know("m", in: "3", source: PluginFixture.github("fork/m"), installLocation: s.fx.clonePath("m", in: "3").path)
        try FileManager.default.removeItem(at: s.fx.clonePath("m", in: "4"))
        var g = s.group
        #expect(g.marketplaceClone("m", in: s.member(nil, in: g)) == .success(s.real(s.fx.clonePath("m", in: nil))))
        #expect(g.marketplaceClone("m", in: s.member("2", in: g)) == .failure(.marketplaceNotKnown(.declared)))
        #expect(g.marketplaceClone("m", in: s.member("3", in: g)) == .failure(.sourceConflict))
        #expect(g.marketplaceClone("m", in: s.member("4", in: g)) == .failure(.marketplaceNotKnown(.declared)))
        #expect(g.marketplaceClone(builtInDirectoryMarketplace, in: s.member(nil, in: g)) == .failure(.artifactUnproven))
        #expect(g.marketplaceClone("nothing", in: s.member(nil, in: g)) == .failure(.noSource))

        // Not declared: members that know it decide, and the hint names the source.
        try s.fx.setSettings(enabled: ["a@m": true])
        try s.fx.know("m", in: "3", source: PluginScene.mSource, installLocation: s.fx.clonePath("m", in: "3").path)
        g = s.group
        #expect(g.marketplaceClone("m", in: s.member("2", in: g)) == .failure(.marketplaceNotKnown(.undeclared(source: "o/m"))))
        try s.fx.writeText("{", to: s.fx.pluginsDir("2").appendingPathComponent("known_marketplaces.json"))
        g = s.group
        #expect(g.marketplaceClone("m", in: s.member("2", in: g)) == .failure(.registryUnreadable))
        try s.fx.know("m", in: "3", source: PluginFixture.github("fork/m"), installLocation: nil)
        g = s.group
        #expect(g.marketplaceClone("m", in: s.member(nil, in: g)) == .failure(.sourceConflict), "undeclared and members disagree")
    }

    // MARK: Paths

    @Test func strictRealPathAndDirectoryIdentity() throws {
        let s = try PluginScene()
        let dir = s.root.appendingPathComponent("d")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let link = s.root.appendingPathComponent("l")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        #expect(try FileOps.strictRealPath(link) == dir.path)
        let dangling = s.root.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: s.root.appendingPathComponent("none"))
        #expect(throws: (any Error).self) { try FileOps.strictRealPath(dangling) }
        let loop = s.root.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(at: loop, withDestinationURL: loop)
        #expect(throws: (any Error).self) { try FileOps.strictRealPath(loop) }

        let before = try FileOps.directoryIdentity(dir.path)
        #expect(try FileOps.directoryIdentity(link.path) == before)
        try FileManager.default.moveItem(at: dir, to: s.root.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(try FileOps.directoryIdentity(dir.path) != before)
        try s.fx.writeText("x", to: s.root.appendingPathComponent("f"))
        #expect(throws: (any Error).self) { try FileOps.directoryIdentity(s.root.appendingPathComponent("f").path) }
    }

    @Test func pluginIDs() throws {
        #expect(PluginID("a@b@c")?.name == "a@b" && PluginID("a@b@c")?.marketplace == "c")
        #expect(PluginID("a@") == nil && PluginID("@m") == nil && PluginID("a") == nil)
        #expect(PluginID.isSafeName("a.b-c_9") && !PluginID.isSafeName("-a") && !PluginID.isSafeName("") && !PluginID.isSafeName("a b"))
        let data = try JSONEncoder().encode([PluginID.of("a@m")])
        #expect(String(decoding: data, as: UTF8.self) == "[\"a@m\"]")
        #expect(try JSONDecoder().decode([PluginID].self, from: data) == [.of("a@m")])
        #expect(throws: (any Error).self) { try JSONDecoder().decode([PluginID].self, from: Data("[\"x\"]".utf8)) }
    }
}
