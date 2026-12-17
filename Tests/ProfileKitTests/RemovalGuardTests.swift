import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter

/// Two repairs to Remove. It never moves Ornetic's own data folder, a folder that holds it, or either of those
/// reached under another name; and its sheet says when a Claude Code login file goes to the Trash with the folder.
/// Everything runs in a made-up home. No test here lets a folder reach the Trash: Remove is always given a
/// stand-in for the step that moves a folder, and that stand-in only writes down what it was handed.
@Suite struct RemovalGuardTests {
    /// A made-up home whose data folder sits three folders down, like the real one.
    struct Rig {
        let home: TestHome
        let env: PDEnvironment
        var root: URL { home.root }
        var data: URL { env.appSupport }

        init(makeData: Bool = true, data: String = "Library/Application Support/Deck Data") throws {
            home = try TestHome()
            env = PDEnvironment(home: home.root, appSupport: home.root.appendingPathComponent(data))
            if makeData {
                try env.ensureAppDirs()
                try Registry().save(env)
            }
        }

        func folder(_ path: String) throws -> URL {
            let u = root.appendingPathComponent(path)
            try FileOps.ensureDirectory(u)
            return u
        }

        func link(_ path: String, to target: URL) throws -> URL {
            let u = root.appendingPathComponent(path)
            try FileOps.ensureDirectory(u.deletingLastPathComponent())
            try FileManager.default.createSymbolicLink(atPath: u.path, withDestinationPath: target.path)
            return u
        }

        /// What the check alone says about `folder`: nil when it lets the folder through.
        func check(_ folder: URL) -> String? {
            do { try ProfileManager.refuseAppData(in: folder, env: env); return nil }
            catch let PDError.refused(why) { return why }
            catch { return "unexpected: \(error)" }
        }

        /// Asks Remove itself to move `folder` and returns what it refused with. The check alone must refuse
        /// first, and Remove must stop before the step that moves a folder: a missing call in Remove fails here.
        func remove(_ folder: URL, registered: Bool = true) throws -> String? {
            try #require(check(folder) != nil, "the check lets \(folder.path) through, so Remove is not asked")
            let i = Identity(slug: "work", dir: folder, isDefault: false, displayName: "work")
            var reg = registered ? Registry.load(env) : Registry()
            if registered {
                reg.entries.append(Registry.Entry(path: folder.path, slug: "work", displayName: "work", manual: true))
                try reg.save(env)
            }
            var cat = Catalog()
            cat.profiles["work"] = cat.newProfileDefaults
            let plan = ProfileManager.RemovalPlan(folder: folder, keychainService: i.keychainService, keychainItemExists: false,
                                                  runningSessions: 0, sharesFolderWith: [])
            var said: String?
            var handed: [URL] = []
            do {
                _ = try ProfileManager.remove(i, plan: plan, deleteLogin: false, env: env, registry: &reg, catalog: &cat,
                                              trash: { handed.append($0); throw PDError.refused("the step that moves a folder was reached") })
            } catch let PDError.refused(why) { said = why }
            #expect(handed.isEmpty, "Remove went on to move \(folder.path)")
            // A refusal changes nothing: the account is still listed, in memory and on disk.
            #expect(reg.entries.contains { $0.slug == "work" } == registered)
            #expect(cat.profiles["work"] != nil)
            if registered { #expect(Registry.load(env).entries.contains { $0.slug == "work" }) }
            return said
        }
    }

    // MARK: The data folder and the folders that hold it

    @Test(arguments: [0, 1, 2, 3])
    func removeRefusesTheDataFolderAndEachFolderThatHoldsIt(_ levelsUp: Int) throws {
        let r = try Rig()
        var folder = r.data
        for _ in 0..<levelsUp { folder.deleteLastPathComponent() }
        #expect(levelsUp < 3 || folder.path == r.root.path)
        #expect(try r.remove(folder) == ProfileManager.holdsAppData)
        #expect(FileOps.isDirectory(folder))
        #expect(FileOps.exists(r.env.registryFile))
    }

