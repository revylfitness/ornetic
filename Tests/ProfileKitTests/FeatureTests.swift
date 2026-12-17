import Foundation
import Testing
@testable import ProfileKit

@Suite struct ImporterTests {
    @Test func coreSetOverridesAndVariants() throws {
        let h = try TestHome()
        let a: JSONValue = .stdio("npx", args: ["a"], env: ["KEY": "${A_KEY}"])
        try h.makeProfile(nil, servers: ["a": a, "b": .http("https://b"), "only1": .stdio("o")], extra: ["oauthAccount": ["emailAddress": "x@y"]])
        try h.makeProfile("two", servers: ["a": a, "b": .http("https://b")], extra: ["oauthAccount": ["emailAddress": "two@y"]])
        // Same command, different env value: override, not a variant.
        try h.makeProfile("three", servers: ["a": .stdio("npx", args: ["a"], env: ["KEY": "${THREE_KEY}"]), "b": .http("https://b")],
                          extra: ["oauthAccount": ["emailAddress": "three@y"]])
        let scan = h.scan()
        let p = Importer.propose(scan: scan, exclude: [:])
        let core = try #require(p.catalog.sets[p.coreSetId])
        let coreNames = Set(core.serverIds.compactMap { p.catalog.servers[$0]?.name })
        #expect(coreNames == ["a", "b"])
        #expect(p.included.count == 3)
        for slug in p.included {
            #expect(p.catalog.profiles[slug]?.setIds == [p.coreSetId])
        }
        // "three" keeps its own KEY via an override.
        let r3 = Resolver.resolve(catalog: p.catalog, identitySlug: "three")
        #expect(r3.servers["a"]?.def["env"]?["KEY"] == "${THREE_KEY}")
        // "only1" isn't Core but stays in default.
        #expect(Resolver.resolve(catalog: p.catalog, identitySlug: "default").servers["only1"] != nil)
        #expect(Resolver.resolve(catalog: p.catalog, identitySlug: "two").servers["only1"] == nil)
        // Every profile's resolved servers equal what it has now (import changes nothing).
        for slug in p.included {
            let actual = scan.status(slug)!.config.mcpServers
            let resolved = Resolver.resolve(catalog: p.catalog, identitySlug: slug).servers.mapValues(\.def)
            #expect(Set(resolved.keys) == Set(actual.keys), "\(slug)")
            for (k, v) in actual { #expect(Normalizer.equal(resolved[k]!, v), "\(slug)/\(k)") }
        }
        #expect(p.catalog.newProfileDefaults.setIds == [p.coreSetId])
    }

    @Test func differentCommandBecomesVariant() throws {
        let h = try TestHome()
        try h.makeProfile(nil, servers: ["a": .stdio("one")], extra: ["oauthAccount": ["emailAddress": "1@y"]])
        try h.makeProfile("two", servers: ["a": .stdio("one")], extra: ["oauthAccount": ["emailAddress": "2@y"]])
        try h.makeProfile("three", servers: ["a": .stdio("other")], extra: ["oauthAccount": ["emailAddress": "3@y"]])
        let p = Importer.propose(scan: h.scan(), exclude: [:])
        #expect(p.catalog.servers.values.filter { $0.name == "a" }.count == 2)
        #expect(Resolver.resolve(catalog: p.catalog, identitySlug: "three").servers["a"]?.def["command"] == "other")
        #expect(Resolver.resolve(catalog: p.catalog, identitySlug: "three").servers["a"]?.problem == nil)
    }
}

@Suite struct LinkTests {
    @Test func linkRestoreRoundTrip() throws {
        let h = try TestHome()
        let source = h.root.appendingPathComponent("src"), folder = h.root.appendingPathComponent("f"), backups = h.root.appendingPathComponent("b")
        for d in [source, folder, source.appendingPathComponent("skills")] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("{}".utf8).write(to: source.appendingPathComponent("settings.json"))
        try Data("{\"x\":1}".utf8).write(to: folder.appendingPathComponent("settings.json"))
        let item = LinkItem.named("settings.json")!
        #expect(LinkInspector.status(item: item, folder: folder, source: source) == .ownDifferent)
        #expect(LinkInspector.status(item: LinkItem.named("skills")!, folder: folder, source: source) == .missing)

        let marker = try LinkExecutor.link(item: "settings.json", folder: folder, source: source, backupDir: backups)
        #expect(LinkInspector.status(item: item, folder: folder, source: source) == .shared)
        try LinkExecutor.restore(item: "settings.json", folder: folder, marker: marker)
        #expect(try String(contentsOf: folder.appendingPathComponent("settings.json"), encoding: .utf8) == "{\"x\":1}")

        let none = try LinkExecutor.link(item: "skills", folder: folder, source: source, backupDir: backups)
        #expect(none == nil)
        try LinkExecutor.restore(item: "skills", folder: folder, marker: none)
        #expect(!FileOps.entryExists(folder.appendingPathComponent("skills")))
    }

