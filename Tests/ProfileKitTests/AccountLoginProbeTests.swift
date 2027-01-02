import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
import CryptoKit
import Darwin

/// What Ornetic finds out about an account before a login, on temporary folders: which account a press means,
/// whether that target may be used, whether a login is there, whether the settings are special, and which
/// program file would be started. The Keychain is an injected function; no CLI is run and no real account is read.
@Suite struct AccountLoginProbeTests {
    typealias Probe = AccountLoginProbe

    // MARK: A temporary machine

    /// A home folder, a data folder, a list of accounts and a Keychain that answers what the test says.
    final class Machine: @unchecked Sendable {
        struct Unreadable: Error {}

        let root: URL
        let home: URL
        let data: URL
        var dataFolder: URL
        var owner = getuid()
        var policy: [Identity.Tool: [URL]] = [:]
        var cli: [Identity.Tool: URL] = [:]
        var limit: TimeInterval = 5
        var hashes = AccountLoginProbe.HashCache()
        var customHash: (@Sendable (URL) -> String?)?

        private let lock = NSLock()
        private var registry = Registry()
        private var registryFails = false
        private var answers: [String: KeychainProbe.Lookup] = [:]
        private var otherwise: KeychainProbe.Lookup = .notFound
        private var askedFor: [String] = []
        private var hashed = 0
        private var gate: DispatchSemaphore?