    @Test func everyFolderUpToTheTopHoldsIt() throws {
        let r = try Rig()
        var at = try FileOps.strictRealPath(r.data)
        var seen = 0
        while true {
            #expect(r.check(URL(fileURLWithPath: at)) == ProfileManager.holdsAppData, "\(at)")
            seen += 1
            if at == "/" { break }
            at = (at as NSString).deletingLastPathComponent
        }
        #expect(seen > 4)
    }

    // MARK: The same folder under another name

    enum OtherName: CaseIterable {
        case linkToTheDataFolder, linkToAHolder, linkThroughALink, routeThroughTheDataVolume, dotDot, trailingSlash
    }

    @Test(arguments: OtherName.allCases)
    func removeRefusesTheSameFolderUnderAnotherName(_ name: OtherName) throws {
        let r = try Rig()
        let holder = r.data.deletingLastPathComponent().deletingLastPathComponent()  // …/Library
        let folder: URL
        switch name {
        case .linkToTheDataFolder:
            folder = try r.link("elsewhere/work", to: r.data)
        case .linkToAHolder:
            folder = try r.link("elsewhere/work", to: holder)
        case .linkThroughALink:
            let first = try r.link("elsewhere/first", to: holder)
            folder = try r.link("elsewhere/work", to: first)
        case .routeThroughTheDataVolume:
            // macOS shows the same folder under /System/Volumes/Data as well. It is not a link.
            let real = try FileOps.strictRealPath(r.data)
            folder = URL(fileURLWithPath: "/System/Volumes/Data" + real)
            #expect(try FileOps.directoryIdentity(folder.path) == FileOps.directoryIdentity(real))
        case .dotDot:
            folder = try r.folder("other").appendingPathComponent("../Library/Application Support")
        case .trailingSlash:
            folder = URL(fileURLWithPath: r.data.path + "/", isDirectory: true)
        }
        #expect(folder.path != r.data.path || name == .trailingSlash)
        #expect(try r.remove(folder) == ProfileManager.holdsAppData)
        #expect(FileOps.isDirectory(r.data))
        #expect(FileOps.exists(r.env.registryFile))
        #expect(FileOps.entryExists(folder))
    }

    /// Where the volume does not tell letter case apart, another spelling is the same folder.
    @Test func removeRefusesAnotherSpellingOfTheDataFolder() throws {
        let r = try Rig()
        let spelled = r.root.appendingPathComponent("LIBRARY/APPLICATION SUPPORT/DECK DATA")
        let tellsCaseApart = try r.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames ?? false
        if tellsCaseApart {
            #expect(!FileOps.entryExists(spelled))  // Another, missing folder: nothing to refuse.
            #expect(r.check(spelled) == nil)
        } else {
            #expect(try r.remove(spelled) == ProfileManager.holdsAppData)
            #expect(try r.remove(spelled.deletingLastPathComponent(), registered: false) == ProfileManager.holdsAppData)
            #expect(FileOps.exists(r.env.registryFile))
        }
    }

    // MARK: A data folder that does not exist yet

    @Test func aDataFolderThatDoesNotExistYetIsStillProtected() throws {
        let r = try Rig(makeData: false)
        let library = try r.folder("Library")
        #expect(!FileOps.entryExists(r.data))
        #expect(r.check(library) == ProfileManager.holdsAppData)
        #expect(r.check(r.root) == ProfileManager.holdsAppData)
        #expect(try r.remove(library, registered: false) == ProfileManager.holdsAppData)
        #expect(FileOps.isDirectory(library))
        // The place it will be made is itself refused once any part of it exists.
        let parent = try r.folder("Library/Application Support")
        #expect(r.check(parent) == ProfileManager.holdsAppData)
        #expect(r.check(try r.folder("Library/Other")) == nil)
    }