    @Test func refusals() throws {
        let h = try TestHome()
        let source = h.root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        #expect(throws: PDError.self) { try LinkExecutor.link(item: ".claude.json", folder: h.root, source: source, backupDir: h.root) }
        #expect(throws: PDError.self) { try LinkExecutor.link(item: "projects", folder: h.root, source: source, backupDir: h.root) }
        #expect(throws: PDError.self) { try LinkExecutor.link(item: "CLAUDE.md", folder: source, source: source, backupDir: h.root) }
        #expect(throws: PDError.self) { try LinkExecutor.link(item: "CLAUDE.md", folder: h.root, source: source, backupDir: h.root) }
    }

    @Test func restoreWontTouchRealFile() throws {
        let h = try TestHome()
        try Data("real".utf8).write(to: h.root.appendingPathComponent("CLAUDE.md"))
        #expect(throws: PDError.self) { try LinkExecutor.restore(item: "CLAUDE.md", folder: h.root, marker: nil) }
        #expect(FileOps.exists(h.root.appendingPathComponent("CLAUDE.md")))
    }

    @Test func makeOwnCopy() throws {
        let h = try TestHome()
        let source = h.root.appendingPathComponent("src"), folder = h.root.appendingPathComponent("f")
        for d in [source, folder] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("s".utf8).write(to: source.appendingPathComponent("CLAUDE.md"))
        _ = try LinkExecutor.link(item: "CLAUDE.md", folder: folder, source: source, backupDir: h.root)
        _ = try LinkExecutor.makeOwnCopy(item: "CLAUDE.md", folder: folder)
        #expect(!FileOps.isSymlink(folder.appendingPathComponent("CLAUDE.md")))
        #expect(LinkInspector.status(item: LinkItem.named("CLAUDE.md")!, folder: folder, source: source) == .ownIdentical)
    }
}

@Suite struct SecretsAndLaunchTests {
    func catalog() -> Catalog {
        var cat = Catalog()
        let a = cat.addServer(name: "a", def: .stdio("x", env: ["T": "${TOKEN}", "O": "${OPT:-none}"]))
        let set = cat.addSet(name: "Core", serverIds: [a])
        cat.profiles["two"] = .init(setIds: [set])
        cat.profiles["default"] = .init(setIds: [set])
        return cat
    }

    @Test func envResolutionPrefersProfileValue() throws {
        let store = MemorySecretStore()
        try store.set("TOKEN", value: "shared", identitySlug: nil)
        try store.set("TOKEN", value: "mine", identitySlug: "two")
        let two = Identity(slug: "two", dir: URL(fileURLWithPath: "/h/.claude_two"), isDefault: false, displayName: "two")
        let r = EnvHelper.environment(for: two, catalog: catalog(), store: store)
        #expect(r.exports.first { $0.0 == "TOKEN" }?.1 == "mine")
        #expect(r.exports.first { $0.0 == "CLAUDE_CONFIG_DIR" }?.1 == "/h/.claude_two")
        #expect(r.missing.isEmpty)
        #expect(!r.exports.contains { $0.0 == "OPT" })
    }

    @Test func shellTextForDefaultAndMissing() throws {
        let d = Identity(slug: "default", dir: URL(fileURLWithPath: "/h/.claude"), isDefault: true, displayName: "Default")
        let r = EnvHelper.environment(for: d, catalog: catalog(), store: MemorySecretStore())
        #expect(r.missing == ["TOKEN"])
        let text = EnvHelper.shellText(r, identity: d)
        #expect(text.hasPrefix("unset CLAUDE_CONFIG_DIR\n"))
        #expect(text.contains(">&2"))
        #expect(!text.contains("export CLAUDE_CONFIG_DIR"))
    }

    @Test func shellQuotingSurvivesQuotes() throws {
        let store = MemorySecretStore(); try store.set("TOKEN", value: "a'b $c", identitySlug: nil)
        let two = Identity(slug: "two", dir: URL(fileURLWithPath: "/h/.claude_two"), isDefault: false, displayName: "two")
        let text = EnvHelper.shellText(EnvHelper.environment(for: two, catalog: catalog(), store: store), identity: two)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-f", "-c", text + "printf %s \"$TOKEN\""]
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run(); p.waitUntilExit()
        #expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "a'b $c")
    }