        init() throws {
            let made = FileManager.default.temporaryDirectory.appendingPathComponent("pd-login-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            // The temporary folder is reached through a link, and a non-default account must be recorded under
            // its real path.
            root = URL(fileURLWithPath: try FileOps.strictRealPath(made))
            home = root.appendingPathComponent("home")
            data = home.appendingPathComponent("Library/Application Support/Ornetic")
            dataFolder = data
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var deps: AccountLoginProbe.Dependencies {
            AccountLoginProbe.Dependencies(
                registry: { [self] in try list() },
                keychain: { [self] service, account in answer(service, account) },
                owner: owner,
                defaultFolders: [.claude: home.appendingPathComponent(".claude"),
                                 .codex: home.appendingPathComponent(".codex"),
                                 .grok: home.appendingPathComponent(".grok"),
                                 .antigravity: home.appendingPathComponent(".gemini/config")],
                dataFolder: dataFolder,
                policy: policy,
                cli: { [cli] in cli[$0] },
                hash: { [self] in hash($0) },
                hashes: hashes,
                limit: limit)
        }

        private func list() throws -> Registry {
            try lock.withLock {
                if registryFails { throw Unreadable() }
                return registry
            }
        }

        private func answer(_ service: String, _ account: String?) -> KeychainProbe.Lookup {
            let key = Self.key(service, account)
            let (wait, result) = lock.withLock { () -> (DispatchSemaphore?, KeychainProbe.Lookup) in
                askedFor.append(key)
                return (gate, answers[key] ?? otherwise)
            }
            wait?.wait()
            return result
        }

        private func hash(_ url: URL) -> String? {
            lock.withLock { hashed += 1 }
            if let customHash { return customHash(url) }
            return Hashing.fileSHA256(url)
        }

        static func key(_ service: String, _ account: String?) -> String { service + "|" + (account ?? "-") }

        /// Every name the Keychain was asked about, in order.
        var asked: [String] { lock.withLock { askedFor } }
        var hashCount: Int { lock.withLock { hashed } }

        func failRegistry(_ fails: Bool) { lock.withLock { registryFails = fails } }
        func entries(_ change: (inout [Registry.Entry]) -> Void) { lock.withLock { change(&registry.entries) } }
        func keychain(_ name: AccountLoginProbe.StoreName, _ result: KeychainProbe.Lookup) {
            lock.withLock { answers[Self.key(name.service, name.account)] = result }
        }
        func keychainOtherwise(_ result: KeychainProbe.Lookup) { lock.withLock { otherwise = result } }
        func holdKeychain(_ semaphore: DispatchSemaphore?) { lock.withLock { gate = semaphore } }

        /// Makes a folder under the home.
        @discardableResult
        func folder(_ name: String) throws -> URL {
            let url = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        /// Adds an account to the list. No folder means the tool's default account.
        func add(_ slug: String, _ tool: Identity.Tool = .claude, at folder: URL?, hidden: Bool = false) {
            entries { $0.append(Registry.Entry(path: folder?.path, slug: slug, hidden: hidden, tool: tool)) }
        }

        /// A non-default account in a folder of its own, and its reference.
        func account(_ slug: String, _ tool: Identity.Tool = .claude) throws -> AccountRef {
            add(slug, tool, at: try folder("." + tool.rawValue + "_" + slug))
            return try AccountLoginProbe.capture(slug: slug, deps)
        }

        /// Makes the list hold this one account only, and returns its reference.
        func sole(_ slug: String, _ tool: Identity.Tool = .claude, at folder: URL?) throws -> AccountRef {
            entries { $0 = [] }
            add(slug, tool, at: folder)
            return try AccountLoginProbe.capture(slug: slug, deps)
        }
    }

    // MARK: Files

    static func loginName(_ tool: Identity.Tool) -> String { tool == .codex ? "auth.json" : ".credentials.json" }
    static func settingsName(_ tool: Identity.Tool) -> String { tool == .codex ? "config.toml" : "settings.json" }

    static func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
    static func remove(_ url: URL) throws { try FileManager.default.removeItem(at: url) }
    static func link(_ at: URL, to target: URL) throws {
        try FileManager.default.createSymbolicLink(atPath: at.path, withDestinationPath: target.path)
    }
    static func hardLink(_ at: URL, to file: URL) throws { try FileManager.default.linkItem(at: file, to: at) }
    static func chmod(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    static func info(_ url: URL) throws -> stat {
        var st = stat()
        try #require(lstat(url.path, &st) == 0)
        return st
    }

    static func setModified(_ url: URL, seconds: Int, nanoseconds: Int) throws {
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: seconds, tv_nsec: nanoseconds)]
        try #require(utimensat(AT_FDCWD, url.path, &times, 0) == 0)
    }

    /// A file that starts the way a native program does and may be run. It can't really run: the rest is filler.
    @discardableResult
    static func makeProgram(_ url: URL, start: [UInt8] = [0xCF, 0xFA, 0xED, 0xFE], mode: Int = 0o755) throws -> URL {
        try (Data(start) + Data(repeating: 7, count: 60)).write(to: url)
        try chmod(url, mode)
        return url
    }

    /// Two folder paths under `base` that Claude Code would keep under one Keychain name: started with either,
    /// the SHA-256 of the path it is given starts with the same eight hex digits. Ornetic starts it with the
    /// standard form of the path, which has no leading `/private` once the folder exists.
    static func pathsWithOneStoreName(under base: URL) throws -> (String, String) {
        let given = base.path.hasPrefix("/private/") ? String(base.path.dropFirst("/private".count)) : base.path
        var seen: [UInt32: Int] = [:]
        seen.reserveCapacity(1 << 18)
        for n in 0..<4_000_000 {
            let start = SHA256.hash(data: Data((given + "/c\(n)").utf8)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            if let first = seen[start] { return (base.path + "/c\(first)", base.path + "/c\(n)") }
            seen[start] = n
        }
        throw Machine.Unreadable()
    }

    // MARK: The reference

    /// A reference is captured from the list and the folder itself, field by field.
    @Test func aReferenceCarriesEveryField() throws {
        let m = try Machine()
        let dir = try m.folder(".claude_work")
        m.add("work", .claude, at: dir)
        let ref = try Probe.capture(slug: "work", m.deps)
        let identity = try FileOps.directoryIdentity(dir.path)
        #expect(ref == AccountRef(slug: "work", tool: .claude, isDefault: false, recordedPath: dir.path,
                                  realPath: dir.path, folder: identity))
        #expect(Probe.check(ref, m.deps) == .same)

        // The default account takes its tool's default folder, and that one may be reached through a link.
        let real = try m.folder("codex-real")
        let standard = m.home.appendingPathComponent(".codex")
        try Self.link(standard, to: real)
        m.add("codex", .codex, at: nil)
        let byDefault = try Probe.capture(slug: "codex", m.deps)
        let realIdentity = try FileOps.directoryIdentity(real.path)
        #expect(byDefault == AccountRef(slug: "codex", tool: .codex, isDefault: true, recordedPath: standard.path,
                                        realPath: real.path, folder: realIdentity))
        #expect(Probe.check(byDefault, m.deps) == .same)
        #expect(Probe.check(ref, m.deps) == .same)
    }

    /// No reference comes from a slug nobody carries, from a list that can't be read, or from a folder that
    /// can't be resolved.
    @Test func captureRefusesWhatItCannotResolve() throws {
        let m = try Machine()
        #expect(throws: Probe.Refusal.gone) { try Probe.capture(slug: "work", m.deps) }

        m.add("work", .claude, at: m.home.appendingPathComponent("missing"))
        #expect(throws: Probe.Refusal.unusable(.pathFails)) { try Probe.capture(slug: "work", m.deps) }

        let file = m.home.appendingPathComponent("a-file")
        try Self.write("x", file)
        m.entries { $0 = [] }
        m.add("work", .claude, at: file)
        #expect(throws: Probe.Refusal.unusable(.notADirectory)) { try Probe.capture(slug: "work", m.deps) }

        let one = try m.folder("one"), two = try m.folder("two")
        m.entries { $0 = [] }
        m.add("work", .claude, at: one)
        m.add("work", .codex, at: two)
        #expect(throws: Probe.Refusal.unusable(.slugNotUnique)) { try Probe.capture(slug: "work", m.deps) }

        // A list that can't be read is never an empty list.
        m.failRegistry(true)
        #expect(throws: Probe.Refusal.unusable(.registryUnreadable)) { try Probe.capture(slug: "work", m.deps) }
        #expect(throws: Probe.Refusal.unusable(.registryUnreadable)) { try Probe.capture(slug: "nobody", m.deps) }

        // A folder that can't be opened.
        m.failRegistry(false)
        let locked = try m.sole("locked", at: one)
        try Self.chmod(one, 0)
        defer { try? Self.chmod(one, 0o700) }
        #expect(throws: Probe.Refusal.unusable(.pathFails)) { try Probe.capture(slug: "locked", m.deps) }
        #expect(Probe.check(locked, m.deps) == .unusable(.pathFails))
    }

    /// Every field of the reference a press carries is compared with the account as it is now.
    @Test func everyFieldOfTheReferenceIsCompared() throws {
        let m = try Machine()
        let ref = try m.account("work")
        let other = try m.account("other")
        #expect(Probe.check(ref, m.deps) == .same)
        #expect(Probe.check(other, m.deps) == .same)

        var differing: [AccountRef] = []
        var r = ref; r.slug = "nobody"; differing.append(r)
        r = ref; r.slug = "other"; differing.append(r)
        r = ref; r.tool = .codex; differing.append(r)
        r = ref; r.isDefault = true; differing.append(r)
        r = ref; r.recordedPath = other.recordedPath; differing.append(r)
        r = ref; r.recordedPath += "/"; differing.append(r)
        r = ref; r.realPath = other.realPath; differing.append(r)
        r = ref; r.folder = other.folder; differing.append(r)
        r = ref; r.folder = DirIdentity(device: ref.folder.device &+ 1, inode: ref.folder.inode); differing.append(r)
        r = ref; r.folder = DirIdentity(device: ref.folder.device, inode: ref.folder.inode &+ 1); differing.append(r)
        for r in differing {
            #expect(Probe.check(r, m.deps) == .changed, "\(r)")
        }
        #expect(Probe.check(ref, m.deps) == .same)
    }

    /// A slug that has come to mean another folder is refused, and so is one whose account is gone.
    @Test func aReusedSlugWithAnotherFolderIsRefused() throws {
        let m = try Machine()
        let ref = try m.account("work")
        let elsewhere = try m.folder("elsewhere")
        #expect(Probe.check(ref, m.deps) == .same)

        // A second account now carries the slug, so the slug no longer says which account is meant.
        m.add("work", .codex, at: elsewhere)
        #expect(Probe.check(ref, m.deps) == .unusable(.slugNotUnique))
        m.entries { $0.removeLast() }
        #expect(Probe.check(ref, m.deps) == .same)

        // The list now gives the slug to another folder.
        m.entries { $0[0].path = elsewhere.path }
        #expect(Probe.check(ref, m.deps) == .changed)

        // Another folder that isn't there is still another account, not a broken one.
        let nowhere = m.home.appendingPathComponent("nowhere").path
        m.entries { $0[0].path = nowhere }
        #expect(Probe.check(ref, m.deps) == .changed)

        // The slug now means the default account.
        try m.folder(".claude")
        m.entries { $0[0].path = nil }
        #expect(Probe.check(ref, m.deps) == .changed)

        // The slug now belongs to the other tool, in the same folder.
        m.entries { $0[0].path = ref.recordedPath; $0[0].tool = .codex }
        #expect(Probe.check(ref, m.deps) == .changed)
        m.entries { $0[0].tool = .claude }
        #expect(Probe.check(ref, m.deps) == .same)

        // The same path, but another folder: the old one was moved away and a new one made in its place.
        let replacement = try m.folder("replacement")
        let old = URL(fileURLWithPath: ref.realPath)
        try FileManager.default.moveItem(at: old, to: m.home.appendingPathComponent("moved-away"))
        try FileManager.default.moveItem(at: replacement, to: old)
        #expect(Probe.check(ref, m.deps) == .changed)
        let fresh = try Probe.capture(slug: "work", m.deps)
        #expect(fresh.recordedPath == ref.recordedPath)
        #expect(fresh.realPath == ref.realPath)
        #expect(fresh.folder != ref.folder)
        #expect(Probe.check(fresh, m.deps) == .same)

        // The account is gone from the list.
        m.entries { $0 = [] }
        #expect(Probe.check(fresh, m.deps) == .changed)

        // The list can't be read: that is an unusable target, not a missing account.
        m.failRegistry(true)
        #expect(Probe.check(fresh, m.deps) == .unusable(.registryUnreadable))
    }

    // MARK: The target check

    /// A non-default account recorded under a path that goes through a link is refused.
    @Test func aPathThroughALinkIsRefused() throws {
        let m = try Machine()
        let real = try m.folder("real")
        let alias = m.home.appendingPathComponent("alias")
        try Self.link(alias, to: real)

        let linked = try m.sole("work", at: alias)
        #expect(linked.recordedPath == alias.path)
        #expect(linked.realPath == real.path)
        #expect(Probe.check(linked, m.deps) == .unusable(.recordedPathDiffers))

        // The link is in the middle of the path.
        try FileManager.default.createDirectory(at: real.appendingPathComponent("inner"), withIntermediateDirectories: true)
        let inner = try m.sole("work", .codex, at: alias.appendingPathComponent("inner"))
        #expect(inner.realPath == real.appendingPathComponent("inner").path)
        #expect(Probe.check(inner, m.deps) == .unusable(.recordedPathDiffers))

        // Not a link, but still not the real path.
        let dotted = try m.sole("work", at: URL(fileURLWithPath: real.path + "/inner/.."))
        #expect(dotted.realPath == real.path)
        #expect(Probe.check(dotted, m.deps) == .unusable(.recordedPathDiffers))

        // The real path itself is fine.
        let direct = try m.sole("work", at: real)
        #expect(Probe.check(direct, m.deps) == .same)
    }

    /// A folder that is Ornetic's data folder, holds it, or is the same folder under another name is refused.
    @Test func theDataFolderIsRefused() throws {
        let m = try Machine()

        // It is the data folder.
        let same = try m.sole("work", at: m.data)
        #expect(Probe.check(same, m.deps) == .unusable(.dataFolder))

        // It holds the data folder, directly or further up.
        let parent = try m.sole("work", .codex, at: m.data.deletingLastPathComponent())
        #expect(Probe.check(parent, m.deps) == .unusable(.dataFolder))
        let home = try m.sole("work", at: m.home)
        #expect(Probe.check(home, m.deps) == .unusable(.dataFolder))

        // The same folder under another name: the default folder is a link to the data folder.
        try Self.link(m.home.appendingPathComponent(".claude"), to: m.data)
        let byDefault = try m.sole("default", at: nil)
        #expect(byDefault.recordedPath != byDefault.realPath)
        #expect(Probe.check(byDefault, m.deps) == .unusable(.dataFolder))

        // The same folder under another name: the data folder is named through a link.
        let account = try m.folder("account")
        let named = m.home.appendingPathComponent("data-by-link")
        try Self.link(named, to: account)
        m.dataFolder = named
        let viaLink = try m.sole("work", at: account)
        #expect(Probe.check(viaLink, m.deps) == .unusable(.dataFolder))

        // The data folder doesn't exist yet, and would be made inside the account's folder.
        m.dataFolder = account.appendingPathComponent("Not/Yet")
        #expect(Probe.check(viaLink, m.deps) == .unusable(.dataFolder))

        // A data folder somewhere else, there or not, leaves the account alone.
        m.dataFolder = m.home.appendingPathComponent("Somewhere/Else")
        #expect(Probe.check(viaLink, m.deps) == .same)
        m.dataFolder = m.data
        #expect(Probe.check(viaLink, m.deps) == .same)
    }

    /// The data folder check compares folders by device and inode as well as by path.
    @Test func theDataFolderIsKnownByDeviceAndInodeToo() throws {
        let m = try Machine()
        let unrelated = try m.folder("unrelated")
        let dataIdentity = try FileOps.directoryIdentity(m.data.path)
        let parentIdentity = try FileOps.directoryIdentity(m.data.deletingLastPathComponent().path)
        let unrelatedIdentity = try FileOps.directoryIdentity(unrelated.path)

        #expect(Probe.holdsDataFolder(realPath: "/another/name", folder: dataIdentity, dataFolder: m.data))
        #expect(Probe.holdsDataFolder(realPath: "/another/name", folder: parentIdentity, dataFolder: m.data))
        #expect(Probe.holdsDataFolder(realPath: m.data.path, folder: unrelatedIdentity, dataFolder: m.data))
        #expect(Probe.holdsDataFolder(realPath: m.home.path, folder: unrelatedIdentity, dataFolder: m.data))
        #expect(!Probe.holdsDataFolder(realPath: unrelated.path, folder: unrelatedIdentity, dataFolder: m.data))

        // A data folder that can't be looked at counts as held.
        let locked = try m.folder("locked")
        try FileManager.default.createDirectory(at: locked.appendingPathComponent("Data"), withIntermediateDirectories: true)
        try Self.chmod(locked, 0)
        defer { try? Self.chmod(locked, 0o700) }
        #expect(Probe.holdsDataFolder(realPath: unrelated.path, folder: unrelatedIdentity,
                                      dataFolder: locked.appendingPathComponent("Data")))
    }

    /// Two accounts that resolve to one folder are both refused.
    @Test func twoAccountsInOneFolderAreRefused() throws {
        let m = try Machine()
        let dir = try m.folder("shared")
        let apart = try m.folder("apart")

        m.add("one", .claude, at: dir)
        m.add("two", .claude, at: dir)
        let one = try Probe.capture(slug: "one", m.deps)
        let two = try Probe.capture(slug: "two", m.deps)
        #expect(Probe.check(one, m.deps) == .unusable(.sharedFolder))
        #expect(Probe.check(two, m.deps) == .unusable(.sharedFolder))

        // Another tool's account counts, and so does a hidden one.
        m.entries { $0[1] = Registry.Entry(path: dir.path, slug: "two", hidden: true, tool: .codex) }
        #expect(Probe.check(one, m.deps) == .unusable(.sharedFolder))

        // The other account reaches the folder through a link.
        let alias = m.home.appendingPathComponent("alias")
        try Self.link(alias, to: dir)
        m.entries { $0[1] = Registry.Entry(path: alias.path, slug: "two") }
        #expect(Probe.check(one, m.deps) == .unusable(.sharedFolder))

        // The other account is the default one, and its folder is a link to this folder.
        try Self.link(m.home.appendingPathComponent(".claude"), to: dir)
        m.entries { $0[1] = Registry.Entry(path: nil, slug: "default") }
        let byDefault = try Probe.capture(slug: "default", m.deps)
        #expect(Probe.check(one, m.deps) == .unusable(.sharedFolder))
        #expect(Probe.check(byDefault, m.deps) == .unusable(.sharedFolder))

        // An account in a folder of its own is no trouble, and neither is one whose folder is exactly missing.
        m.entries { $0[1] = Registry.Entry(path: apart.path, slug: "two") }
        #expect(Probe.check(one, m.deps) == .same)
        m.entries { $0[1] = Registry.Entry(path: m.home.appendingPathComponent("gone").path, slug: "two") }
        #expect(Probe.check(one, m.deps) == .same)

        // One whose folder can't be looked at might be this folder.
        let locked = try m.folder("locked")
        try FileManager.default.createDirectory(at: locked.appendingPathComponent("inside"), withIntermediateDirectories: true)
        m.entries { $0[1] = Registry.Entry(path: locked.appendingPathComponent("inside").path, slug: "two") }
        #expect(Probe.check(one, m.deps) == .same)
        try Self.chmod(locked, 0)
        defer { try? Self.chmod(locked, 0o700) }
        #expect(Probe.check(one, m.deps) == .unusable(.sharedFolder))
    }

    /// Two accounts in different folders whose logins would go under one Keychain name are both refused.
    @Test func twoAccountsWithOneStoreNameAreRefused() throws {
        let m = try Machine()
        let (first, second) = try Self.pathsWithOneStoreName(under: m.home)
        try #require(first != second)
        for path in [first, second] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        m.add("one", .claude, at: URL(fileURLWithPath: first))
        m.add("two", .claude, at: URL(fileURLWithPath: second))
        let one = try Probe.capture(slug: "one", m.deps)
        let two = try Probe.capture(slug: "two", m.deps)

        // Different folders, and the name Claude Code itself would use is the same for both.
        #expect(one.folder != two.folder)
        let names = [first, second].map {
            Identity(slug: "x", dir: URL(fileURLWithPath: $0), isDefault: false, displayName: "X").keychainService
        }
        #expect(names[0] == names[1])
        #expect(Probe.storeName(one) == Probe.storeName(two))

        #expect(Probe.check(one, m.deps) == .unusable(.sharedStoreName))
        #expect(Probe.check(two, m.deps) == .unusable(.sharedStoreName))

        // Codex names its entry another way, so the same two folders don't share a name there.
        m.entries { $0[1].tool = .codex }
        #expect(Probe.check(one, m.deps) == .same)

        // The other folder need not exist for the name to be shared.
        m.entries { $0[1].tool = .claude }
        try FileManager.default.removeItem(atPath: second)
        #expect(Probe.check(one, m.deps) == .unusable(.sharedStoreName))
    }

    // MARK: Store names

    /// The Keychain names are the ones the CLIs use: Claude Code's from the folder path it is started with,
    /// Codex's from the folder's strict real path.
    @Test func storeNamesAreTheOnesTheCLIsUse() throws {
        let m = try Machine()
        try m.folder(".claude")
        m.add("default", .claude, at: nil)
        let byDefault = try Probe.capture(slug: "default", m.deps)
        #expect(Probe.storeName(byDefault) == Probe.StoreName(service: "Claude Code-credentials", account: nil))

        // Claude Code: named after the text it is started with, which is the account's folder as `Identity` has it.
        let work = try m.account("work", .claude)
        let workIdentity = Identity(slug: "work", dir: URL(fileURLWithPath: work.recordedPath), isDefault: false, displayName: "Work")
        let started = try #require(workIdentity.configDirEnv)
        #expect(Probe.startPath(work.recordedPath) == started)
        let workHex = SHA256.hash(data: Data(started.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(Probe.storeName(work) == Probe.StoreName(service: "Claude Code-credentials-" + workHex.prefix(8), account: nil))
        #expect(Probe.storeName(work)?.service == workIdentity.keychainService)
        #expect(Probe.storeName(work)?.account == workIdentity.keychainAccount)

        // Another spelling of the same folder gives another name, so every spelling is compared.
        let spelled = Probe.storeNames(tool: .claude, isDefault: false, recordedPath: work.recordedPath, realPath: work.realPath)
        #expect(spelled.contains(Probe.StoreName(service: workIdentity.keychainService, account: nil)))
        for path in [work.recordedPath, started, "/private" + started] {
            let hex = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
            #expect(spelled.contains(Probe.StoreName(service: "Claude Code-credentials-" + hex.prefix(8), account: nil)), "\(path)")
        }
        #expect(Probe.storeNames(tool: .claude, isDefault: true, recordedPath: work.recordedPath, realPath: nil)
            == [Probe.StoreName(service: "Claude Code-credentials", account: nil)])
        #expect(Probe.storeNames(tool: .antigravity, isDefault: false, recordedPath: work.recordedPath, realPath: nil).isEmpty)

        // Codex: the default account reached through a link is named after the real folder, not the link.
        let real = try m.folder("codex-real")
        try Self.link(m.home.appendingPathComponent(".codex"), to: real)
        m.add("codex", .codex, at: nil)
        let codex = try Probe.capture(slug: "codex", m.deps)
        let realHex = SHA256.hash(data: Data(real.path.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(Probe.storeName(codex) == Probe.StoreName(service: "Codex Auth", account: "cli|" + realHex.prefix(16)))
        let codexIdentity = Identity(slug: "codex", dir: m.home.appendingPathComponent(".codex"), isDefault: true,
                                     displayName: "Codex", tool: .codex)
        #expect(Probe.storeName(codex)?.service == codexIdentity.keychainService)
        #expect(Probe.storeName(codex)?.account == codexIdentity.keychainAccount)

        // Antigravity keeps no login Ornetic asks about.
        try m.folder(".gemini/config")
        m.add("agy", .antigravity, at: nil)
        let agy = try Probe.capture(slug: "agy", m.deps)
        #expect(Probe.storeName(agy) == nil)
    }

    // MARK: Store names, against values from outside this code

    /// Made-up folder paths. Their letters are written as code points, so the Unicode form of this file's
    /// own text cannot change them: one of plain letters, one with an accented letter as one code point
    /// (composed), and the same with the letter and its accent as two (decomposed).
    static let plainPath = "/Users/pat/Accounts/claude-work"
    static let composedPath = "/Users/pat/Accounts/caf\u{E9}-work"
    static let decomposedPath = "/Users/pat/Accounts/cafe\u{301}-work"
    /// A path whose three forms are three runs of bytes: as recorded it has the accent apart and an ohm sign,
    /// composed the sign becomes a Greek omega and the accent joins its letter, decomposed only the sign changes.
    static let ohmPath = "/Users/pat/Accounts/cafe\u{301}-\u{2126}"
    static let ohmComposed = "/Users/pat/Accounts/caf\u{E9}-\u{3A9}"
    static let ohmDecomposed = "/Users/pat/Accounts/cafe\u{301}-\u{3A9}"

    static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }
    static func hex(_ text: String) -> String { text.utf8.map { String(format: "%02x", $0) }.joined() }

    /// A reference written by hand, for a folder that is never looked at.
    static func named(_ tool: Identity.Tool, isDefault: Bool = false, at path: String) -> AccountRef {
        AccountRef(slug: "work", tool: tool, isDefault: isDefault, recordedPath: path, realPath: path,
                   folder: DirIdentity(device: 1, inode: 2))
    }

    /// The names against values worked out outside this code. Each hash below is the SHA-256 of the path's
    /// UTF-8 bytes as `printf '%s' "‹path›" | shasum -a 256` gave it, with the bytes of the accented letter
    /// spelled out for `printf`. The first expectations show that the texts here are those same bytes.
    @Test func storeNamesMatchHashesTakenOutsideThisCode() throws {
        #expect(Self.hex(Self.plainPath) == "2f55736572732f7061742f4163636f756e74732f636c617564652d776f726b")
        #expect(Self.hex(Self.composedPath) == "2f55736572732f7061742f4163636f756e74732f636166c3a92d776f726b")
        #expect(Self.hex(Self.decomposedPath) == "2f55736572732f7061742f4163636f756e74732f63616665cc812d776f726b")
        #expect(Hashing.sha256Hex(Self.plainPath) == "681b5b82b572ff4e67b1310497088020ff3f95edb0327c73f941899c1c56da76")
        #expect(Hashing.sha256Hex(Self.composedPath) == "9b80b44f9297562ab2e8733a827f023b434a59f0c535f6f259c90fdf393e81a3")
        #expect(Hashing.sha256Hex(Self.decomposedPath) == "bf3158a3f3dae475a5c2dc812903057fa097b664235ad0cc75a12b6d63c36274")

        let expected: [(path: String, claude: String, codex: String)] = [
            (Self.plainPath, "Claude Code-credentials-681b5b82", "cli|681b5b82b572ff4e"),
            (Self.composedPath, "Claude Code-credentials-9b80b44f", "cli|9b80b44f9297562a"),
            (Self.decomposedPath, "Claude Code-credentials-bf3158a3", "cli|bf3158a3f3dae475"),
        ]
        for item in expected {
            // Claude Code: the first eight letters of the hash of the path it is started with. The real path
            // has no part in it.
            #expect(Probe.storeName(tool: .claude, isDefault: false, startPath: item.path, realPath: "/elsewhere")
                == Probe.StoreName(service: item.claude, account: nil), "\(Self.hex(item.path))")
            // Codex: the first sixteen letters of the hash of the real path. The start path has no part in it.
            #expect(Probe.storeName(tool: .codex, isDefault: false, startPath: "/elsewhere", realPath: item.path)
                == Probe.StoreName(service: "Codex Auth", account: item.codex), "\(Self.hex(item.path))")
            // Codex, through a reference: the real path's bytes are hashed as they are.
            #expect(Probe.storeName(Self.named(.codex, at: item.path))
                == Probe.StoreName(service: "Codex Auth", account: item.codex), "\(Self.hex(item.path))")
            #expect(Probe.storeName(Self.named(.codex, isDefault: true, at: item.path))
                == Probe.StoreName(service: "Codex Auth", account: item.codex), "\(Self.hex(item.path))")
            // The default account of Claude Code's has the name without a hash, wherever its folder is.
            #expect(Probe.storeName(Self.named(.claude, isDefault: true, at: item.path))
                == Probe.StoreName(service: "Claude Code-credentials", account: nil))
        }

        // Claude Code, through a reference: the hash is of the start path. A path of plain letters and one
        // recorded decomposed are started with the bytes they were recorded with.
        #expect(Self.bytes(Probe.startPath(Self.plainPath)) == Self.bytes(Self.plainPath))
        #expect(Self.bytes(Probe.startPath(Self.decomposedPath)) == Self.bytes(Self.decomposedPath))
        #expect(Probe.storeName(Self.named(.claude, at: Self.plainPath))?.service == "Claude Code-credentials-681b5b82")
        #expect(Probe.storeName(Self.named(.claude, at: Self.decomposedPath))?.service == "Claude Code-credentials-bf3158a3")
        // A path recorded composed is not: the system's standard form of a file path takes the accent apart,
        // so the tool is started with the decomposed bytes and the name is the decomposed one. The name is
        // checked against whichever of the two forms the system gave.
        let started = Self.bytes(Probe.startPath(Self.composedPath))
        #expect(started == Self.bytes(Self.composedPath) || started == Self.bytes(Self.decomposedPath))
        #expect(Probe.storeName(Self.named(.claude, at: Self.composedPath))?.service
            == (started == Self.bytes(Self.composedPath) ? "Claude Code-credentials-9b80b44f" : "Claude Code-credentials-bf3158a3"))
    }

    /// The composed and the decomposed form of one path are equal texts to Swift, and one member of a set of
    /// texts, while their bytes and so their hashes differ. That is why the forms are kept in a list.
    @Test func twoUnicodeFormsOfAPathAreEqualTextsWithDifferentHashes() {
        #expect(Self.composedPath == Self.decomposedPath)
        #expect(Set([Self.composedPath, Self.decomposedPath]).count == 1)
        #expect(Self.bytes(Self.composedPath) != Self.bytes(Self.decomposedPath))
        #expect(Hashing.sha256Hex(Self.composedPath) != Hashing.sha256Hex(Self.decomposedPath))
        #expect(Hashing.sha256Hex(Self.composedPath).prefix(8) != Hashing.sha256Hex(Self.decomposedPath).prefix(8))

        // The three forms of a path, in order: as it is, composed, decomposed.
        #expect(Probe.unicodeForms(Self.plainPath).map(Self.bytes) == Array(repeating: Self.bytes(Self.plainPath), count: 3))
        for path in [Self.composedPath, Self.decomposedPath] {
            #expect(Probe.unicodeForms(path).map(Self.bytes)
                == [Self.bytes(path), Self.bytes(Self.composedPath), Self.bytes(Self.decomposedPath)])
        }
        #expect(Probe.unicodeForms(Self.ohmPath).map(Self.bytes)
            == [Self.bytes(Self.ohmPath), Self.bytes(Self.ohmComposed), Self.bytes(Self.ohmDecomposed)])
        #expect(Set(Probe.unicodeForms(Self.ohmPath).map(Self.bytes)).count == 3)
    }

    // MARK: The names the Keychain is asked under

    static func services(_ ref: AccountRef) -> [String] { Probe.askedNames(ref).map(\.service) }

    /// The default account of Claude Code's is asked about under the two names as they are.
    @Test func theDefaultAccountIsAskedUnderTheTwoNamesAsTheyAre() throws {
        for path in [Self.plainPath, Self.composedPath, Self.decomposedPath, Self.ohmPath] {
            let ref = Self.named(.claude, isDefault: true, at: path)
            #expect(Probe.askedNames(ref) == [Probe.StoreName(service: "Claude Code-credentials", account: nil),
                                              Probe.StoreName(service: "Claude Code", account: nil)])
            #expect(Probe.askedNames(ref).first == Probe.storeName(ref))
            let m = try Machine()
            m.keychainOtherwise(.error(-50))
            for name in Probe.askedNames(ref) { m.keychain(name, .notFound) }
            #expect(Probe.keychainEntry(ref, m.deps) == .notThere)
            #expect(m.asked == ["Claude Code-credentials|-", "Claude Code|-"])
        }
    }

    /// An account in a folder of plain letters is asked about under two names: the three forms of its path are
    /// the same bytes.
    @Test func aPathOfPlainLettersIsAskedUnderTwoNames() throws {
        let ref = Self.named(.claude, at: Self.plainPath)
        #expect(Self.services(ref) == ["Claude Code-credentials-681b5b82", "Claude Code-681b5b82"])
        #expect(Probe.askedNames(ref).filter { $0.account != nil }.isEmpty)
        #expect(Probe.askedNames(ref).first == Probe.storeName(ref))
        let m = try Machine()
        m.keychainOtherwise(.error(-50))
        for name in Probe.askedNames(ref) { m.keychain(name, .notFound) }
        #expect(Probe.keychainEntry(ref, m.deps) == .notThere)
        #expect(m.asked == ["Claude Code-credentials-681b5b82|-", "Claude Code-681b5b82|-"])
    }

    /// An account whose path has an accented letter, recorded decomposed, is asked about under four names: both
    /// names with the hash of the path as recorded, and both with the hash of its composed form.
    @Test func aPathWithAnAccentIsAskedUnderFourNames() throws {
        let four = ["Claude Code-credentials-bf3158a3", "Claude Code-credentials-9b80b44f",
                    "Claude Code-bf3158a3", "Claude Code-9b80b44f"]
        let ref = Self.named(.claude, at: Self.decomposedPath)
        #expect(Self.services(ref) == four)
        #expect(Probe.askedNames(ref).filter { $0.account != nil }.isEmpty)
        #expect(Probe.askedNames(ref).first == Probe.storeName(ref))
        let m = try Machine()
        m.keychainOtherwise(.error(-50))
        for name in Probe.askedNames(ref) { m.keychain(name, .notFound) }
        #expect(Probe.keychainEntry(ref, m.deps) == .notThere)
        #expect(m.asked == four.map { $0 + "|-" })

        // Recorded composed, the same four are asked, whichever form the tool is started with; the first is
        // still the name a login is known to go under.
        let composed = Self.named(.claude, at: Self.composedPath)
        #expect(Self.services(composed).count == 4)
        #expect(Set(Self.services(composed)) == Set(four))
        #expect(Probe.askedNames(composed).first == Probe.storeName(composed))
        #expect(Self.services(composed).prefix(2).filter { !$0.hasPrefix("Claude Code-credentials-") }.isEmpty)

        // A path whose three forms all differ is asked about under six names.
        #expect(Self.bytes(Probe.startPath(Self.ohmPath)) == Self.bytes(Self.ohmPath))
        #expect(Self.services(Self.named(.claude, at: Self.ohmPath)) == [
            "Claude Code-credentials-94c6c262", "Claude Code-credentials-5f0e83a6", "Claude Code-credentials-7bd826d6",
            "Claude Code-94c6c262", "Claude Code-5f0e83a6", "Claude Code-7bd826d6",
        ])
    }

    /// The accounts the next tests ask about: the default one, one of plain letters, one with an accent and
    /// one whose three forms all differ. Two, two, four and six names.
    static let askedAbout: [AccountRef] = [
        named(.claude, isDefault: true, at: plainPath), named(.claude, at: plainPath),
        named(.claude, at: decomposedPath), named(.claude, at: ohmPath),
    ]

    /// Tells the Keychain what to say about each of an account's names, asks about the account, and gives
    /// the answer with the names that were asked. Any name outside the list is an error.
    static func ask(_ ref: AccountRef, _ says: [KeychainProbe.Lookup]) throws -> (answer: Probe.Answer, asked: [String]) {
        let m = try Machine()
        let names = Probe.askedNames(ref)
        try #require(names.count == says.count)
        m.keychainOtherwise(.error(-50))
        for (name, lookup) in zip(names, says) { m.keychain(name, lookup) }
        let answer = Probe.keychainEntry(ref, m.deps)
        return (answer, m.asked)
    }

    /// An entry under any one of the names alone is "there", and nothing is asked after it.
    @Test func anEntryUnderAnyOneNameIsThere() throws {
        #expect(Self.askedAbout.map { Probe.askedNames($0).count } == [2, 2, 4, 6])
        for ref in Self.askedAbout {
            let keys = Probe.askedNames(ref).map { Machine.key($0.service, $0.account) }
            for position in keys.indices {
                var says = Array(repeating: KeychainProbe.Lookup.notFound, count: keys.count)
                says[position] = .found
                let result = try Self.ask(ref, says)
                #expect(result.answer == .there, "\(keys[position])")
                #expect(result.asked == Array(keys.prefix(position + 1)), "\(keys[position])")
            }
        }
    }

    /// Nothing found and one name that could not be asked about, whichever it is: "can't tell", never "not
    /// there". Every name was asked.
    @Test func anErrorUnderAnyOneNameIsCantTell() throws {
        for ref in Self.askedAbout {
            let keys = Probe.askedNames(ref).map { Machine.key($0.service, $0.account) }
            for position in keys.indices {
                for status in [OSStatus(-25308), -25293, -50] {
                    var says = Array(repeating: KeychainProbe.Lookup.notFound, count: keys.count)
                    says[position] = .error(status)
                    let result = try Self.ask(ref, says)
                    #expect(result.answer == .cantTell, "\(keys[position]) \(status)")
                    #expect(result.asked == keys, "\(keys[position]) \(status)")
                }
            }
            // Every name an error: the same.
            let result = try Self.ask(ref, Array(repeating: .error(-25308), count: keys.count))
            #expect(result.answer == .cantTell)
            #expect(result.asked == keys)
        }
    }

    /// An entry under one name and an error under another, in either order: "there". A found entry is a
    /// login whatever the other names say.
    @Test func anEntryUnderOneNameAndAnErrorUnderAnotherIsThere() throws {
        for ref in Self.askedAbout {
            let keys = Probe.askedNames(ref).map { Machine.key($0.service, $0.account) }
            for found in keys.indices {
                for failed in keys.indices where failed != found {
                    var says = Array(repeating: KeychainProbe.Lookup.notFound, count: keys.count)
                    says[found] = .found
                    says[failed] = .error(-25308)
                    let result = try Self.ask(ref, says)
                    #expect(result.answer == .there, "\(keys[found]) \(keys[failed])")
                    #expect(result.asked == Array(keys.prefix(found + 1)), "\(keys[found]) \(keys[failed])")
                }
            }
        }
    }

    /// No entry under any of the names: "not there", and every name was asked, once, in order.
    @Test func noEntryUnderAnyNameIsNotThere() throws {
        for ref in Self.askedAbout {
            let keys = Probe.askedNames(ref).map { Machine.key($0.service, $0.account) }
            let result = try Self.ask(ref, Array(repeating: .notFound, count: keys.count))
            #expect(result.answer == .notThere)
            #expect(result.asked == keys)
            #expect(Set(result.asked).count == keys.count)
        }
    }

    /// Codex is asked about under its one name and account, whatever its path looks like and whatever the
    /// answer is.
    @Test func codexIsStillAskedUnderItsOneName() throws {
        let expected: [(path: String, key: String)] = [
            (Self.plainPath, "Codex Auth|cli|681b5b82b572ff4e"),
            (Self.composedPath, "Codex Auth|cli|9b80b44f9297562a"),
            (Self.decomposedPath, "Codex Auth|cli|bf3158a3f3dae475"),
        ]
        for item in expected {
            for isDefault in [false, true] {
                let ref = Self.named(.codex, isDefault: isDefault, at: item.path)
                let own = try #require(Probe.storeName(ref))
                #expect(Probe.askedNames(ref) == [own])
                let answers: [(KeychainProbe.Lookup, Probe.Answer)] = [
                    (.found, .there), (.notFound, .notThere), (.error(-25308), .cantTell),
                ]
                for (lookup, answer) in answers {
                    let result = try Self.ask(ref, [lookup])
                    #expect(result.answer == answer, "\(item.key)")
                    #expect(result.asked == [item.key], "\(item.key)")
                }
            }
        }
        // A tool with no name is asked about under none.
        #expect(Probe.askedNames(Self.named(.antigravity, at: Self.plainPath)).isEmpty)
        #expect(Probe.askedNames(Self.named(.antigravity, isDefault: true, at: Self.decomposedPath)).isEmpty)
    }

    /// The whole reading of an account of Claude Code's whose only entry is under one of the other names, the
    /// composed one or the one without `-credentials` among them, is "has a login" and never "no login". An
    /// error under one of them is "can't tell". The folders are real, one of plain letters and one with an
    /// accent.
    @Test func aLoginUnderAnyOfTheNamesIsNeverReadAsNoLogin() throws {
        for (folder, count) in [(".claude_work", 2), (".claude_caf\u{E9}", 4)] {
            let m = try Machine()
            let ref = try m.sole("work", .claude, at: try m.folder(folder))
            #expect(Probe.check(ref, m.deps) == .same)
            let names = Probe.askedNames(ref)
            #expect(names.count == count, "\(folder)")
            #expect(names.first == Probe.storeName(ref))

            // The names, worked out here from the bytes of each form of the folder's path.
            func eight(_ path: String) -> String {
                String(SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8))
            }
            // The tool is started with the standard form of the path, which names the temporary folder
            // without `/private` in front. The home folder's own path is plain letters.
            let home = Probe.startPath(m.home.path)
            #expect(home.utf8.filter { $0 > 127 }.isEmpty)
            let forms = count == 2 ? [home + "/.claude_work"]
                : [home + "/.claude_caf\u{E9}", home + "/.claude_cafe\u{301}"]
            let wanted = forms.flatMap { ["Claude Code-credentials-" + eight($0), "Claude Code-" + eight($0)] }
            #expect(Set(names.map(\.service)) == Set(wanted), "\(folder)")
            #expect(Set(wanted).count == count, "\(folder)")

            // Nothing under any name: no login.
            m.keychainOtherwise(.error(-50))
            for name in names { m.keychain(name, .notFound) }
            #expect(Probe.evidence(ref, m.deps) == Probe.Evidence(keychain: .notThere, file: .notThere, settings: .plain))
            #expect(Probe.evidence(ref, m.deps).state == .noLogin)

            for name in names {
                // Only this name holds an entry.
                m.keychain(name, .found)
                var evidence = Probe.evidence(ref, m.deps)
                #expect(evidence == Probe.Evidence(keychain: .there, file: .notThere, settings: .plain), "\(name.service)")
                #expect(evidence.state == .hasLogin, "\(name.service)")
                #expect(Probe.reading(ref, m.deps).evidence?.state == .hasLogin, "\(name.service)")
                // Only this name could not be asked about.
                m.keychain(name, .error(-25308))
                evidence = Probe.evidence(ref, m.deps)
                #expect(evidence == Probe.Evidence(keychain: .cantTell, file: .notThere, settings: .plain), "\(name.service)")
                #expect(evidence.state == .cantTell, "\(name.service)")
                m.keychain(name, .notFound)
            }
            #expect(Probe.evidence(ref, m.deps).state == .noLogin)
        }
    }

    /// The target check compares the names of both Unicode forms for Claude Code, because both are asked
    /// about: two accounts whose folder paths differ only in that form share a name. Every name asked under
    /// the first of the two bases is among the names compared. Codex's names are of the bytes as they are.
    @Test func theTargetCheckComparesTheNamesOfBothUnicodeForms() throws {
        let composed = Probe.storeNames(tool: .claude, isDefault: false, recordedPath: Self.composedPath, realPath: nil)
        let decomposed = Probe.storeNames(tool: .claude, isDefault: false, recordedPath: Self.decomposedPath, realPath: nil)
        for names in [composed, decomposed] {
            #expect(names.contains(Probe.StoreName(service: "Claude Code-credentials-9b80b44f", account: nil)))
            #expect(names.contains(Probe.StoreName(service: "Claude Code-credentials-bf3158a3", account: nil)))
        }
        #expect(!composed.isDisjoint(with: decomposed))
        #expect(composed == decomposed)
        // The two spellings, each with and without `/private` in front.
        #expect(composed.count == 4)

        for path in [Self.plainPath, Self.composedPath, Self.decomposedPath, Self.ohmPath] {
            let ref = Self.named(.claude, at: path)
            let compared = Probe.storeNames(tool: .claude, isDefault: false, recordedPath: path, realPath: path)
            let own = try #require(Probe.storeName(ref))
            #expect(compared.contains(own), "\(own.service)")
            for name in Probe.askedNames(ref) where name.service.hasPrefix("Claude Code-credentials-") {
                #expect(compared.contains(name), "\(name.service)")
            }
        }
        let ohm = Probe.storeNames(tool: .claude, isDefault: false, recordedPath: Self.ohmPath, realPath: nil)
        for eight in ["94c6c262", "5f0e83a6", "7bd826d6"] {
            #expect(ohm.contains(Probe.StoreName(service: "Claude Code-credentials-" + eight, account: nil)), "\(eight)")
        }

        // A path of plain letters gives what it gave before: itself, with and without `/private` in front.
        #expect(Probe.storeNames(tool: .claude, isDefault: false, recordedPath: Self.plainPath, realPath: Self.plainPath).count == 2)
        #expect(Probe.storeNames(tool: .codex, isDefault: false, recordedPath: Self.plainPath, realPath: Self.plainPath).count == 2)

        // Codex: no other form is added. A path recorded decomposed never gives the composed name.
        let codex = Probe.storeNames(tool: .codex, isDefault: false, recordedPath: Self.decomposedPath, realPath: Self.decomposedPath)
        #expect(codex.contains(Probe.StoreName(service: "Codex Auth", account: "cli|bf3158a3f3dae475")))
        #expect(!codex.contains(Probe.StoreName(service: "Codex Auth", account: "cli|9b80b44f9297562a")))
        #expect(codex.count == 2)
        // Recorded composed, the name of the bytes as recorded is there, with the one of the path it is started with.
        let recorded = Probe.storeNames(tool: .codex, isDefault: false, recordedPath: Self.composedPath, realPath: nil)
        #expect(recorded.contains(Probe.StoreName(service: "Codex Auth", account: "cli|9b80b44f9297562a")))
    }

    // MARK: Stores

    /// The login file: missing, a regular file, a link, two hard links, another owner, an unreadable folder.
    @Test func loginFileAnswers() throws {
        for tool in [Identity.Tool.claude, .codex] {
            let m = try Machine()
            let ref = try m.account("work", tool)
            let dir = URL(fileURLWithPath: ref.realPath)
            let file = dir.appendingPathComponent(Self.loginName(tool))
            let outside = try m.folder("outside")
            defer { try? Self.chmod(dir, 0o700) }

            // Missing. The other tool's login file doesn't count for this one.
            #expect(Probe.loginFile(ref, m.deps) == .notThere)
            let othersFile = dir.appendingPathComponent(Self.loginName(tool == .codex ? .claude : .codex))
            try Self.write("{}", othersFile)
            #expect(Probe.loginFile(ref, m.deps) == .notThere)
            try Self.remove(othersFile)

            // A regular file, owned by you, with one hard link. It is never opened: it answers "there" even
            // when nobody may read it.
            try Self.write("a login", file)
            try Self.chmod(file, 0)
            #expect(Probe.loginFile(ref, m.deps) == .there)

            // Another owner.
            m.owner = getuid() + 1
            #expect(Probe.loginFile(ref, m.deps) == .cantTell)
            m.owner = getuid()
            #expect(Probe.loginFile(ref, m.deps) == .there)

            // Two hard links.
            let second = outside.appendingPathComponent("second")
            try Self.hardLink(second, to: file)
            #expect(Probe.loginFile(ref, m.deps) == .cantTell)
            try Self.remove(second)
            #expect(Probe.loginFile(ref, m.deps) == .there)

            // A link, to a regular file or to nothing.
            try Self.remove(file)
            let target = outside.appendingPathComponent("target")
            try Self.write("a login", target)
            try Self.link(file, to: target)
            #expect(Probe.loginFile(ref, m.deps) == .cantTell)
            try Self.remove(file)
            try Self.link(file, to: outside.appendingPathComponent("nothing"))
            #expect(Probe.loginFile(ref, m.deps) == .cantTell)
            try Self.remove(file)

            // A folder under the file's name.
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            #expect(Probe.loginFile(ref, m.deps) == .cantTell)
            try Self.remove(file)
            #expect(Probe.loginFile(ref, m.deps) == .notThere)

            // The folder isn't the one the reference names any more.
            var stale = ref
            stale.folder = DirIdentity(device: ref.folder.device, inode: ref.folder.inode &+ 1)
            #expect(Probe.loginFile(stale, m.deps) == .cantTell)

            // An unreadable folder, with the file missing and with it there: neither can be told.
            for present in [false, true] {
                if present { try Self.write("a login", file) }
                for mode in [0, 0o600, 0o300] {
                    try Self.chmod(dir, mode)
                    #expect(Probe.loginFile(ref, m.deps) == .cantTell, "\(tool) \(present) \(mode)")
                    try Self.chmod(dir, 0o700)
                }
                #expect(Probe.loginFile(ref, m.deps) == (present ? .there : .notThere))
            }
        }
    }

    /// The Keychain entry is asked about by its exact names, through the injected lookup: found, not found, or
    /// an error. Codex has one name; Claude Code, in a folder of plain letters, has two.
    @Test func keychainAnswersComeFromTheLookup() throws {
        for tool in [Identity.Tool.claude, .codex] {
            let m = try Machine()
            let ref = try m.account("work", tool)
            let name = try #require(Probe.storeName(ref))
            let names = Probe.askedNames(ref)
            #expect(names.first == name)
            #expect(names.count == (tool == .claude ? 2 : 1))
            let keys = names.map { Machine.key($0.service, $0.account) }
            // Any name outside the list gets an error, so a wrong name can't pass for an exact answer.
            m.keychainOtherwise(.error(-50))
            for other in names.dropFirst() { m.keychain(other, .notFound) }

            m.keychain(name, .notFound)
            #expect(Probe.keychainEntry(ref, m.deps) == .notThere)
            m.keychain(name, .found)
            #expect(Probe.keychainEntry(ref, m.deps) == .there)
            for status in [OSStatus(-25308), -25293, -128, -25291, 1] {
                m.keychain(name, .error(status))
                #expect(Probe.keychainEntry(ref, m.deps) == .cantTell, "\(status)")
            }
            // Every name is asked each time, but for the time the first one was found: nothing is asked after it.
            #expect(m.asked == keys + [keys[0]] + Array(repeating: keys, count: 5).flatMap { $0 })
            if tool == .codex { #expect(m.asked == Array(repeating: Machine.key(name.service, name.account), count: 7)) }
        }

        // No name to ask about: can't tell, and nothing is asked.
        let m = try Machine()
        try m.folder(".gemini/config")
        let agy = try m.sole("agy", .antigravity, at: nil)
        m.keychainOtherwise(.notFound)
        #expect(Probe.keychainEntry(agy, m.deps) == .cantTell)
        #expect(Probe.loginFile(agy, m.deps) == .cantTell)
        #expect(Probe.settings(agy, m.deps) == .cantTell)
        #expect(Probe.evidence(agy, m.deps) == .unknown)
        #expect(m.asked.isEmpty)
    }

    /// The three-valued lookup: only the system's "item not found" is "not found".
    @Test func onlyItemNotFoundIsNotFound() {
        #expect(KeychainProbe.lookup(status: 0) == .found)
        #expect(KeychainProbe.lookup(status: -25300) == .notFound)
        for status in [OSStatus(-25308), -25293, -25291, -25299, -128, -50, -4, 1, -25301] {
            #expect(KeychainProbe.lookup(status: status) == .error(status))
        }
    }

    // MARK: Settings

    /// Settings that name nothing about logging in are plain, and so is no settings file at all.
    @Test func ordinarySettingsArePlain() throws {
        let m = try Machine()
        let claude = try m.account("work", .claude)
        let json = URL(fileURLWithPath: claude.realPath).appendingPathComponent("settings.json")
        #expect(Probe.settings(claude, m.deps) == .plain)
        for text in ["{}", " {\n} \n", #"{"model":"opus","includeCoAuthoredBy":false,"permissions":{"allow":["Bash(ls)"]},"hooks":{},"statusLine":{"type":"command"}}"#] {
            try Self.write(text, json)
            #expect(Probe.settings(claude, m.deps) == .plain, "\(text)")
        }

        let codex = try m.account("code", .codex)
        let toml = URL(fileURLWithPath: codex.realPath).appendingPathComponent("config.toml")
        #expect(Probe.settings(codex, m.deps) == .plain)
        for text in ["", "# nothing\n", "model = \"gpt-5\"\napproval_policy = \"on-request\"\n\n[sandbox_workspace_write]\nnetwork_access = true\n\n[mcp_servers.docs]\ncommand = \"npx\"\n"] {
            try Self.write(text, toml)
            #expect(Probe.settings(codex, m.deps) == .plain, "\(text)")
        }

        // The other tool's settings file in the folder is not this tool's settings.
        try Self.write(#"{"apiKeyHelper":"x"}"#, URL(fileURLWithPath: codex.realPath).appendingPathComponent("settings.json"))
        #expect(Probe.settings(codex, m.deps) == .plain)
        try Self.write("profile = \"x\"\n", URL(fileURLWithPath: claude.realPath).appendingPathComponent("config.toml"))
        #expect(Probe.settings(claude, m.deps) == .plain)
    }

    /// Claude Code: an API key, a key helper, an auth token, a custom base address, a forced login method or
    /// organisation, or a cloud-provider switch makes the settings special.
    @Test func claudeSettingsThatChangeTheLoginAreSpecial() throws {
        let m = try Machine()
        let ref = try m.account("work", .claude)
        let json = URL(fileURLWithPath: ref.realPath).appendingPathComponent("settings.json")
        let special = [
            #"{"apiKeyHelper":"/bin/key"}"#,
            #"{"env":{"ANTHROPIC_API_KEY":"k"}}"#,
            #"{"env":{"ANTHROPIC_AUTH_TOKEN":"t"}}"#,
            #"{"env":{"ANTHROPIC_BASE_URL":"https://example.invalid"}}"#,
            #"{"env":{"CLAUDE_CODE_USE_BEDROCK":"1"}}"#,
            #"{"env":{"CLAUDE_CODE_USE_VERTEX":"1"}}"#,
            #"{"forceLoginMethod":"console"}"#,
            #"{"forceLoginOrgUUID":"00000000-0000-0000-0000-000000000000"}"#,
            #"{"awsAuthRefresh":"aws sso login"}"#,
            #"{"awsCredentialExport":"x"}"#,
            #"{"gcpAuthRefresh":"x"}"#,
            #"{"model":"opus","apiKeyHelper":null}"#,
            #"{"anthropicApiKey":"k"}"#,
            #"{"customBaseUrl":"https://example.invalid"}"#,
            #"{"someOAuthThing":true}"#,
        ]
        for text in special {
            try Self.write(text, json)
            #expect(Probe.settings(ref, m.deps) == .special, "\(text)")
        }
        // Every name in the list is enough on its own, whatever its value.
        for key in Probe.claudeKeys {
            try Self.write("{\"\(key)\":false}", json)
            #expect(Probe.settings(ref, m.deps) == .special, "\(key)")
        }
        try Self.write(#"{"model":"opus"}"#, json)
        #expect(Probe.settings(ref, m.deps) == .plain)
    }

    /// Codex: a credential store (any value), a profile, a custom provider or base address, or a forced login
    /// method or workspace makes the settings special.
    @Test func codexSettingsThatChangeTheLoginAreSpecial() throws {
        let m = try Machine()
        let ref = try m.account("code", .codex)
        let toml = URL(fileURLWithPath: ref.realPath).appendingPathComponent("config.toml")
        let special = [
            "cli_auth_credentials_store = \"file\"\n",
            "cli_auth_credentials_store = \"keyring\"\n",
            "cli_auth_credentials_store = \"auto\"\n",
            "profile = \"work\"\n",
            "[profiles.work]\nmodel = \"gpt-5\"\n",
            "model_provider = \"azure\"\n",
            "[model_providers.azure]\nname = \"Azure\"\nbase_url = \"https://example.invalid\"\n",
            "chatgpt_base_url = \"https://example.invalid\"\n",
            "openai_base_url = \"https://example.invalid\"\n",
            "forced_login_method = \"chatgpt\"\n",
            "forced_chatgpt_workspace_id = \"w\"\n",
            "model = \"gpt-5\"\nforced_login_method = \"api\"\n",
            "mcp_oauth_credentials_store = \"file\"\n",
        ]
        for text in special {
            try Self.write(text, toml)
            #expect(Probe.settings(ref, m.deps) == .special, "\(text)")
        }
        for key in Probe.codexKeys {
            try Self.write("\(key) = false\n", toml)
            #expect(Probe.settings(ref, m.deps) == .special, "\(key)")
        }
        try Self.write("model = \"gpt-5\"\n", toml)
        #expect(Probe.settings(ref, m.deps) == .plain)
    }

    /// A hint counts only where a word starts, so a common name that holds one by accident stays ordinary.
    @Test func aHintCountsOnlyWhereAWordStarts() {
        let hints = ["oauth", "apikey", "baseurl"]
        let holding = ["oauth", "OAuth", "someOAuthThing", "mcp_oauth_store", "MCP-OAUTH", "anthropicApiKey",
                       "ANTHROPIC_API_KEY", "api_key", "apiKeyHelper", "custom.base-url", "baseURL"]
        for name in holding {
            #expect(Probe.hinted(name, hints), "\(name)")
        }
        for name in ["includeCoAuthoredBy", "coauthored_by", "", "_", "apike", "keyapi", "rapikey", "database_urls"] {
            #expect(!Probe.hinted(name, hints), "\(name)")
        }
    }

    /// Settings that can't be read or parsed are "can't tell", never plain.
    @Test func settingsThatCannotBeParsedAreCantTell() throws {
        let m = try Machine()
        let claude = try m.account("work", .claude)
        let json = URL(fileURLWithPath: claude.realPath).appendingPathComponent("settings.json")
        let broken = ["", "{", "[]", "\"text\"", "// note\n{}", "{} {}", "{'model':'opus'}", "{model:1}", #"{"a":01}"#,
                      #"{"model":"opus",}"#, #"{"a":[1,2,]}"#, "{\"a\":{\"b\":1 ,\n }}", #"{"a":"]","b":[1, ]}"#,
                      "{\"a\":1}\u{0}"]
        for text in broken {
            try Self.write(text, json)
            #expect(Probe.settings(claude, m.deps) == .cantTell, "\(text)")
        }
        // A comma and a bracket inside a text are not a list that ends in a comma.
        for text in [#"{"a":",}","b":",]"}"#, #"{"a":"\",}"}"#, #"{"a":[1,2],"b":{}}"#] {
            try Self.write(text, json)
            #expect(Probe.settings(claude, m.deps) == .plain, "\(text)")
        }
        // The same object in UTF-16 is not what the CLI reads.
        try #require(#"{"model":"opus"}"#.data(using: .utf16LittleEndian)).write(to: json)
        #expect(Probe.settings(claude, m.deps) == .cantTell)
        try Data([0x7B, 0x22, 0xFF, 0xFE, 0x22, 0x3A, 0x31, 0x7D]).write(to: json)
        #expect(Probe.settings(claude, m.deps) == .cantTell)

        // Longer than the probe reads.
        try (Data("{}".utf8) + Data(repeating: 0x20, count: Probe.maxSettingsBytes)).write(to: json)
        #expect(Probe.settings(claude, m.deps) == .cantTell)

        // Not a file.
        try Self.remove(json)
        try FileManager.default.createDirectory(at: json, withIntermediateDirectories: false)
        #expect(Probe.settings(claude, m.deps) == .cantTell)
        try Self.remove(json)

        // Not readable, or not yours.
        try Self.write("{}", json)
        #expect(Probe.settings(claude, m.deps) == .plain)
        try Self.chmod(json, 0)
        #expect(Probe.settings(claude, m.deps) == .cantTell)
        try Self.chmod(json, 0o600)
        m.owner = getuid() + 1
        #expect(Probe.settings(claude, m.deps) == .cantTell)
        m.owner = getuid()
        #expect(Probe.settings(claude, m.deps) == .plain)

        // The list of accounts can't be read, so no file can be shown not to be a login file.
        m.failRegistry(true)
        #expect(Probe.settings(claude, m.deps) == .cantTell)
        m.failRegistry(false)

        let codex = try m.account("code", .codex)
        let toml = URL(fileURLWithPath: codex.realPath).appendingPathComponent("config.toml")
        for text in ["= 1\n", "model = \n", "[unclosed\n", "model = \"a\"\nmodel = \"b\"\n"] {
            try Self.write(text, toml)
            #expect(Probe.settings(codex, m.deps) == .cantTell, "\(text)")
        }

        // Not a file: a pipe under the settings' name would read as empty, and empty settings are plain.
        try Self.remove(toml)
        #expect(mkfifo(toml.path, 0o600) == 0)
        #expect(Probe.settings(codex, m.deps) == .cantTell)
        try Self.remove(toml)

        // An unreadable folder.
        try Self.write("model = \"gpt-5\"\n", toml)
        #expect(Probe.settings(codex, m.deps) == .plain)
        let dir = URL(fileURLWithPath: codex.realPath)
        try Self.chmod(dir, 0)
        defer { try? Self.chmod(dir, 0o700) }
        #expect(Probe.settings(codex, m.deps) == .cantTell)
    }

    /// A settings file that is a link to a shared file is resolved first, then read.
    @Test func settingsThroughALinkAreResolvedFirst() throws {
        for tool in [Identity.Tool.claude, .codex] {
            let m = try Machine()
            let ref = try m.account("work", tool)
            let name = Self.settingsName(tool)
            let settings = URL(fileURLWithPath: ref.realPath).appendingPathComponent(name)
            let shared = try m.folder("Shared").appendingPathComponent(name)
            let plain = tool == .codex ? "model = \"gpt-5\"\n" : #"{"model":"opus"}"#
            let special = tool == .codex ? "profile = \"work\"\n" : #"{"apiKeyHelper":"/bin/key"}"#

            try Self.write(plain, shared)
            try Self.link(settings, to: shared)
            #expect(Probe.settings(ref, m.deps) == .plain)
            try Self.write(special, shared)
            #expect(Probe.settings(ref, m.deps) == .special)

            // A link to a link is resolved all the way.
            let hop = m.home.appendingPathComponent("hop")
            try Self.link(hop, to: shared)
            try Self.remove(settings)
            try Self.link(settings, to: hop)
            #expect(Probe.settings(ref, m.deps) == .special)

            // A link to nothing, or to a folder, can't be told.
            try Self.remove(shared)
            #expect(Probe.settings(ref, m.deps) == .cantTell)
            try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
            #expect(Probe.settings(ref, m.deps) == .cantTell)
        }
    }

    /// A settings file with two hard links is never read: what it says, plain or special, doesn't come through.
    @Test func settingsWithTwoHardLinksAreNeverRead() throws {
        for tool in [Identity.Tool.claude, .codex] {
            let plain = tool == .codex ? "model = \"gpt-5\"\n" : #"{"model":"opus"}"#
            let special = tool == .codex ? "profile = \"work\"\n" : #"{"apiKeyHelper":"/bin/key"}"#
            for text in [plain, special] {
                let expected: Probe.Settings = text == plain ? .plain : .special

                // The file in the folder has a second name somewhere else.
                let m = try Machine()
                let ref = try m.account("work", tool)
                let settings = URL(fileURLWithPath: ref.realPath).appendingPathComponent(Self.settingsName(tool))
                let second = try m.folder("outside").appendingPathComponent("second-name")
                try Self.write(text, settings)
                #expect(Probe.settings(ref, m.deps) == expected)
                try Self.hardLink(second, to: settings)
                #expect(Probe.settings(ref, m.deps) == .cantTell)
                try Self.remove(second)
                #expect(Probe.settings(ref, m.deps) == expected)

                // The shared file a link leads to has a second name.
                let shared = try m.folder("Shared").appendingPathComponent(Self.settingsName(tool))
                try Self.remove(settings)
                try Self.write(text, shared)
                try Self.link(settings, to: shared)
                #expect(Probe.settings(ref, m.deps) == expected)
                try Self.hardLink(second, to: shared)
                #expect(Probe.settings(ref, m.deps) == .cantTell)
            }
        }
    }

    /// A settings link that leads to a file named like a login file is never read.
    @Test func settingsNamedLikeALoginFileAreNeverRead() throws {
        for tool in [Identity.Tool.claude, .codex] {
            let plain = tool == .codex ? "model = \"gpt-5\"\n" : #"{"model":"opus"}"#
            let special = tool == .codex ? "profile = \"work\"\n" : #"{"apiKeyHelper":"/bin/key"}"#
            for text in [plain, special] {
                let expected: Probe.Settings = text == plain ? .plain : .special
                let m = try Machine()
                let ref = try m.account("work", tool)
                let settings = URL(fileURLWithPath: ref.realPath).appendingPathComponent(Self.settingsName(tool))
                // Not an account's folder: only the name gives the file away.
                let elsewhere = try m.folder("elsewhere")

                let ordinary = elsewhere.appendingPathComponent("ordinary.json")
                try Self.write(text, ordinary)
                try Self.link(settings, to: ordinary)
                #expect(Probe.settings(ref, m.deps) == expected)

                for name in ["auth.json", ".credentials.json", "Auth.JSON", ".CREDENTIALS.json"] {
                    let named = elsewhere.appendingPathComponent(name)
                    try Self.write(text, named)
                    try Self.remove(settings)
                    try Self.link(settings, to: named)
                    #expect(Probe.settings(ref, m.deps) == .cantTell, "\(tool) \(name)")
                    try Self.remove(named)
                }
            }
        }
    }

    /// A settings link that leads to the very file some account's login file is, by device and inode, is
    /// never read.
    @Test func settingsThatAreALoginFileAreNeverRead() throws {
        for tool in [Identity.Tool.claude, .codex] {
            let plain = tool == .codex ? "model = \"gpt-5\"\n" : #"{"model":"opus"}"#
            let special = tool == .codex ? "profile = \"work\"\n" : #"{"apiKeyHelper":"/bin/key"}"#
            for text in [plain, special] {
                let expected: Probe.Settings = text == plain ? .plain : .special
                let m = try Machine()
                let ref = try m.account("work", tool)
                let other = try m.account("other", tool == .codex ? .claude : .codex)
                let settings = URL(fileURLWithPath: ref.realPath).appendingPathComponent(Self.settingsName(tool))
                let store = try m.folder("store")
                let shared = store.appendingPathComponent("one-file")
                let apart = store.appendingPathComponent("another-file")
                try Self.write(text, shared)
                try Self.write(text, apart)
                try Self.link(settings, to: shared)
                #expect(Probe.settings(ref, m.deps) == expected)

                // Another account's login file, under either tool's name, is a link to the same file.
                for name in ["auth.json", ".credentials.json"] {
                    let login = URL(fileURLWithPath: other.realPath).appendingPathComponent(name)
                    try Self.link(login, to: apart)
                    #expect(Probe.settings(ref, m.deps) == expected, "\(tool) \(name)")
                    try Self.remove(login)
                    try Self.link(login, to: shared)
                    #expect(Probe.settings(ref, m.deps) == .cantTell, "\(tool) \(name)")
                    try Self.remove(login)
                }

                // This account's own login file is.
                let own = URL(fileURLWithPath: ref.realPath).appendingPathComponent(Self.loginName(tool))
                try Self.link(own, to: shared)
                #expect(Probe.settings(ref, m.deps) == .cantTell)
                try Self.remove(own)
                #expect(Probe.settings(ref, m.deps) == expected)

                // An account's folder that can't be looked at: no file can be shown not to be its login file.
                let dir = URL(fileURLWithPath: other.realPath)
                try Self.chmod(dir, 0)
                defer { try? Self.chmod(dir, 0o700) }
                #expect(Probe.settings(ref, m.deps) == .cantTell)
                try Self.chmod(dir, 0o700)
            }
        }
    }

    /// A policy location that exists makes the settings special, whatever the settings file says.
    @Test func aPolicyLocationMakesSettingsSpecial() throws {
        let m = try Machine()
        let policies = try m.folder("policy")
        let claude = try m.account("work", .claude)
        let codex = try m.account("code", .codex)
        let claudeDir = URL(fileURLWithPath: claude.realPath)
        let codexDir = URL(fileURLWithPath: codex.realPath)
        let managed = policies.appendingPathComponent("managed.plist")
        let folder = policies.appendingPathComponent("ClaudeCode")
        let system = policies.appendingPathComponent("etc/codex/config.toml")
        let requirements = policies.appendingPathComponent("etc/codex/requirements.toml")
        m.policy = [.claude: [managed, folder], .codex: [system, requirements]]
        try FileManager.default.createDirectory(at: system.deletingLastPathComponent(), withIntermediateDirectories: true)

        // None exists.
        #expect(Probe.settings(claude, m.deps) == .plain)
        #expect(Probe.settings(codex, m.deps) == .plain)

        // Claude Code's: a file, an empty folder, a link to nothing. Codex is not touched by them.
        try Self.write("x", managed)
        #expect(Probe.settings(claude, m.deps) == .special)
        #expect(Probe.settings(codex, m.deps) == .plain)
        try Self.remove(managed)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(Probe.settings(claude, m.deps) == .special)
        try Self.remove(folder)
        try Self.link(folder, to: policies.appendingPathComponent("nothing"))
        #expect(Probe.settings(claude, m.deps) == .special)
        try Self.remove(folder)
        #expect(Probe.settings(claude, m.deps) == .plain)

        // Claude Code's remote settings, kept inside the account's folder.
        let remote = claudeDir.appendingPathComponent("remote-settings.json")
        try Self.write("{}", remote)
        #expect(Probe.settings(claude, m.deps) == .special)
        try Self.remove(remote)
        #expect(Probe.settings(claude, m.deps) == .plain)

        // Codex's system layers. Claude Code is not touched by them.
        for layer in [system, requirements] {
            try Self.write("", layer)
            #expect(Probe.settings(codex, m.deps) == .special)
            #expect(Probe.settings(claude, m.deps) == .plain)
            try Self.remove(layer)
            #expect(Probe.settings(codex, m.deps) == .plain)
        }

        // Codex's cloud settings, kept inside the account's folder.
        for name in ["cloud-config-bundle-cache.json", "managed-config-acme.json", "managed-config-.json"] {
            let file = codexDir.appendingPathComponent(name)
            try Self.write("{}", file)
            #expect(Probe.settings(codex, m.deps) == .special, "\(name)")
            try Self.remove(file)
        }
        for name in ["managed-config-acme.txt", "my-managed-config-acme.json", "cloud-config.json"] {
            try Self.write("{}", codexDir.appendingPathComponent(name))
        }
        #expect(Probe.settings(codex, m.deps) == .plain)

        // A policy location wins over a plain settings file, and an unparseable one is still "can't tell".
        try Self.write("x", managed)
        try Self.write(#"{"model":"opus"}"#, claudeDir.appendingPathComponent("settings.json"))
        #expect(Probe.settings(claude, m.deps) == .special)
        try Self.write("{", claudeDir.appendingPathComponent("settings.json"))
        #expect(Probe.settings(claude, m.deps) == .cantTell)
        try Self.write("{}", claudeDir.appendingPathComponent("settings.json"))
        try Self.remove(managed)

        // A policy location that can't be looked at.
        let locked = try m.folder("locked")
        m.policy = [.claude: [locked.appendingPathComponent("managed.plist")], .codex: [locked.appendingPathComponent("config.toml")]]
        #expect(Probe.settings(claude, m.deps) == .plain)
        #expect(Probe.settings(codex, m.deps) == .plain)
        try Self.chmod(locked, 0)
        defer { try? Self.chmod(locked, 0o700) }
        #expect(Probe.settings(claude, m.deps) == .cantTell)
        #expect(Probe.settings(codex, m.deps) == .cantTell)
    }

    /// The folder of Anthropic profiles in the home folder is a policy location of Claude Code's, and of no
    /// other tool. It follows the home folder the environment names.
    @Test func theProfileFolderIsAPolicyLocationOfClaudeCodeOnly() throws {
        let home = try TestHome()
        let locations = Probe.Dependencies.policyLocations(home.env)
        let profiles = home.env.home.path + "/.config/anthropic"
        let claude = try #require(locations[.claude]).map(\.path)
        let codex = try #require(locations[.codex]).map(\.path)
        #expect(claude.filter { $0 == profiles }.count == 1)
        #expect(claude.last == profiles)
        #expect(!codex.contains(profiles))
        #expect(codex.filter { $0.contains("anthropic") }.isEmpty)
        #expect(locations[.antigravity] == nil)
        // What the live readers are given is this same list.
        #expect(Probe.Dependencies.live(home.env).policy == locations)

        // Another home, another folder: it is never the real home's.
        let other = try TestHome()
        let theirs = try #require(Probe.Dependencies.policyLocations(other.env)[.claude]).map(\.path)
        #expect(theirs.contains(other.env.home.path + "/.config/anthropic"))
        #expect(!theirs.contains(profiles))
        #expect(!claude.contains(NSHomeDirectory() + "/.config/anthropic"))
    }

    /// While the folder of Anthropic profiles exists, an account of Claude Code's without a login reads
    /// "special settings". Without the folder it reads as before, and an account of Codex's is never touched.
    @Test func theProfileFolderMakesAClaudeAccountsSettingsSpecial() throws {
        let m = try Machine()
        let claude = try m.account("work", .claude)
        let codex = try m.account("code", .codex)
        var env = PDEnvironment(home: m.home, appSupport: m.data)
        env.codexSystemConfig = env.home.appendingPathComponent("etc/codex/config.toml")
        env.grokSystemConfig = env.home.appendingPathComponent("etc/grok/config.toml")
        // Only the places under the throwaway home are kept, so nothing here depends on this Mac. The
        // environment names that home in its standard form, without `/private` in front; it is the same folder.
        m.policy = Probe.Dependencies.policyLocations(env).mapValues { list in
            list.filter { $0.path.hasPrefix(env.home.path + "/") }
        }
        let profiles = env.home.appendingPathComponent(".config/anthropic")
        #expect(try FileOps.strictRealPath(env.home) == m.home.path)
        #expect(m.policy[.claude]?.map(\.path) == [profiles.path])
        #expect(m.policy[.codex]?.count == 3)
        let none = Probe.Evidence(keychain: .notThere, file: .notThere, settings: .plain)
        let special = Probe.Evidence(keychain: .notThere, file: .notThere, settings: .special)

        // Absent, and with only the folder above it: as before.
        #expect(Probe.settings(claude, m.deps) == .plain)
        #expect(Probe.evidence(claude, m.deps) == none)
        try m.folder(".config")
        #expect(Probe.settings(claude, m.deps) == .plain)
        #expect(Probe.evidence(claude, m.deps).state == .noLogin)
        try m.folder(".config/other")
        #expect(Probe.settings(claude, m.deps) == .plain)

        // Present, even empty: it is asked about by name and never opened.
        try m.folder(".config/anthropic")
        #expect(Probe.settings(claude, m.deps) == .special)
        #expect(Probe.evidence(claude, m.deps) == special)
        #expect(Probe.evidence(claude, m.deps).state == .specialSettings)
        #expect(Probe.settings(codex, m.deps) == .plain)
        #expect(Probe.evidence(codex, m.deps) == none)
        #expect(Probe.evidence(codex, m.deps).state == .noLogin)

        // A login of the account's own still comes first.
        let name = try #require(Probe.storeName(claude))
        m.keychain(name, .found)
        #expect(Probe.evidence(claude, m.deps).state == .hasLogin)
        m.keychain(name, .notFound)
        #expect(Probe.evidence(claude, m.deps).state == .specialSettings)

        // Gone again: as before.
        try Self.remove(profiles)
        #expect(Probe.settings(claude, m.deps) == .plain)
        #expect(Probe.evidence(claude, m.deps).state == .noLogin)

        // A file or a link to nothing under that name counts too.
        try Self.write("x", profiles)
        #expect(Probe.settings(claude, m.deps) == .special)
        #expect(Probe.settings(codex, m.deps) == .plain)
        try Self.remove(profiles)
        try Self.link(profiles, to: m.home.appendingPathComponent("nothing"))
        #expect(Probe.settings(claude, m.deps) == .special)
        try Self.remove(profiles)
        #expect(Probe.settings(claude, m.deps) == .plain)

        // When the folder above it can't be looked into, nothing can be told, and that is not "no login".
        let above = m.home.appendingPathComponent(".config")
        try Self.chmod(above, 0)
        defer { try? Self.chmod(above, 0o700) }
        #expect(Probe.settings(claude, m.deps) == .cantTell)
        #expect(Probe.evidence(claude, m.deps).state == .cantTell)
        #expect(Probe.settings(codex, m.deps) == .plain)
        #expect(Probe.evidence(codex, m.deps).state == .noLogin)
    }

    // MARK: The real machine's readers

    /// The live readers point at the real places. Nothing is looked up here.
    @Test func theLiveReadersPointAtTheRealPlaces() throws {
        let home = try TestHome()
        let deps = Probe.Dependencies.live(home.env)
        #expect(deps.owner == getuid())
        #expect(deps.limit == 5)
        #expect(deps.dataFolder == home.env.appSupport)
        #expect(deps.defaultFolders == [.claude: home.env.defaultFolder, .codex: home.env.defaultCodexHome,
                                        .grok: home.env.defaultGrokHome,
                                        .antigravity: home.env.defaultAntigravityHome])
        #expect(deps.cli(.claude) == home.env.claudePath)
        #expect(deps.cli(.codex) == home.env.codexCommand)
        #expect(deps.cli(.grok) == home.env.grokCommand)
        #expect(deps.cli(.antigravity) == nil)

        let claude = try #require(deps.policy[.claude]).map(\.path)
        #expect(claude == ["/Library/Managed Preferences/com.anthropic.claudecode.plist",
                           "/Library/Managed Preferences/\(NSUserName())/com.anthropic.claudecode.plist",
                           "/Library/Application Support/ClaudeCode",
                           home.env.home.path + "/.config/anthropic"])
        let codex = try #require(deps.policy[.codex]).map(\.path)
        let etc = home.env.codexSystemConfig.deletingLastPathComponent()
        #expect(codex == [home.env.codexSystemConfig.path,
                          etc.appendingPathComponent("requirements.toml").path,
                          etc.appendingPathComponent("managed_config.toml").path,
                          "/Library/Managed Preferences/com.openai.codex.plist",
                          "/Library/Managed Preferences/\(NSUserName())/com.openai.codex.plist"])
        let grok = try #require(deps.policy[.grok]).map(\.path)
        let grokEtc = home.env.grokSystemConfig.deletingLastPathComponent()
        #expect(grok == [home.env.grokSystemConfig.path,
                         grokEtc.appendingPathComponent("requirements.toml").path,
                         grokEtc.appendingPathComponent("managed_config.toml").path,
                         "/Library/Managed Preferences/ai.x.grok.plist",
                         "/Library/Managed Preferences/\(NSUserName())/ai.x.grok.plist"])
        #expect(deps.policy[.antigravity] == nil)

        // With no list on disk the read fails: it is not an empty list.
        #expect(throws: (any Error).self) { try deps.registry() }
        var registry = Registry()
        registry.entries = [Registry.Entry(path: "/somewhere", slug: "work")]
        try registry.save(home.env)
        #expect(try deps.registry().entries == registry.entries)
    }

    /// The strict read of the list fails where the ordinary one comes back empty.
    @Test func theStrictListReadFailsRatherThanComeBackEmpty() throws {
        let home = try TestHome()
        let file = home.env.registryFile
        #expect(throws: (any Error).self) { try Registry.loadStrict(home.env) }
        #expect(Registry.load(home.env).entries.isEmpty)

        for text in ["", "{not json", "[]", #"{"version":1}"#, #"{"entries":[]}"#, #"{"version":2,"entries":[]}"#,
                     #"{"version":1,"entries":[{"path":"/x"}]}"#] {
            try Self.write(text, file)
            #expect(throws: (any Error).self, "\(text)") { try Registry.loadStrict(home.env) }
        }

        try Self.write(#"{"version":1,"entries":[{"path":"/x","slug":"work"},{"slug":"default","tool":"codex"}]}"#, file)
        let registry = try Registry.loadStrict(home.env)
        #expect(registry.entries.map(\.slug) == ["work", "default"])
        #expect(registry.entries.map(\.path) == ["/x", nil])
        #expect(registry.entries.map(\.tool) == [.claude, .codex])
    }

    // MARK: Evidence

    /// The four states in their priority order, for every mix of answers.
    @Test func theFourStatesInPriorityOrder() {
        for keychain in Probe.Answer.allCases {
            for file in Probe.Answer.allCases {
                for settings in Probe.Settings.allCases {
                    let evidence = Probe.Evidence(keychain: keychain, file: file, settings: settings)
                    let exact = keychain != .cantTell && file != .cantTell && settings != .cantTell
                    let expected: AccountLoginState
                    if keychain == .there || file == .there {
                        expected = .hasLogin
                    } else if !exact {
                        expected = .cantTell
                    } else if settings == .special {
                        expected = .specialSettings
                    } else {
                        expected = .noLogin
                    }
                    #expect(evidence.state == expected, "\(evidence)")
                    #expect(evidence.isExact == exact, "\(evidence)")
                }
            }
        }

        // The rows worth naming. A found entry comes first, but it doesn't make the other answers exact.
        let found = Probe.Evidence(keychain: .there, file: .cantTell, settings: .cantTell)
        #expect(found.state == .hasLogin)
        #expect(!found.isExact)
        #expect(Probe.Evidence(keychain: .cantTell, file: .there, settings: .special).state == .hasLogin)
        #expect(Probe.Evidence(keychain: .there, file: .notThere, settings: .special).state == .hasLogin)
        // An inexact answer comes before special settings.
        #expect(Probe.Evidence(keychain: .notThere, file: .cantTell, settings: .special).state == .cantTell)
        #expect(Probe.Evidence(keychain: .cantTell, file: .notThere, settings: .special).state == .cantTell)
        #expect(Probe.Evidence(keychain: .notThere, file: .notThere, settings: .cantTell).state == .cantTell)
        // Special settings come before "no login".
        #expect(Probe.Evidence(keychain: .notThere, file: .notThere, settings: .special).state == .specialSettings)
        let none = Probe.Evidence(keychain: .notThere, file: .notThere, settings: .plain)
        #expect(none.state == .noLogin)
        #expect(none.isExact)
        #expect(Probe.Evidence.unknown.state == .cantTell)
        #expect(!Probe.Evidence.unknown.isExact)
    }

    /// The three answers are gathered from the folder and the injected Keychain.
    @Test func evidenceIsGatheredFromBothStoresAndTheSettings() throws {
        for tool in [Identity.Tool.claude, .codex] {
            let m = try Machine()
            let ref = try m.account("work", tool)
            let name = try #require(Probe.storeName(ref))
            let dir = URL(fileURLWithPath: ref.realPath)
            let login = dir.appendingPathComponent(Self.loginName(tool))
            let settings = dir.appendingPathComponent(Self.settingsName(tool))
            m.keychainOtherwise(.error(-50))
            m.keychain(name, .notFound)
            // The other names an account of Claude Code's is asked under hold nothing.
            for other in Probe.askedNames(ref).dropFirst() { m.keychain(other, .notFound) }

            var evidence = Probe.evidence(ref, m.deps)
            #expect(evidence == Probe.Evidence(keychain: .notThere, file: .notThere, settings: .plain))
            #expect(evidence.state == .noLogin)

            try Self.write(tool == .codex ? "profile = \"work\"\n" : #"{"apiKeyHelper":"/bin/key"}"#, settings)
            evidence = Probe.evidence(ref, m.deps)
            #expect(evidence == Probe.Evidence(keychain: .notThere, file: .notThere, settings: .special))
            #expect(evidence.state == .specialSettings)

            m.keychain(name, .error(-25308))
            evidence = Probe.evidence(ref, m.deps)
            #expect(evidence == Probe.Evidence(keychain: .cantTell, file: .notThere, settings: .special))
            #expect(evidence.state == .cantTell)

            try Self.write("a login", login)
            evidence = Probe.evidence(ref, m.deps)
            #expect(evidence == Probe.Evidence(keychain: .cantTell, file: .there, settings: .special))
            #expect(evidence.state == .hasLogin)
            #expect(!evidence.isExact)

            try Self.remove(login)
            m.keychain(name, .found)
            evidence = Probe.evidence(ref, m.deps)
            #expect(evidence == Probe.Evidence(keychain: .there, file: .notThere, settings: .special))
            #expect(evidence.state == .hasLogin)
            #expect(evidence.isExact)
        }
    }

    /// A store that takes longer than the limit is "can't tell"; the other answers still come through.
    @Test func aSlowStoreIsCantTell() throws {
        let m = try Machine()
        let ref = try m.account("work", .claude)
        let name = try #require(Probe.storeName(ref))
        m.keychain(name, .notFound)
        #expect(Probe.evidence(ref, m.deps).state == .noLogin)

        // The lookup now hangs until the test lets it go, and would then say "found".
        let gate = DispatchSemaphore(value: 0)
        m.keychain(name, .found)
        m.holdKeychain(gate)
        m.limit = 1
        let started = Date()
        let evidence = Probe.evidence(ref, m.deps)
        let took = Date().timeIntervalSince(started)
        gate.signal()

        #expect(evidence == Probe.Evidence(keychain: .cantTell, file: .notThere, settings: .plain))
        #expect(evidence.state == .cantTell)
        #expect(!evidence.isExact)
        #expect(took >= 0.9)
        #expect(took < 30)
    }

    /// An answer that arrives after it was asked for is dropped for good.
    @Test func aLateAnswerIsDropped() {
        let late = Probe.Slot<Probe.Answer>()
        #expect(late.take(until: .now()) == nil)
        late.put(.there)
        #expect(late.take(until: .now() + 5) == nil)

        let onTime = Probe.Slot<Probe.Answer>()
        onTime.put(.notThere)
        #expect(onTime.take(until: .now() + 5) == .notThere)
    }

    /// At the deadline, an answer that hasn't arrived is "can't tell", whichever of the three it is.
    @Test func anAnswerThatHasNotArrivedIsCantTell() {
        #expect(Probe.gathered(keychain: .init(), file: .init(), settings: .init(), until: .now()) == .unknown)

        for missing in 0..<3 {
            let keychain = Probe.Slot<Probe.Answer>(), file = Probe.Slot<Probe.Answer>()
            let settings = Probe.Slot<Probe.Settings>()
            if missing != 0 { keychain.put(.notThere) }
            if missing != 1 { file.put(.notThere) }
            if missing != 2 { settings.put(.plain) }
            let evidence = Probe.gathered(keychain: keychain, file: file, settings: settings, until: .now())
            #expect(evidence.keychain == (missing == 0 ? .cantTell : .notThere))
            #expect(evidence.file == (missing == 1 ? .cantTell : .notThere))
            #expect(evidence.settings == (missing == 2 ? .cantTell : .plain))
            #expect(evidence.state == .cantTell)
            #expect(!evidence.isExact)
        }

        let keychain = Probe.Slot<Probe.Answer>(), file = Probe.Slot<Probe.Answer>()
        let settings = Probe.Slot<Probe.Settings>()
        keychain.put(.notThere)
        file.put(.notThere)
        settings.put(.plain)
        let evidence = Probe.gathered(keychain: keychain, file: file, settings: settings, until: .now())
        #expect(evidence == Probe.Evidence(keychain: .notThere, file: .notThere, settings: .plain))
        #expect(evidence.state == .noLogin)
    }

    /// The target check comes first: no store is read for a target that failed it.
    @Test func noStoreIsReadForAnUnusableTarget() throws {
        let m = try Machine()
        let ref = try m.account("work", .claude)
        let name = try #require(Probe.storeName(ref))
        m.keychain(name, .found)

        // The target is fine: the stores are read.
        var reading = Probe.reading(ref, m.deps)
        #expect(reading.target == .same)
        #expect(reading.evidence == Probe.Evidence(keychain: .there, file: .notThere, settings: .plain))
        #expect(m.asked.count == 1)

        // Another account shares the folder. The entry that would be found is never asked about.
        m.add("twin", .claude, at: URL(fileURLWithPath: ref.realPath))
        reading = Probe.reading(ref, m.deps)
        #expect(reading.target == .unusable(.sharedFolder))
        #expect(reading.evidence == nil)
        #expect(m.asked.count == 1)

        // The slug means another folder now.
        let elsewhere = try m.folder("elsewhere")
        m.entries { $0 = [Registry.Entry(path: elsewhere.path, slug: "work")] }
        reading = Probe.reading(ref, m.deps)
        #expect(reading.target == .changed)
        #expect(reading.evidence == nil)

        // The list can't be read.
        m.failRegistry(true)
        reading = Probe.reading(ref, m.deps)
        #expect(reading.target == .unusable(.registryUnreadable))
        #expect(reading.evidence == nil)
        #expect(m.asked.count == 1)
    }

    // MARK: Which program

    /// A native program file is identified by its real path, device, inode, size, time and SHA-256.
    @Test func aProgramFileIsIdentified() throws {
        let m = try Machine()
        let bin = try m.folder("bin")
        let program = try Self.makeProgram(bin.appendingPathComponent("claude"))
        let st = try Self.info(program)
        let identity = try #require(Probe.cliIdentity(at: program, m.deps))
        #expect(identity == CLIIdentity(
            realPath: program.path, device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino),
            size: Int64(st.st_size), modifiedSeconds: Int64(st.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(st.st_mtimespec.tv_nsec), sha256: try #require(Hashing.fileSHA256(program))))
        #expect(identity.size == 64)
        #expect(Probe.cliUnchanged(identity, at: program))

        // By tool, through the locator.
        m.cli = [.claude: program]
        #expect(Probe.cliIdentity(for: .claude, m.deps) == identity)
        #expect(Probe.cliUnchanged(identity, for: .claude, m.deps))
        #expect(Probe.cliIdentity(for: .codex, m.deps) == nil)
        #expect(!Probe.cliUnchanged(identity, for: .codex, m.deps))

        // Every way a native program can start: one architecture or several, either byte order.
        let starts: [[UInt8]] = [
            [0xFE, 0xED, 0xFA, 0xCE], [0xFE, 0xED, 0xFA, 0xCF], [0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE],
            [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF], [0xBE, 0xBA, 0xFE, 0xCA], [0xBF, 0xBA, 0xFE, 0xCA],
        ]
        for (n, start) in starts.enumerated() {
            let file = try Self.makeProgram(bin.appendingPathComponent("native-\(n)"), start: start)
            #expect(Probe.cliIdentity(at: file, m.deps) != nil, "\(start)")
        }
    }

    /// Anything that isn't a regular native program file is refused, and so is a program that can't be hashed.
    @Test func whatIsNotANativeProgramIsRefused() throws {
        let m = try Machine()
        let bin = try m.folder("bin")

        let script = bin.appendingPathComponent("script")
        try Self.write("#!/bin/sh\nexit 0\n", script)
        try Self.chmod(script, 0o755)
        #expect(Probe.cliIdentity(at: script, m.deps) == nil)

        let text = try Self.makeProgram(bin.appendingPathComponent("text"), start: [0x7F, 0x45, 0x4C, 0x46])
        #expect(Probe.cliIdentity(at: text, m.deps) == nil)

        let notRunnable = try Self.makeProgram(bin.appendingPathComponent("not-runnable"), mode: 0o644)
        #expect(Probe.cliIdentity(at: notRunnable, m.deps) == nil)

        let short = bin.appendingPathComponent("short")
        try Data([0xCF, 0xFA, 0xED]).write(to: short)
        try Self.chmod(short, 0o755)
        #expect(Probe.cliIdentity(at: short, m.deps) == nil)

        #expect(Probe.cliIdentity(at: bin, m.deps) == nil)
        #expect(Probe.cliIdentity(at: bin.appendingPathComponent("missing"), m.deps) == nil)
        #expect(Probe.cliIdentity(at: URL(string: "https://example.invalid/claude")!, m.deps) == nil)
        #expect(Probe.cliIdentity(for: .claude, m.deps) == nil)

        // The hash can't be computed, or isn't a SHA-256.
        let program = try Self.makeProgram(bin.appendingPathComponent("claude"))
        for bad in [nil, "", "abc", String(repeating: "g", count: 64), String(repeating: "A", count: 64),
                    String(repeating: "a", count: 63), String(repeating: "a", count: 65)] as [String?] {
            m.customHash = { _ in bad }
            #expect(Probe.cliIdentity(at: program, m.deps) == nil, "\(bad ?? "nil")")
        }

        // The file changes while it is hashed: the hash would name something else.
        m.customHash = { url in
            let hash = Hashing.fileSHA256(url)
            try? (Data([0xCF, 0xFA, 0xED, 0xFE]) + Data(repeating: 9, count: 90)).write(to: url)
            return hash
        }
        #expect(Probe.cliIdentity(at: program, m.deps) == nil)

        // Left alone, it is identified, and nothing refused above was kept.
        m.customHash = nil
        let identity = try #require(Probe.cliIdentity(at: program, m.deps))
        #expect(identity.sha256 == Hashing.fileSHA256(program))
        #expect(identity.size == 94)
    }

    /// A located link is resolved to the real program file.
    @Test func aLinkToAProgramIsResolved() throws {
        let m = try Machine()
        let bin = try m.folder("bin")
        let versions = try m.folder("versions")
        let first = try Self.makeProgram(versions.appendingPathComponent("1.0"))
        let second = try Self.makeProgram(versions.appendingPathComponent("2.0"))
        let located = bin.appendingPathComponent("claude")
        try Self.link(located, to: first)

        let identity = try #require(Probe.cliIdentity(at: located, m.deps))
        #expect(identity.realPath == first.path)
        #expect(identity == Probe.cliIdentity(at: first, m.deps))
        #expect(Probe.cliUnchanged(identity, at: located))

        // The link now leads to another program with the same bytes.
        try Self.remove(located)
        try Self.link(located, to: second)
        #expect(!Probe.cliUnchanged(identity, at: located))
        #expect(Probe.cliIdentity(at: located, m.deps)?.realPath == second.path)
        #expect(Probe.cliUnchanged(identity, at: first))
    }

    /// The check before a start compares the real path, device, inode, size and time.
    @Test func aChangedProgramFailsTheCheckBeforeAStart() throws {
        let m = try Machine()
        let bin = try m.folder("bin")
        let program = try Self.makeProgram(bin.appendingPathComponent("codex"))
        let identity = try #require(Probe.cliIdentity(at: program, m.deps))
        let seconds = Int(identity.modifiedSeconds), nanoseconds = Int(identity.modifiedNanoseconds)
        #expect(Probe.cliUnchanged(identity, at: program))

        // Each field of the identity, one at a time.
        var edited: [CLIIdentity] = []
        var c = identity; c.realPath += "-other"; edited.append(c)
        c = identity; c.device &+= 1; edited.append(c)
        c = identity; c.inode &+= 1; edited.append(c)
        c = identity; c.size += 1; edited.append(c)
        c = identity; c.modifiedSeconds += 1; edited.append(c)
        c = identity; c.modifiedNanoseconds += 1; edited.append(c)
        for c in edited {
            #expect(!Probe.cliUnchanged(c, at: program), "\(c)")
        }
        // The hash is not part of this check: nothing is hashed before a start.
        c = identity; c.sha256 = String(repeating: "0", count: 64)
        #expect(Probe.cliUnchanged(c, at: program))

        // Only the time differs.
        try Self.setModified(program, seconds: seconds + 1, nanoseconds: nanoseconds)
        #expect(!Probe.cliUnchanged(identity, at: program))
        try Self.setModified(program, seconds: seconds, nanoseconds: (nanoseconds + 1000) % 1_000_000_000)
        #expect(!Probe.cliUnchanged(identity, at: program))
        try Self.setModified(program, seconds: seconds, nanoseconds: nanoseconds)
        #expect(Probe.cliUnchanged(identity, at: program))

        // Only the size differs.
        let handle = try FileHandle(forWritingTo: program)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        try Self.setModified(program, seconds: seconds, nanoseconds: nanoseconds)
        var st = try Self.info(program)
        #expect(st.st_size == 65)
        #expect(Int(st.st_mtimespec.tv_sec) == seconds && Int(st.st_mtimespec.tv_nsec) == nanoseconds)
        #expect(!Probe.cliUnchanged(identity, at: program))
        try #require(truncate(program.path, 64) == 0)
        try Self.setModified(program, seconds: seconds, nanoseconds: nanoseconds)
        #expect(Probe.cliUnchanged(identity, at: program))

        // It may no longer be run.
        try Self.chmod(program, 0o644)
        #expect(!Probe.cliUnchanged(identity, at: program))
        try Self.chmod(program, 0o755)
        #expect(Probe.cliUnchanged(identity, at: program))

        // Another file took its place: same bytes, same size, same time, another inode.
        let copy = try Self.makeProgram(bin.appendingPathComponent("copy"))
        try Self.setModified(copy, seconds: seconds, nanoseconds: nanoseconds)
        try #require(rename(copy.path, program.path) == 0)
        st = try Self.info(program)
        #expect(st.st_size == 64)
        #expect(Int(st.st_mtimespec.tv_sec) == seconds && Int(st.st_mtimespec.tv_nsec) == nanoseconds)
        #expect(UInt64(st.st_ino) != identity.inode)
        #expect(!Probe.cliUnchanged(identity, at: program))

        // It is gone.
        try Self.remove(program)
        #expect(!Probe.cliUnchanged(identity, at: program))
    }

    /// The hash is worked out once for a file that stays the same, and again when the file changes.
    @Test func theHashIsCachedAgainstTheFile() throws {
        let m = try Machine()
        let bin = try m.folder("bin")
        let program = try Self.makeProgram(bin.appendingPathComponent("claude"))
        let located = bin.appendingPathComponent("link")
        try Self.link(located, to: program)

        let first = try #require(Probe.cliIdentity(at: program, m.deps))
        #expect(m.hashCount == 1)
        #expect(Probe.cliIdentity(at: program, m.deps) == first)
        #expect(Probe.cliIdentity(at: located, m.deps) == first)
        #expect(m.hashCount == 1)

        // The time changes: the file is hashed again.
        try Self.setModified(program, seconds: Int(first.modifiedSeconds) + 60, nanoseconds: 0)
        let second = try #require(Probe.cliIdentity(at: program, m.deps))
        #expect(m.hashCount == 2)
        #expect(second.sha256 == first.sha256)
        #expect(second != first)

        // The bytes and the size change.
        try (Data([0xCF, 0xFA, 0xED, 0xFE]) + Data(repeating: 8, count: 100)).write(to: program)
        let third = try #require(Probe.cliIdentity(at: program, m.deps))
        #expect(m.hashCount == 3)
        #expect(third.sha256 != first.sha256)
        #expect(third.sha256 == Hashing.fileSHA256(program))
        #expect(Probe.cliIdentity(at: program, m.deps) == third)
        #expect(m.hashCount == 3)

        // Another cache knows nothing yet.
        m.hashes = Probe.HashCache()
        #expect(Probe.cliIdentity(at: program, m.deps) == third)
        #expect(m.hashCount == 4)
    }
}