    @Test func aDataFolderReachedThroughALinkIsProtectedWhereItReallyIs() throws {
        let r = try Rig(makeData: false, data: "Shortcut/Deck Data")
        let real = try r.folder("Real Place")
        let shortcut = try r.link("Shortcut", to: real)
        #expect(r.check(real) == ProfileManager.holdsAppData)
        #expect(r.check(shortcut) == ProfileManager.holdsAppData)
        try r.env.ensureAppDirs()
        #expect(r.check(real) == ProfileManager.holdsAppData)
        #expect(r.check(real.appendingPathComponent("Deck Data")) == ProfileManager.holdsAppData)
        #expect(try r.remove(real, registered: false) == ProfileManager.holdsAppData)
        #expect(FileOps.isDirectory(real.appendingPathComponent("Deck Data")))
    }

    // MARK: Folders the check leaves alone, and folders it cannot check

    @Test func anOrdinaryFolderIsLeftToRemove() throws {
        let r = try Rig()
        let account = try r.home.makeProfile("work").dir
        #expect(r.check(account) == nil)
        #expect(r.check(try r.folder("Library/Application Support/Other App")) == nil)
        // A name that only starts like the data folder's is another folder.
        #expect(r.check(try r.folder("Library/Application Support/Deck Data 2")) == nil)
        #expect(r.check(try r.folder("Library/Application Support/Deck")) == nil)
        #expect(r.check(try r.link("elsewhere/work", to: account)) == nil)
        // A folder that is not there has nothing to move; the Trash says so itself.
        #expect(r.check(r.root.appendingPathComponent("gone")) == nil)
    }

    @Test func aFolderThatCannotBeCheckedIsRefused() throws {
        let r = try Rig()
        let dangling = try r.link("elsewhere/dangling", to: r.root.appendingPathComponent("gone"))
        #expect(try r.remove(dangling) == ProfileManager.cannotCheckFolder)
        #expect(FileOps.entryExists(dangling))
        let loopA = r.root.appendingPathComponent("elsewhere/a"), loopB = r.root.appendingPathComponent("elsewhere/b")
        _ = try r.link("elsewhere/a", to: loopB)
        _ = try r.link("elsewhere/b", to: loopA)
        #expect(r.check(loopA) == ProfileManager.cannotCheckFolder)
        let file = r.root.appendingPathComponent("elsewhere/a-file")
        try Data("x".utf8).write(to: file)
        #expect(try r.remove(file, registered: false) == ProfileManager.cannotCheckFolder)
        #expect(FileOps.entryExists(file))
    }

    @Test func theRefusalsReadPlainly() {
        for line in [ProfileManager.holdsAppData, ProfileManager.cannotCheckFolder] {
            #expect(Copy.bannedWord(in: line) == nil, "\(line)")
            #expect(Copy.scrub(line) == line)
            #expect(line.hasSuffix("."))
        }
    }

    // MARK: The Remove sheet's note

    /// The sheet shows the note when the plan has both a folder to move and a login in it.
    func plan(_ slug: String, _ h: TestHome) throws -> ProfileManager.RemovalPlan {
        var reg = Registry.load(h.env)
        let scan = MachineScan.run(h.env, registry: &reg, probes: Probes(keychainItemExists: { _, _ in false }, sessions: { [] }))
        let i = try #require(scan.identities.first { $0.slug == slug }, "no account \(slug)")
        return ProfileManager.removalPlan(i, scan: scan)
    }

    @Test func theRemoveSheetNotesAClaudeCodeLoginFile() throws {
        let h = try TestHome()
        let work = try h.makeProfile("work")
        var p = try plan("work", h)
        #expect(p.tool == .claude)
        #expect(p.folder == work.dir)
        #expect(!p.loginInFolder)
        #expect(!p.loginGoesToTrash)

        try Data().write(to: ClaudeLoginFile.url(in: work.dir))
        p = try plan("work", h)
        #expect(p.folder == work.dir)
        #expect(p.loginInFolder)
        #expect(p.loginGoesToTrash, "the sheet shows the note from this")
        #expect(CodexLoginFile.goesToTrash == "Its login is saved in this folder and goes to the Trash with it.")
        #expect(Copy.bannedWord(in: CodexLoginFile.goesToTrash) == nil)

        // Whatever sits under that name goes to the Trash with the folder, a link included.
        try FileManager.default.removeItem(at: ClaudeLoginFile.url(in: work.dir))
        #expect(try !plan("work", h).loginInFolder)
        try FileManager.default.createSymbolicLink(atPath: ClaudeLoginFile.url(in: work.dir).path, withDestinationPath: "/nowhere")
        #expect(try plan("work", h).loginInFolder)
    }