    @Test func launchScriptHasNoSecrets() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        let s = Launcher.script(for: two, cwd: URL(fileURLWithPath: "/tmp/my dir"), env: h.env)
        #expect(s.contains("env 'two'") || s.contains("env two"))
        #expect(s.contains("cd '/tmp/my dir'"))
        #expect(s.contains("exec "))
        #expect(!s.contains("TOKEN"))
    }

    @Test func shimsNeverOverwriteForeignFiles() throws {
        let h = try TestHome()
        let two = try h.makeProfile("two")
        try FileOps.ensureDirectory(h.env.localBin)
        let foreign = h.env.localBin.appendingPathComponent("claude-default")
        try Data("#!/bin/sh\necho mine\n".utf8).write(to: foreign)
        let installed = try Launcher.installShims([h.defaultIdentity, two], env: h.env)
        #expect(installed.map { ($0 as NSString).lastPathComponent } == ["claude-two"])
        #expect(Launcher.shimState(h.defaultIdentity, env: h.env) == .foreign)
        #expect(Launcher.shimState(two, env: h.env) == .installed)
        #expect(Launcher.removeShims(env: h.env).map { ($0 as NSString).lastPathComponent } == ["claude-two"])
        #expect(FileOps.exists(foreign))
    }

    /// A command written by an earlier version is still Ornetic's: it reads as outdated, never as someone else's
    /// file, and installing commands rewrites it in today's form, which holds no account name.
    @Test(arguments: Identity.Tool.allCases)
    func commandsFromEarlierVersionsAreRewritten(_ tool: Identity.Tool) throws {
        let h = try TestHome()
        let account = Identity(slug: "work", dir: h.root.appendingPathComponent("work"),
                               isDefault: false, displayName: "Work\ntouch /tmp/x", tool: tool)
        try FileOps.ensureDirectory(h.env.localBin)
        let path = h.env.localBin.appendingPathComponent(Launcher.shimName(account))
        let pdctl = h.env.localBin.appendingPathComponent("pdctl").path
        let earlier = [
            "# profile-deck shim for work. Remove from Profile Deck > Settings.", // before the app was renamed
            "# profile-deck shim for work. Remove from Ornetic > Settings.",
            "# profile-deck shim for Work\ntouch /tmp/x. Remove from Ornetic > Settings.", // a name with a line break
        ].map { marker in
            "#!/bin/zsh\n" + marker + "\neval \"$(" + pdctl.shellQuoted + " env 'work')\" || exit 1\nexec "
                + Launcher.command(for: account, env: h.env).shellQuoted + " \"$@\"\n"
        }
        for old in earlier {
            try Data(old.utf8).write(to: path)
            #expect(Launcher.shimState(account, env: h.env) == .outdated)
            #expect(try Launcher.installShims([account], env: h.env, tool: tool) == [path.path])
            let now = try String(contentsOf: path, encoding: .utf8)
            #expect(now == Launcher.shimText(account, env: h.env))
            #expect(now.contains("# profile-deck shim. Remove from Ornetic > Settings.\n"))
            #expect(!now.contains("Work") && !now.contains("touch"))
            #expect(Launcher.shimState(account, env: h.env) == .installed)
        }
        // Removing an account still takes a command in an earlier form with it.
        try Data(earlier[0].utf8).write(to: path)
        #expect(Launcher.removeShim(account, env: h.env))
        #expect(!FileOps.entryExists(path))
        try Data(earlier[2].utf8).write(to: path)
        #expect(Launcher.removeShims(env: h.env, tool: tool).map { ($0 as NSString).lastPathComponent } == [path.lastPathComponent])
    }
}

@Suite struct DiscoveryAndFindingsTests {
    @Test func discoversProfiles() throws {
        let h = try TestHome()
        try h.makeProfile(nil)
        try h.makeProfile("work")
        try FileManager.default.createDirectory(at: h.root.appendingPathComponent(".claude_empty"), withIntermediateDirectories: true)
        try Data().write(to: h.root.appendingPathComponent(".claude_file"))
        let slugs = h.scan().identities.map(\.slug)
        #expect(slugs == ["default", "work"])
    }

    @Test func explicitClaudeFolderIsSeparate() throws {
        let h = try TestHome()
        try h.makeProfile(nil)
        try Data("{}".utf8).write(to: h.env.defaultFolder.appendingPathComponent(".claude.json"))
        let scan = h.scan()
        #expect(scan.identities.map(\.slug) == ["default", "claude-explicit"])
        let d = scan.identity("default")!, e = scan.identity("claude-explicit")!
        #expect(d.keychainService == "Claude Code-credentials")
        #expect(e.keychainService.hasPrefix("Claude Code-credentials-") && e.keychainService.count == "Claude Code-credentials-".count + 8)
        #expect(scan.groups.folderPeers(of: d).sorted() == ["claude-explicit", "default"])
    }