    @Test func theNoteIsOnlyForAFolderThatMoves() throws {
        let h = try TestHome()
        try h.makeProfile(nil)
        try Data().write(to: ClaudeLoginFile.url(in: h.env.defaultFolder))
        // The default account's folder stays where it is. Its login file is seen, and the sheet shows no note.
        let p = try plan("default", h)
        #expect(p.loginInFolder)
        #expect(p.folder == nil)
        #expect(!p.loginGoesToTrash)

        // The rule on its own: a login file and a folder that moves, both.
        func made(folder: URL?, login: Bool) -> ProfileManager.RemovalPlan {
            ProfileManager.RemovalPlan(folder: folder, keychainService: "", keychainItemExists: false, runningSessions: 0,
                                       sharesFolderWith: [], loginInFolder: login)
        }
        let dir = h.root.appendingPathComponent("work")
        #expect(made(folder: dir, login: true).loginGoesToTrash)
        #expect(!made(folder: nil, login: true).loginGoesToTrash)
        #expect(!made(folder: dir, login: false).loginGoesToTrash)
        #expect(!made(folder: nil, login: false).loginGoesToTrash)
    }

    // MARK: A folder that does move

    /// An ordinary account's folder passes the check and is handed to the step that moves it, once. The step here
    /// is a stand-in, so the folder stays where it is. The notes say what moved, and name the login file if any.
    @Test(arguments: [false, true])
    func anOrdinaryFolderIsHandedToTheTrashOnce(_ holdsLogin: Bool) throws {
        let h = try TestHome()
        let work = try h.makeProfile("work")
        if holdsLogin { try Data().write(to: ClaudeLoginFile.url(in: work.dir)) }
        var reg = Registry.load(h.env)
        let scan = MachineScan.run(h.env, registry: &reg, probes: Probes(keychainItemExists: { _, _ in false }, sessions: { [] }))
        let i = try #require(scan.identities.first { $0.slug == "work" })
        let p = ProfileManager.removalPlan(i, scan: scan)
        let folder = try #require(p.folder)
        #expect(p.loginGoesToTrash == holdsLogin)
        reg.entries.append(Registry.Entry(path: folder.path, slug: "work", displayName: "work", manual: true))
        try reg.save(h.env)
        var cat = Catalog()
        cat.profiles["work"] = cat.newProfileDefaults

        var handed: [URL] = []
        let notes = try ProfileManager.remove(i, plan: p, deleteLogin: false, env: h.env, registry: &reg, catalog: &cat,
                                              trash: { handed.append($0) })
        #expect(handed == [folder])
        #expect(FileOps.isDirectory(work.dir), "the stand-in moves nothing")
        let loginNote = "Its login is saved in this folder and goes to the Trash with it"
        #expect(notes == ["Moved \(folder.path) to the Trash"] + (holdsLogin ? [loginNote] : []))
        // The account is off the list, in memory and on disk.
        #expect(!reg.entries.contains { $0.slug == "work" })
        #expect(cat.profiles["work"] == nil)
        #expect(!Registry.load(h.env).entries.contains { $0.slug == "work" })
    }

    @Test func aClaudeCodeLoginFileNameMeansNothingInACodexFolder() throws {
        let h = try TestHome()
        let dir = h.root.appendingPathComponent(".codex_work")
        try FileOps.ensureDirectory(dir)
        try Data().write(to: dir.appendingPathComponent("config.toml"))
        try Data().write(to: ClaudeLoginFile.url(in: dir))
        let p = try plan("codex-work", h)
        #expect(p.tool == .codex)
        #expect(p.folder?.lastPathComponent == dir.lastPathComponent)
        #expect(!p.loginInFolder)
    }
}