    @Test func findings() throws {
        let h = try TestHome()
        try h.makeProfile(nil, servers: ["s": .stdio("x", env: ["API_KEY": "sk-abcdefghijklmnopqrstuvwxyz0123456789"])],
                          extra: ["oauthAccount": ["emailAddress": "same@x", "accountUuid": "u1"]],
                          settings: ["env": ["ANTHROPIC_AUTH_TOKEN": "t", "ANTHROPIC_BASE_URL": "https://gw"]])
        try h.makeProfile("two", extra: ["oauthAccount": ["emailAddress": "same@x", "accountUuid": "u1"]])
        try h.makeProfile("three")
        let f = Findings.compute(scan: h.scan(), env: h.env)
        func has(_ slug: String, _ k: Finding.Kind) -> Bool { f.contains { $0.identitySlug == slug && $0.kind == k } }
        #expect(has("default", .sameAccount) && has("two", .sameAccount))
        #expect(f.first { $0.kind == .apiKeyInSettings }?.title == "Uses a custom endpoint")
        #expect(has("default", .plainSecrets))
        #expect(has("three", .notLoggedIn))
        #expect(!has("default", .notLoggedIn))
        #expect(has("three", .emptyServers))
        // No secret values in any finding.
        #expect(!f.contains { $0.detail.contains("abcdefghijk") })
    }

    @Test func createProfile() throws {
        let h = try TestHome()
        try h.makeProfile(nil)
        try Data("shared".utf8).write(to: h.env.defaultFolder.appendingPathComponent("CLAUDE.md"))
        var reg = Registry(), cat = Catalog()
        let core = cat.addSet(name: "Core", serverIds: [])
        cat.newProfileDefaults = .init(setIds: [core])
        let i = try ProfileManager.create(name: "New One", env: h.env, registry: &reg, catalog: &cat, linkItems: ["CLAUDE.md", "skills"], linkSource: h.env.defaultFolder)
        #expect(i.slug == "new-one")
        #expect(FileOps.exists(i.dir.appendingPathComponent(".claude.json")))
        #expect(FileOps.isSymlink(i.dir.appendingPathComponent("CLAUDE.md")))
        #expect(!FileOps.entryExists(i.dir.appendingPathComponent("skills")))
        #expect(cat.profiles["new-one"]?.setIds == [core])
        let attrs = try FileManager.default.attributesOfItem(atPath: i.dir.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o700)
        #expect(throws: PDError.self) {
            try ProfileManager.remove(h.defaultIdentity, plan: .init(folder: nil, keychainService: "", keychainItemExists: false, runningSessions: 0, sharesFolderWith: []),
                                      deleteLogin: false, env: h.env, registry: &reg, catalog: &cat)
        }
    }
}

@Suite struct PluginTests {
    @Test func inventoryAndPlan() throws {
        let h = try TestHome()
        let a = try h.makeProfile("a", settings: ["enabledPlugins": ["p1@m": true, "gone@m": true]])
        let b = try h.makeProfile("b")
        let pdir = a.dir.appendingPathComponent("plugins")
        let install = h.root.appendingPathComponent("cache/p1")
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pdir, withIntermediateDirectories: true)
        try h.writeJSON(["mcpServers": ["srv": .stdio("p1srv")]], to: install.appendingPathComponent(".mcp.json"))
        try h.writeJSON(["version": 2, "plugins": ["p1@m": [["scope": "user", "installPath": .string(install.path), "version": "1.0"]]]],
                        to: pdir.appendingPathComponent("installed_plugins.json"))
        try h.writeJSON(["m": ["source": ["source": "github", "repo": "org/m"]]], to: pdir.appendingPathComponent("known_marketplaces.json"))
        let inv = PluginInventory.read(folder: a.dir)
        #expect(inv.installed.map(\.id) == ["p1@m"])
        #expect(inv.installed[0].enabled)
        #expect(inv.enabledButMissing == ["gone@m"])
        #expect(inv.marketplaces.first?.addArgument == "org/m")
        #expect(inv.pluginServers.map(\.server) == ["srv"])

        // The old builder's plugin steps are refused before anything happens (plan §2.9).
        var sets = PluginSets()
        sets.sets["s"] = PluginSets.from(inv, name: "Mine")
        sets.assignments = ["a": "s", "b": "s"]
        var plan = PluginPlanBuilder.plan(scan: h.scan(), sets: sets, inventories: ["a": inv, "b": PluginInventory.read(folder: b.dir)])
        #expect(!plan.ops.isEmpty)
        let fake = FakeClaude(home: h.root)
        let r = PlanExecutor(env: h.env, runner: fake, identities: h.scan().identities).apply(&plan)
        #expect(r.error == PlanExecutor.pluginRefusal)
        #expect(r.results.allSatisfy { $0.status == .failed && $0.message == PlanExecutor.pluginRefusal })
        #expect(fake.allArgs.isEmpty)
        #expect(plan.status == .pending)
        #expect(!FileOps.exists(h.env.journalFile))
        #expect(!FileOps.exists(AppLock.lockFile(h.env)))
        #expect((try? ChangePlan.load(h.env, id: plan.id)) == nil)
    }
}
