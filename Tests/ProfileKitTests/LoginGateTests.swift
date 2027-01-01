import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
import Darwin

/// `pdctl login-gate`, the last check a Terminal login makes before it starts a tool. Everything runs on
/// temporary folders: a home, a data folder with a list of accounts, and a stand-in program file. The Keychain
/// is an injected function, no CLI is run, and every way the lock could reach a process is a list in the test.
///
/// Most tests go through `expect`, which runs the check twice and compares everything under the temporary
/// folder before and after: names, kinds, sizes, modes, times and contents.
@Suite struct LoginGateTests {
    typealias Gate = LoginGateCommand
    typealias Probe = AccountLoginProbe
    typealias Lock = AccountLoginLock
    typealias Files = AccountLoginProbeTests
    typealias Locks = AccountLoginLockTests
    typealias LoginState = AccountLoginState

    // MARK: A temporary machine

    /// A home folder, a data folder with a real list of accounts in it, a folder for a program file, and a
    /// Keychain that answers what the test says. It notes everything the check asks through it.
    final class Machine: @unchecked Sendable {
        typealias Hook = @Sendable (Machine) -> Void

        let root: URL
        let home: URL
        let bin: URL
        /// The data folder, with every link resolved.
        let data: URL
        let env: PDEnvironment
        /// How long the stores get to answer. Long, so a busy test run never turns an answer into "can't tell".
        var limit: TimeInterval = 20

        private let lock = NSLock()
        private var answers: [String: KeychainProbe.Lookup] = [:]
        private var askedFor: [String] = []
        private var reads = 0
        private var notes: [String] = []
        private var printed: [String] = []
        private var onAccounts: Hook?
        private var onStore: Hook?
        private var hold: DispatchSemaphore?

        init(lockFile: Bool = true) throws {
            let made = FileManager.default.temporaryDirectory.appendingPathComponent("pd-gate-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            // The temporary folder is reached through a link, and a non-default account must be recorded under
            // its real path.
            root = URL(fileURLWithPath: try FileOps.strictRealPath(made))
            home = root.appendingPathComponent("home")
            bin = root.appendingPathComponent("bin")
            // The home is made first: an environment spells an existing home the short way, through the link.
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            env = PDEnvironment(home: home)
            try FileManager.default.createDirectory(at: env.appSupport, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            data = URL(fileURLWithPath: try FileOps.strictRealPath(env.appSupport))
            try Registry().save(env)
            if lockFile {
                try #require(FileManager.default.createFile(atPath: self.lockFile.path, contents: nil,
                                                            attributes: [.posixPermissions: 0o600]))
            }
        }

        deinit {
            _ = chmod(data.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }

        var lockFile: URL { data.appendingPathComponent("login.lock") }
        var recordFile: URL { data.appendingPathComponent("login-attempt.json") }

        /// What the check under test is handed: the real readers on the temporary folders, with the Keychain
        /// replaced, no policy locations, and every seam it must never use wired to a note.
        var deps: Gate.Dependencies {
            var made = Gate.Dependencies.live(env, out: { [self] line in lock.withLock { printed.append(line) } })
            let registry = made.probe.registry
            made.probe.registry = { [self] in
                let hook: Hook? = lock.withLock {
                    reads += 1
                    let hook = onAccounts
                    onAccounts = nil
                    return hook
                }
                hook?(self)
                return try registry()
            }
            made.probe.keychain = { [self] service, account in
                let key = Machine.key(service, account)
                let (hook, wait, answer): (Hook?, DispatchSemaphore?, KeychainProbe.Lookup) = lock.withLock {
                    askedFor.append(key)
                    let hook = onStore
                    onStore = nil
                    return (hook, hold, answers[key] ?? .notFound)
                }
                hook?(self)
                wait?.wait()
                return answer
            }
            made.probe.policy = [:]
            made.probe.cli = { [self] _ in
                note("looked for a tool")
                return nil
            }
            made.probe.hash = { [self] _ in
                note("hashed a file")
                return nil
            }
            made.probe.hashes = Probe.HashCache()
            made.probe.limit = limit
            made.lock.boot = { [self] in
                note("asked when the Mac started")
                return nil
            }
            made.lock.processStart = { [self] _ in
                note("asked when a process started")
                return .unknown
            }
            made.lock.groupHasMembers = { [self] _ in
                note("asked whether a group has members")
                return true
            }
            made.lock.signalGroup = { [self] _, _ in note("signalled a group") }
            made.lock.pause = { [self] _ in note("paused") }
            made.lock.now = { [self] in
                note("read the clock")
                return 0
            }
            return made
        }

        /// The lock as the app would take it, for looking at the lock from the outside. It reaches no process.
        var appLock: Lock.Dependencies {
            Lock.Dependencies(dataFolder: env.appSupport, owner: getuid(), ownGroup: getpgrp(),
                              boot: { nil }, processStart: { _ in .unknown }, groupHasMembers: { _ in true },
                              signalGroup: { _, _ in }, pause: { _ in }, now: { 0 })
        }

        /// The readers a test sets things up with. Nothing asked through these is counted.
        var setup: Probe.Dependencies {
            var made = Probe.Dependencies.live(env)
            made.keychain = { _, _ in .notFound }
            made.policy = [:]
            made.cli = { _ in nil }
            made.hashes = Probe.HashCache()
            return made
        }

        private func note(_ what: String) { lock.withLock { notes.append(what) } }

        static func key(_ service: String, _ account: String?) -> String { service + "|" + (account ?? "-") }

        /// Every name the Keychain was asked about, in order.
        var asked: [String] { lock.withLock { askedFor } }
        /// How often the list of accounts was read.
        var registryReads: Int { lock.withLock { reads } }
        /// Every use of something the check must never use.
        var noted: [String] { lock.withLock { notes } }
        /// Every line the check printed.
        var lines: [String] { lock.withLock { printed } }

        /// Starts counting again. What must never be used stays noted.
        func forget() {
            lock.withLock {
                askedFor = []
                reads = 0
                printed = []
            }
        }

        func keychain(_ name: Probe.StoreName, _ result: KeychainProbe.Lookup) {
            lock.withLock { answers[Machine.key(name.service, name.account)] = result }
        }

        /// Runs once, the next time the check reads the list of accounts, just before the read.
        func whenAccountsAreRead(_ hook: @escaping Hook) { lock.withLock { onAccounts = hook } }
        /// Runs once, the next time the check asks the Keychain, just before the answer.
        func whenTheStoreIsAsked(_ hook: @escaping Hook) { lock.withLock { onStore = hook } }
        /// Makes every Keychain answer wait for this, or for nothing.
        func holdTheStore(_ semaphore: DispatchSemaphore?) { lock.withLock { hold = semaphore } }

        func exists(_ url: URL) -> Bool {
            var st = stat()
            return lstat(url.path, &st) == 0
        }

        func isPlainFile(_ url: URL) -> Bool {
            var st = stat()
            return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
        }

        /// A path as a snapshot names it: from the temporary folder down.
        func name(_ url: URL) -> String { String(url.path.dropFirst(root.path.count + 1)) }

        /// Changes the list of accounts on disk.
        func entries(_ change: (inout [Registry.Entry]) -> Void) throws {
            var list = try Registry.loadStrict(env)
            change(&list.entries)
            try list.save(env)
        }

        /// Makes a folder under the home.
        @discardableResult
        func folder(_ name: String) throws -> URL {
            let url = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        /// Adds an account to the list. No folder means the tool's default account.
        func add(_ slug: String, _ tool: Identity.Tool = .claude, at folder: URL?) throws {
            try entries { $0.append(Registry.Entry(path: folder?.path, slug: slug, tool: tool)) }
        }

        /// An account with a folder of its own, and its reference: the tool's default account, or one beside it.
        func account(_ slug: String, _ tool: Identity.Tool = .claude, isDefault: Bool = false) throws -> AccountRef {
            if isDefault {
                let folder = try #require(setup.defaultFolders[tool])
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try add(slug, tool, at: nil)
            } else {
                try add(slug, tool, at: try folder("." + tool.rawValue + "_" + slug))
            }
            return try Probe.capture(slug: slug, setup)
        }

        /// A stand-in program file, and which file it is.
        func program(_ name: String = "tool") throws -> CLIIdentity {
            let file = try Files.makeProgram(bin.appendingPathComponent(name))
            try Files.setModified(file, seconds: 1_800_000_000, nanoseconds: 123_456_789)
            return try #require(Probe.cliIdentity(at: file, setup))
        }

        /// Makes the account's stores and settings add up to this state.
        func put(_ state: LoginState, _ ref: AccountRef) throws {
            let folder = URL(fileURLWithPath: ref.realPath)
            let login = folder.appendingPathComponent(Files.loginName(ref.tool))
            let settings = folder.appendingPathComponent(Files.settingsName(ref.tool))
            for file in [login, settings] where exists(file) { try Files.remove(file) }
            let store = try #require(Probe.storeName(ref))
            keychain(store, .notFound)
            switch state {
            case .hasLogin: try Files.write("{}", login)
            case .cantTell: keychain(store, .error(-25308))
            case .specialSettings:
                try Files.write(ref.tool == .codex ? "profile = \"work\"\n" : "{\"apiKeyHelper\":\"/bin/key\"}", settings)
            case .noLogin: break
            }
        }
    }

    /// A list that code on any thread can add to.
    final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    // MARK: Looking at the folders

    /// Everything under a folder, without following a link: for each name its kind and mode, owner, links, size,
    /// inode and both change times, and what a file holds or where a link leads. The time of the last read is
    /// left out, because looking is what the check is for.
    static func snapshot(_ top: URL) throws -> [String: String] {
        var all: [String: String] = [:]
        func walk(_ url: URL, _ key: String) throws {
            let st = try Files.info(url)
            var text = "mode \(String(st.st_mode, radix: 8)) owner \(st.st_uid) links \(st.st_nlink) size \(st.st_size)"
                + " inode \(st.st_ino) changed \(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
                + " status \(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)"
            switch st.st_mode & S_IFMT {
            case S_IFREG:
                text += " holds " + (try Data(contentsOf: url)).base64EncodedString()
            case S_IFLNK:
                text += " leads to " + (try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
            case S_IFDIR:
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                    try walk(url.appendingPathComponent(name), key == "." ? name : key + "/" + name)
                }
            default:
                break
            }
            all[key] = text
        }
        try walk(top, ".")
        return all
    }

    /// The names that differ between two snapshots, in order.
    static func changed(_ before: [String: String], _ after: [String: String]) -> [String] {
        Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
    }

    // MARK: Running the check

    /// What one run answered.
    struct Ran: Equatable {
        var code: Int32
        var lines: [String]
    }

    static func run(_ m: Machine, _ args: [String]) -> Ran {
        let start = m.lines.count
        let code = Gate.run(args, m.deps)
        return Ran(code: code, lines: Array(m.lines.dropFirst(start)))
    }

    /// Runs the check twice and holds it to everything it promises.
    ///
    /// Both runs give the wanted answer: 0 and no line, or 1 and exactly the refusal's one line. Nothing under
    /// the temporary folder differs afterwards, except that a first run may make the lock file when there was
    /// none, empty and for its owner alone. Nothing that could reach a process or hash a file was used. And the
    /// lock is free again, so the app can take it.
    static func expect(_ m: Machine, _ args: [String], _ wanted: Gate.Refusal?, lockIsFree: Bool = true,
                       about: String = "", sourceLocation: SourceLocation = #_sourceLocation) throws {
        let note = Comment(rawValue: about)
        let answer = Ran(code: wanted == nil ? 0 : 1, lines: wanted.map { [Gate.line($0)] } ?? [])
        let hadLockFile = m.exists(m.lockFile)
        let before = try snapshot(m.root)
        let first = run(m, args)
        let between = try snapshot(m.root)
        let second = run(m, args)
        let after = try snapshot(m.root)
        #expect(first == answer, note, sourceLocation: sourceLocation)
        #expect(second == answer, note, sourceLocation: sourceLocation)

        var allowed: [String] = []
        if !hadLockFile, m.exists(m.lockFile) {
            allowed = [m.name(m.data), m.name(m.lockFile)]
            let st = try Files.info(m.lockFile)
            #expect(st.st_mode == S_IFREG | 0o600, note, sourceLocation: sourceLocation)
            #expect(st.st_size == 0, note, sourceLocation: sourceLocation)
            #expect(st.st_nlink == 1, note, sourceLocation: sourceLocation)
            #expect(st.st_uid == getuid(), note, sourceLocation: sourceLocation)
        }
        #expect(changed(before, between) == allowed, note, sourceLocation: sourceLocation)
        #expect(changed(between, after) == [], note, sourceLocation: sourceLocation)
        #expect(m.noted == [], note, sourceLocation: sourceLocation)

        guard lockIsFree, m.isPlainFile(m.lockFile) else { return }
        #expect(Locks.free(m.lockFile), note, sourceLocation: sourceLocation)
        // With something under the record's name the app would deal with it first, which is not this test.
        guard !m.exists(m.recordFile) else { return }
        let taken = Lock.take(for: .decision, m.appLock)
        #expect(Locks.label(taken) == "taken", note, sourceLocation: sourceLocation)
        taken.held?.release()
    }

    /// One account, one program file and the state that was agreed to, on a machine where all three hold.
    struct Case {
        let m: Machine
        var ref: AccountRef
        var cli: CLIIdentity
        var agreed: LoginState

        var args: [String] { LoginGateTests.args(ref, cli, agreed) }
    }

    static func ready(_ tool: Identity.Tool = .claude, isDefault: Bool = false, _ state: LoginState = .noLogin,
                      lockFile: Bool = true) throws -> Case {
        let m = try Machine(lockFile: lockFile)
        let ref = try m.account("work", tool, isDefault: isDefault)
        let cli = try m.program()
        try m.put(state, ref)
        #expect(Probe.check(ref, m.setup) == .same)
        #expect(Probe.evidence(ref, m.deps.probe).state == state)
        m.forget()
        return Case(m: m, ref: ref, cli: cli, agreed: state)
    }

    /// The whole argument list, name first, as the one encoder writes it.
    static func args(_ ref: AccountRef, _ cli: CLIIdentity, _ agreed: LoginState) -> [String] {
        [Gate.name] + Gate.arguments(ref, cli: cli, agreed: agreed)
    }

    // MARK: Arguments written by hand

    /// A JSON object from names and values that are already written out, in the order given.
    static func object(_ pairs: [(String, String)], gap: String = "") -> String {
        "{" + pairs.map { quoted($0.0) + ":" + gap + $0.1 }.joined(separator: "," + gap) + "}"
    }

    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func pairs(_ ref: AccountRef) -> [(String, String)] {
        [("folder", object([("device", "\(ref.folder.device)"), ("inode", "\(ref.folder.inode)")])),
         ("isDefault", ref.isDefault ? "true" : "false"),
         ("realPath", quoted(ref.realPath)), ("recordedPath", quoted(ref.recordedPath)),
         ("slug", quoted(ref.slug)), ("tool", quoted(ref.tool.rawValue))]
    }

    static func pairs(_ cli: CLIIdentity) -> [(String, String)] {
        [("device", "\(cli.device)"), ("inode", "\(cli.inode)"),
         ("modifiedNanoseconds", "\(cli.modifiedNanoseconds)"), ("modifiedSeconds", "\(cli.modifiedSeconds)"),
         ("realPath", quoted(cli.realPath)), ("sha256", quoted(cli.sha256)), ("size", "\(cli.size)")]
    }

    // MARK: Everything as agreed

    /// Both tools, the default account and one beside it, and each of the four states: when all of it is as
    /// agreed the check ends with 0 and prints nothing. It reads the list of accounts and asks the Keychain
    /// about every name this account's login could be under, each time it reads the stores.
    @Test(arguments: [Identity.Tool.claude, .codex], LoginState.allCases)
    func everythingAsAgreedPasses(tool: Identity.Tool, state: LoginState) throws {
        for isDefault in [false, true] {
            let c = try Self.ready(tool, isDefault: isDefault, state)
            #expect(c.ref.isDefault == isDefault)
            #expect(c.ref.tool == tool)
            try Self.expect(c.m, c.args, nil)
            let keys = Probe.askedNames(c.ref).map { Machine.key($0.service, $0.account) }
            #expect(!keys.isEmpty)
            #expect(c.m.asked == keys + keys)
            // A settings file is read only after the list is read once more, to be sure it is nobody's login file.
            #expect(c.m.registryReads == (state == .specialSettings ? 4 : 2))
        }
    }

    /// A login that is in the Keychain and nowhere else is a login.
    @Test(arguments: [Identity.Tool.claude, .codex])
    func aLoginInTheKeychainAloneCounts(tool: Identity.Tool) throws {
        let c = try Self.ready(tool, .noLogin)
        try Self.expect(c.m, c.args, nil)
        c.m.keychain(try #require(Probe.storeName(c.ref)), .found)
        try Self.expect(c.m, c.args, .stateChanged)
        try Self.expect(c.m, Self.args(c.ref, c.cli, .hasLogin), nil)
    }

    /// The check asks whether a login file is there and never opens it: one that nobody may read still counts.
    @Test(arguments: [Identity.Tool.claude, .codex])
    func aLoginFileIsNeverOpened(tool: Identity.Tool) throws {
        let c = try Self.ready(tool, .hasLogin)
        let file = URL(fileURLWithPath: c.ref.realPath).appendingPathComponent(Files.loginName(tool))
        try Files.chmod(file, 0o000)
        #expect((try? Data(contentsOf: file)) == nil)
        #expect(Self.run(c.m, c.args) == Ran(code: 0, lines: []))
        #expect(Self.run(c.m, Self.args(c.ref, c.cli, .noLogin)) == Ran(code: 1, lines: [Gate.line(.stateChanged)]))
        #expect(c.m.noted == [])
    }

    // MARK: The state

    /// Each state the account can be in, against each state that could have been agreed to. Only the same one
    /// passes: there is no state that is close enough.
    @Test(arguments: LoginState.allCases, LoginState.allCases)
    func theStateMustBeTheAgreedOne(actual: LoginState, agreed: LoginState) throws {
        for tool in [Identity.Tool.claude, .codex] {
            let c = try Self.ready(tool, actual)
            try Self.expect(c.m, Self.args(c.ref, c.cli, agreed), actual == agreed ? nil : .stateChanged,
                            about: tool.rawValue)
        }
    }

    /// A store that takes too long says nothing, and that is "can't tell": not the state it had before.
    @Test func aStoreThatDoesNotAnswerInTimeIsCantTell() throws {
        let c = try Self.ready(.claude, .noLogin)
        let m = c.m
        m.limit = 0.3
        let wait = DispatchSemaphore(value: 0)
        m.holdTheStore(wait)
        #expect(Self.run(m, c.args) == Ran(code: 1, lines: [Gate.line(.stateChanged)]))
        #expect(Self.run(m, Self.args(c.ref, c.cli, .cantTell)) == Ran(code: 0, lines: []))
        m.holdTheStore(nil)
        wait.signal()
        wait.signal()
        m.limit = 20
        try Self.expect(m, c.args, nil)
    }

    // MARK: The account

    /// Each field of the account that was agreed to, altered alone in what the check is handed.
    @Test func everyFieldOfTheAccountIsCompared() throws {
        let c = try Self.ready()
        let m = c.m
        let other = try m.account("other", .claude)
        let ref = c.ref
        var altered: [(String, AccountRef)] = []
        func alter(_ what: String, _ change: (inout AccountRef) -> Void) {
            var copy = ref
            change(&copy)
            altered.append((what, copy))
        }
        alter("the slug of another account") { $0.slug = other.slug }
        alter("a slug nobody has") { $0.slug = "nobody" }
        alter("a longer slug") { $0.slug += "x" }
        alter("another tool") { $0.tool = .codex }
        alter("the default account") { $0.isDefault = true }
        alter("the recorded path of another account") { $0.recordedPath = other.recordedPath }
        alter("a longer recorded path") { $0.recordedPath += "x" }
        alter("the real path of another account") { $0.realPath = other.realPath }
        alter("a longer real path") { $0.realPath += "x" }
        alter("the next device") { $0.folder = DirIdentity(device: ref.folder.device + 1, inode: ref.folder.inode) }
        alter("the next inode") { $0.folder = DirIdentity(device: ref.folder.device, inode: ref.folder.inode + 1) }
        alter("the inode before") { $0.folder = DirIdentity(device: ref.folder.device, inode: ref.folder.inode - 1) }
        alter("the folder of another account") { $0.folder = other.folder }
        #expect(other.folder != ref.folder)
        for (what, wrong) in altered {
            #expect(wrong != ref, Comment(rawValue: what))
            try Self.expect(m, Self.args(wrong, c.cli, c.agreed), .accountChanged, about: what)
        }
        #expect(m.asked == [])
        try Self.expect(m, c.args, nil)

        // The default account: whether it is the default one, and each of its two spellings of the folder.
        let d = try Self.ready(.codex, isDefault: true, .noLogin)
        var wrong = d.ref
        wrong.isDefault = false
        try Self.expect(d.m, Self.args(wrong, d.cli, d.agreed), .accountChanged)
        if d.ref.recordedPath != d.ref.realPath {
            wrong = d.ref
            wrong.recordedPath = d.ref.realPath
            try Self.expect(d.m, Self.args(wrong, d.cli, d.agreed), .accountChanged)
            wrong = d.ref
            wrong.realPath = d.ref.recordedPath
            try Self.expect(d.m, Self.args(wrong, d.cli, d.agreed), .accountChanged)
        }
        #expect(d.m.asked == [])
        try Self.expect(d.m, d.args, nil)
    }

    /// The same, the other way round: what the check is handed stays as it was, and the Mac changes.
    @Test func anAccountThatChangedOnTheMacIsRefused() throws {
        let changes: [(String, (Case) throws -> Void)] = [
            ("the folder was replaced by a new one", { c in
                let folder = URL(fileURLWithPath: c.ref.realPath)
                try FileManager.default.moveItem(at: folder, to: c.m.home.appendingPathComponent("moved"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }),
            ("the account was pointed at another folder", { c in
                let next = try c.m.folder(".claude_next")
                try c.m.entries { $0[0].path = next.path }
            }),
            ("the account became one of another tool", { c in try c.m.entries { $0[0].tool = .codex } }),
            ("the account became the default one", { c in try c.m.entries { $0[0].path = nil } }),
            ("the account was renamed", { c in try c.m.entries { $0[0].slug = "renamed" } }),
            ("the account was removed", { c in try c.m.entries { $0 = [] } }),
        ]
        for (what, change) in changes {
            let c = try Self.ready()
            try Self.expect(c.m, c.args, nil, about: what)
            c.m.forget()
            try change(c)
            #expect(Probe.check(c.ref, c.m.setup) == .changed, Comment(rawValue: what))
            try Self.expect(c.m, c.args, .accountChanged, about: what)
            #expect(c.m.asked == [], Comment(rawValue: what))
        }
    }

    /// An account that is still the same one, but that no login may use.
    @Test func anAccountThatMayNotBeUsedIsRefused() throws {
        func refused(_ c: Case, _ why: Probe.Unusable, sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(Probe.check(c.ref, c.m.setup) == .unusable(why), sourceLocation: sourceLocation)
            c.m.forget()
            try Self.expect(c.m, c.args, .accountChanged, about: why.rawValue, sourceLocation: sourceLocation)
            #expect(c.m.asked == [], sourceLocation: sourceLocation)
        }
        /// An account in a place that is wrong from the start, so there is nothing to change first.
        func placed(_ slug: String = "work", at folder: URL, in m: Machine) throws -> Case {
            try m.add(slug, .claude, at: folder)
            let ref = try Probe.capture(slug: slug, m.setup)
            return Case(m: m, ref: ref, cli: try m.program(), agreed: Probe.evidence(ref, m.setup).state)
        }

        // Two accounts on one folder, by its path and through a link.
        var c = try Self.ready()
        try c.m.add("twin", .claude, at: URL(fileURLWithPath: c.ref.realPath))
        try refused(c, .sharedFolder)

        c = try Self.ready()
        let link = c.m.home.appendingPathComponent("link")
        try Files.link(link, to: URL(fileURLWithPath: c.ref.realPath))
        try c.m.add("twin", .codex, at: link)
        try refused(c, .sharedFolder)

        // The folder is gone, or is a file now.
        c = try Self.ready()
        try Files.remove(URL(fileURLWithPath: c.ref.realPath))
        try refused(c, .pathFails)

        c = try Self.ready()
        try Files.remove(URL(fileURLWithPath: c.ref.realPath))
        try Files.write("a file", URL(fileURLWithPath: c.ref.realPath))
        try refused(c, .notADirectory)

        // Two accounts under one slug.
        c = try Self.ready()
        try c.m.add("work", .claude, at: try c.m.folder("second"))
        try refused(c, .slugNotUnique)

        // An account recorded through a link.
        var m = try Machine()
        let through = m.home.appendingPathComponent(".claude_link")
        try Files.link(through, to: try m.folder(".claude_real"))
        try refused(try placed(at: through, in: m), .recordedPathDiffers)

        // An account whose folder holds Ornetic's own data, or is the data folder.
        m = try Machine()
        try refused(try placed(at: m.home, in: m), .dataFolder)
        m = try Machine()
        try refused(try placed(at: m.data, in: m), .dataFolder)

        // Two accounts whose logins the tool would keep under one Keychain name.
        m = try Machine()
        let (one, two) = try Files.pathsWithOneStoreName(under: m.home)
        try FileManager.default.createDirectory(atPath: two, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: one, withIntermediateDirectories: true)
        try m.add("two", .claude, at: URL(fileURLWithPath: two))
        try refused(try placed("one", at: URL(fileURLWithPath: one), in: m), .sharedStoreName)
    }

    /// A list of accounts that can't be read says nothing about the account, so nothing is started.
    @Test func aListOfAccountsThatCantBeReadIsRefused() throws {
        let breaks: [(String, (Machine) throws -> Void)] = [
            ("missing", { m in try Files.remove(m.env.registryFile) }),
            ("damaged", { m in try Files.write("{ not a list", m.env.registryFile) }),
            ("empty", { m in try Files.write("", m.env.registryFile) }),
            ("from another version", { m in
                var list = try Registry.loadStrict(m.env)
                list.version = 2
                try list.save(m.env)
            }),
        ]
        for (what, spoil) in breaks {
            let c = try Self.ready()
            try Self.expect(c.m, c.args, nil, about: what)
            c.m.forget()
            try spoil(c.m)
            #expect(Probe.check(c.ref, c.m.setup) == .unusable(.registryUnreadable), Comment(rawValue: what))
            try Self.expect(c.m, c.args, .notChecked, about: what)
            #expect(c.m.registryReads == 2, Comment(rawValue: what))
            #expect(c.m.asked == [], Comment(rawValue: what))
        }
    }

    // MARK: The program file

    /// Each field of the program file that was agreed to, altered alone in what the check is handed. The hash
    /// is the one field the check can't compare, because it hashes nothing.
    @Test func everyFieldOfTheProgramFileIsCompared() throws {
        let c = try Self.ready()
        let m = c.m
        let cli = c.cli
        let file = URL(fileURLWithPath: cli.realPath)
        let link = m.bin.appendingPathComponent("link")
        try Files.link(link, to: file)
        let linkedFolder = m.root.appendingPathComponent("bin-link")
        try Files.link(linkedFolder, to: m.bin)

        var altered: [(String, CLIIdentity)] = []
        func alter(_ what: String, _ change: (inout CLIIdentity) -> Void) {
            var copy = cli
            change(&copy)
            altered.append((what, copy))
        }
        alter("a link to the file") { $0.realPath = link.path }
        alter("the file through a linked folder") { $0.realPath = linkedFolder.appendingPathComponent("tool").path }
        alter("a path with a step back in it") { $0.realPath = m.bin.path + "/../bin/tool" }
        alter("a path with a spare slash") { $0.realPath = m.bin.path + "//tool" }
        alter("a path with a slash at the end") { $0.realPath += "/" }
        if cli.realPath.hasPrefix("/private/") {
            alter("the short spelling of the path") { $0.realPath = String(cli.realPath.dropFirst("/private".count)) }
        }
        alter("the next device") { $0.device += 1 }
        alter("the next inode") { $0.inode += 1 }
        alter("the inode before") { $0.inode -= 1 }
        alter("one byte more") { $0.size += 1 }
        alter("one byte less") { $0.size -= 1 }
        alter("a second later") { $0.modifiedSeconds += 1 }
        alter("a second earlier") { $0.modifiedSeconds -= 1 }
        alter("a nanosecond later") { $0.modifiedNanoseconds += 1 }
        alter("a nanosecond earlier") { $0.modifiedNanoseconds -= 1 }
        alter("no nanoseconds") { $0.modifiedNanoseconds = 0 }
        #expect(cli.modifiedNanoseconds == 123_456_789)
        for (what, wrong) in altered {
            #expect(wrong != cli, Comment(rawValue: what))
            try Self.expect(m, Self.args(c.ref, wrong, c.agreed), .notChecked, about: what)
        }
        // The account was looked at first, and the stores were never asked.
        #expect(m.registryReads == 2 * altered.count)
        #expect(m.asked == [])

        var other = cli
        other.sha256 = String(repeating: "0", count: 64)
        #expect(other.sha256 != cli.sha256)
        try Self.expect(m, Self.args(c.ref, other, c.agreed), nil)
        try Self.expect(m, c.args, nil)
    }

    /// The same, the other way round: what the check is handed stays as it was, and the file changes.
    @Test func aProgramFileThatChangedIsRefused() throws {
        func restoreTime(_ file: URL, _ cli: CLIIdentity) throws {
            try Files.setModified(file, seconds: Int(cli.modifiedSeconds), nanoseconds: Int(cli.modifiedNanoseconds))
        }
        let changes: [(String, (Case, URL) throws -> Void)] = [
            ("replaced by a copy with the same bytes and time", { c, file in
                let copy = c.m.bin.appendingPathComponent("copy")
                try FileManager.default.copyItem(at: file, to: copy)
                try Files.chmod(copy, 0o755)
                try restoreTime(copy, c.cli)
                try #require(rename(copy.path, file.path) == 0)
                let st = try Files.info(file)
                #expect(UInt64(st.st_ino) != c.cli.inode)
                #expect(Int64(st.st_size) == c.cli.size)
                #expect(Int64(st.st_mtimespec.tv_sec) == c.cli.modifiedSeconds)
                #expect(Int64(st.st_mtimespec.tv_nsec) == c.cli.modifiedNanoseconds)
            }),
            ("one byte longer, with the time put back", { c, file in
                let handle = try FileHandle(forWritingTo: file)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([7]))
                try handle.close()
                try restoreTime(file, c.cli)
                let st = try Files.info(file)
                #expect(UInt64(st.st_ino) == c.cli.inode)
                #expect(Int64(st.st_size) == c.cli.size + 1)
            }),
            ("changed a second later", { c, file in
                try Files.setModified(file, seconds: Int(c.cli.modifiedSeconds) + 1, nanoseconds: Int(c.cli.modifiedNanoseconds))
            }),
            ("changed a nanosecond later", { c, file in
                try Files.setModified(file, seconds: Int(c.cli.modifiedSeconds), nanoseconds: Int(c.cli.modifiedNanoseconds) + 1)
            }),
            ("gone", { _, file in try Files.remove(file) }),
            ("no longer a program that may be run", { _, file in try Files.chmod(file, 0o644) }),
            ("no longer starts like a program, with the size and time as before", { c, file in
                let handle = try FileHandle(forUpdating: file)
                try handle.write(contentsOf: Data("#!/b".utf8))
                try handle.close()
                try restoreTime(file, c.cli)
                let st = try Files.info(file)
                #expect(UInt64(st.st_ino) == c.cli.inode)
                #expect(Int64(st.st_size) == c.cli.size)
                #expect(Int64(st.st_mtimespec.tv_nsec) == c.cli.modifiedNanoseconds)
            }),
            ("a folder now", { _, file in
                try Files.remove(file)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            }),
            ("a link to the file now", { c, file in
                let moved = c.m.bin.appendingPathComponent("moved")
                try #require(rename(file.path, moved.path) == 0)
                try Files.link(file, to: moved)
            }),
        ]
        for (what, change) in changes {
            let c = try Self.ready()
            let file = URL(fileURLWithPath: c.cli.realPath)
            try Self.expect(c.m, c.args, nil, about: what)
            c.m.forget()
            try change(c, file)
            try Self.expect(c.m, c.args, .notChecked, about: what)
            #expect(c.m.registryReads == 2, Comment(rawValue: what))
            #expect(c.m.asked == [], Comment(rawValue: what))
        }
    }

    // MARK: The lock

    /// While anyone holds the lock, another copy of Ornetic or this one for any of its own reasons, the check
    /// says a login is running. It looks at nothing else, and it leaves the other hold alone.
    @Test func aHeldLockIsBusy() throws {
        let c = try Self.ready()
        let m = c.m
        let handle = try #require(Locks.lockAsAnother(m.lockFile))
        try Self.expect(m, c.args, .busy, lockIsFree: false)
        #expect(m.registryReads == 0)
        #expect(m.asked == [])
        #expect(!Locks.free(m.lockFile))
        Locks.letGo(handle)
        try Self.expect(m, c.args, nil)

        for purpose in [Lock.Purpose.decision, .attempt, .removal] {
            m.forget()
            let held = try #require(Lock.take(for: purpose, m.appLock).held)
            try Self.expect(m, c.args, .busy, lockIsFree: false, about: purpose.rawValue)
            #expect(m.registryReads == 0)
            #expect(m.asked == [])
            #expect(held.isHeld)
            #expect(Locks.label(Lock.take(for: .decision, m.appLock)) == "held here for \(purpose.rawValue)")
            held.release()
            try Self.expect(m, c.args, nil, about: purpose.rawValue)
        }
    }

    /// Anything at all under the record's name means a login may be running. The check leaves it where it is.
    @Test func anythingUnderTheRecordsNameIsBusy() throws {
        let record = Lock.Record(tool: .claude, pid: 99_999_990, startTime: 1, group: 99_999_990, bootTime: 1, created: 1)
        let makers: [(String, (Machine) throws -> Void)] = [
            ("a record", { m in try Locks.form(record).write(to: m.recordFile) }),
            ("a damaged record", { m in try Files.write("not a record", m.recordFile) }),
            ("an empty file", { m in try Files.write("", m.recordFile) }),
            ("a folder", { m in try FileManager.default.createDirectory(at: m.recordFile, withIntermediateDirectories: false) }),
            ("a link to nothing", { m in try Files.link(m.recordFile, to: m.root.appendingPathComponent("nowhere")) }),
            ("a link to a file", { m in
                let target = m.root.appendingPathComponent("somewhere")
                try Files.write("x", target)
                try Files.link(m.recordFile, to: target)
            }),
        ]
        for (what, make) in makers {
            for lockFile in [true, false] {
                let c = try Self.ready(lockFile: lockFile)
                try make(c.m)
                try Self.expect(c.m, c.args, .busy, about: what)
                #expect(c.m.exists(c.m.recordFile), Comment(rawValue: what))
                #expect(c.m.registryReads == 0, Comment(rawValue: what))
                #expect(c.m.asked == [], Comment(rawValue: what))
                try Files.remove(c.m.recordFile)
                try Self.expect(c.m, c.args, nil, about: what)
            }
        }
    }

    /// A data folder that is not there is never made, and one that can't be entered is left alone.
    @Test func aMissingDataFolderIsRefusedAndNotMade() throws {
        var c = try Self.ready()
        try Files.remove(c.m.data)
        try Self.expect(c.m, c.args, .notChecked)
        #expect(!c.m.exists(c.m.data))
        #expect(c.m.registryReads == 0)

        c = try Self.ready()
        let library = c.m.home.appendingPathComponent("Library")
        try Files.remove(library)
        try Self.expect(c.m, c.args, .notChecked)
        #expect(!c.m.exists(library))
        #expect(c.m.registryReads == 0)

        // A snapshot can't look into a folder nobody may enter, so this one is run plainly.
        c = try Self.ready()
        try Files.chmod(c.m.data, 0o000)
        let ran = Self.run(c.m, c.args)
        try Files.chmod(c.m.data, 0o700)
        #expect(ran == Ran(code: 1, lines: [Gate.line(.notChecked)]))
        #expect(c.m.registryReads == 0)
        #expect(c.m.noted == [])
        try Self.expect(c.m, c.args, nil)
    }

    /// A lock file that is not a plain file of its own can't guard anything. What stands there is left alone,
    /// and a link is not followed.
    @Test func aLockFileThatIsNotAPlainFileIsRefused() throws {
        let makers: [(String, (Machine) throws -> Void)] = [
            ("a link to a file", { m in
                let target = m.root.appendingPathComponent("elsewhere")
                try Files.write("", target)
                try Files.link(m.lockFile, to: target)
            }),
            ("a link to nothing", { m in try Files.link(m.lockFile, to: m.root.appendingPathComponent("nowhere")) }),
            ("a folder", { m in try FileManager.default.createDirectory(at: m.lockFile, withIntermediateDirectories: false) }),
            ("a file with two names", { m in
                try Files.write("", m.lockFile)
                try Files.hardLink(m.root.appendingPathComponent("second-name"), to: m.lockFile)
            }),
        ]
        for (what, make) in makers {
            let c = try Self.ready(lockFile: false)
            try make(c.m)
            try Self.expect(c.m, c.args, .notChecked, lockIsFree: false, about: what)
            #expect(c.m.registryReads == 0, Comment(rawValue: what))
            #expect(!c.m.exists(c.m.root.appendingPathComponent("nowhere")), Comment(rawValue: what))
        }
    }

    /// With no lock file the check makes one, empty and for its owner alone, and nothing else: when it passes,
    /// and when it refuses after taking the lock.
    @Test func theLockFileIsMadeEmptyWhenThereIsNone() throws {
        for agreed in [LoginState.noLogin, .hasLogin] {
            let c = try Self.ready(.claude, .noLogin, lockFile: false)
            #expect(!c.m.exists(c.m.lockFile))
            try Self.expect(c.m, Self.args(c.ref, c.cli, agreed), agreed == .noLogin ? nil : .stateChanged)
            let st = try Files.info(c.m.lockFile)
            #expect(st.st_mode == S_IFREG | 0o600)
            #expect(st.st_size == 0)
        }
    }

    /// The lock is held for as long as the check looks: while it reads the list of accounts and while it asks
    /// the stores, nobody else gets it, not the app and not a second check. Afterwards it is free.
    @Test func theLockIsHeldWhileItLooks() throws {
        let c = try Self.ready()
        let m = c.m
        let args = c.args
        let seen = Said()
        m.whenAccountsAreRead { m in
            seen.add("accounts: another check gets " + Locks.label(Lock.takeForGate(m.appLock)))
            seen.add("accounts: the app gets " + Locks.label(Lock.take(for: .decision, m.appLock)))
            seen.add("accounts: free \(Locks.free(m.lockFile))")
            // A whole second check, started while the first one is looking.
            let lines = Said()
            var second = m.deps
            second.out = { lines.add($0) }
            seen.add("accounts: a second check ends with \(Gate.run(args, second)) " + lines.all.joined(separator: "|"))
        }
        m.whenTheStoreIsAsked { m in
            seen.add("store: another check gets " + Locks.label(Lock.takeForGate(m.appLock)))
            seen.add("store: the app gets " + Locks.label(Lock.take(for: .decision, m.appLock)))
            seen.add("store: free \(Locks.free(m.lockFile))")
        }
        #expect(Self.run(m, args) == Ran(code: 0, lines: []))
        #expect(seen.all == [
            "accounts: another check gets busy",
            "accounts: the app gets held here for gate",
            "accounts: free false",
            "accounts: a second check ends with 1 " + Gate.line(.busy),
            "store: another check gets busy",
            "store: the app gets held here for gate",
            "store: free false",
        ])
        #expect(m.noted == [])
        #expect(Locks.free(m.lockFile))
        try Self.expect(m, args, nil)
    }

    /// What is looked at first. Wrong arguments are refused before the lock is even tried, a held lock before
    /// anything is read, then the account, then the program file, and the stores are asked last.
    @Test func theChecksRunInOrder() throws {
        let c = try Self.ready(.claude, .noLogin)
        let m = c.m
        let file = URL(fileURLWithPath: c.cli.realPath)
        let store = try #require(Probe.storeName(c.ref))

        let handle = try #require(Locks.lockAsAnother(m.lockFile))
        try Self.expect(m, [Gate.name, "x", "y", "z"], .notChecked, lockIsFree: false)

        // Everything is wrong at once.
        try m.entries { $0 = [] }
        try Files.chmod(file, 0o644)
        m.keychain(store, .found)
        try Self.expect(m, c.args, .busy, lockIsFree: false)
        #expect(m.registryReads == 0)
        #expect(m.asked == [])

        Locks.letGo(handle)
        try Self.expect(m, c.args, .accountChanged)
        #expect(m.registryReads == 2)
        #expect(m.asked == [])

        try m.add("work", .claude, at: URL(fileURLWithPath: c.ref.realPath))
        #expect(Probe.check(c.ref, m.setup) == .same)
        try Self.expect(m, c.args, .notChecked)
        #expect(m.asked == [])

        try Files.chmod(file, 0o755)
        try Self.expect(m, c.args, .stateChanged)
        #expect(m.asked.count == 2)

        m.keychain(store, .notFound)
        try Self.expect(m, c.args, nil)
    }

    // MARK: The arguments

    /// Every argument list the one encoder would not have written is refused before anything is touched: the
    /// list of accounts is not read, the stores are not asked, and the lock file is not even made.
    @Test func aWrongArgumentListTouchesNothing() throws {
        let c = try Self.ready(lockFile: false)
        let m = c.m
        let good = c.args
        try #require(good.count == 4)
        let account = good[1], program = good[2], state = good[3]
        let refPairs = Self.pairs(c.ref), cliPairs = Self.pairs(c.cli)
        #expect(account == Self.object(refPairs))
        #expect(program == Self.object(cliPairs))
        #expect(state == "no-login")

        var bad: [(String, [String])] = []
        func asAccount(_ what: String, _ text: String) { bad.append(("account: " + what, [Gate.name, text, program, state])) }
        func asProgram(_ what: String, _ text: String) { bad.append(("program: " + what, [Gate.name, account, text, state])) }
        func asEither(_ what: String, _ change: (String) -> String) {
            asAccount(what, change(account))
            asProgram(what, change(program))
        }
        func withAccount(_ what: String, _ key: String, _ value: String) {
            var pairs = refPairs
            guard let index = pairs.firstIndex(where: { $0.0 == key }) else {
                Issue.record("no \(key) in an account")
                return
            }
            pairs[index].1 = value
            asAccount(what, Self.object(pairs))
        }
        func withProgram(_ what: String, _ key: String, _ value: String) {
            var pairs = cliPairs
            guard let index = pairs.firstIndex(where: { $0.0 == key }) else {
                Issue.record("no \(key) in a program file")
                return
            }
            pairs[index].1 = value
            asProgram(what, Self.object(pairs))
        }

        // The wrong number of arguments, or the wrong ones in the wrong places.
        bad.append(("nothing at all", []))
        bad.append(("the name alone", [Gate.name]))
        bad.append(("one argument", [Gate.name, account]))
        bad.append(("two arguments", [Gate.name, account, program]))
        bad.append(("four arguments", good + [state]))
        bad.append(("four arguments, the last one empty", good + [""]))
        bad.append(("an empty argument first", [Gate.name, "", account, program, state]))
        for word in ["login-gates", "Login-Gate", "LOGIN-GATE", "", "pdctl", "login-gate ", " login-gate", "login gate"] {
            bad.append(("the first word \(word.debugDescription)", [word, account, program, state]))
        }
        bad.append(("the name missing", [account, program, state]))
        bad.append(("the name missing, four arguments", [account, program, state, state]))
        bad.append(("the name last", [account, program, state, Gate.name]))
        bad.append(("the name twice", [Gate.name, Gate.name, account, program]))
        bad.append(("the program file first", [Gate.name, program, account, state]))
        bad.append(("the state first", [Gate.name, state, account, program]))
        bad.append(("the state in the middle", [Gate.name, account, state, program]))
        bad.append(("the account twice", [Gate.name, account, account, state]))
        bad.append(("the program file twice", [Gate.name, program, program, state]))

        // Not the JSON the encoder writes.
        for text in ["", " ", "not json", "[]", "null", "{}", "true", "0", "\"\"", "{", "}", "{\"slug\":\"work\"}"] {
            asAccount(text.debugDescription, text)
            asProgram(text.debugDescription, text)
        }
        asEither("in a list") { "[" + $0 + "]" }
        asEither("twice") { $0 + $0 }
        asEither("as a string") { Self.quoted($0) }
        asEither("a space before") { " " + $0 }
        asEither("a space after") { $0 + " " }
        asEither("a line break before") { "\n" + $0 }
        asEither("a line break after") { $0 + "\n" }
        asEither("a tab after") { $0 + "\t" }
        asEither("a byte order mark before") { "\u{FEFF}" + $0 }
        asEither("a comment after") { $0 + "//" }
        asEither("a comma before the end") { String($0.dropLast()) + ",}" }
        asEither("slashes escaped") { $0.replacingOccurrences(of: "/", with: "\\/") }
        asEither("a NUL before") { "\0" + $0 }
        asEither("a NUL after") { $0 + "\0" }
        asEither("a NUL inside") { String($0.prefix(1)) + "\0" + String($0.dropFirst()) }
        let both: [(String, [(String, String)], (String, String) -> Void)] = [
            ("account", refPairs, asAccount), ("program", cliPairs, asProgram),
        ]
        for (_, pairs, add) in both {
            add("spaces inside", Self.object(pairs, gap: " "))
            add("the keys the other way round", Self.object(pairs.reversed()))
            add("a spare key last", Self.object(pairs + [("zeta", "1")]))
            add("a spare key first", Self.object([("alpha", "1")] + pairs))
            add("a spare key that is null", Self.object(pairs + [("zeta", "null")]))
            add("the first key again at the end", Self.object(pairs + [pairs[0]]))
            add("the first key twice in a row", Self.object([pairs[0]] + pairs))
            for (index, pair) in pairs.enumerated() {
                var without = pairs
                without.remove(at: index)
                add("no " + pair.0, Self.object(without))
                var null = pairs
                null[index].1 = "null"
                add(pair.0 + " null", Self.object(null))
                var other = pairs
                other[index].1 = pair.1.hasPrefix("\"") ? "1" : "\"1\""
                add(pair.0 + " of another kind", Self.object(other))
                var capitals = pairs
                capitals[index].0 = pair.0.uppercased()
                add(pair.0 + " in capitals", Self.object(capitals))
            }
        }

        // One value written another way, or one that is not a value of its kind.
        let device = "\(c.ref.folder.device)", inode = "\(c.ref.folder.inode)"
        for (what, folder) in [
            ("no inode", "{\"device\":\(device)}"), ("no device", "{\"inode\":\(inode)}"), ("nothing in it", "{}"),
            ("a spare key", "{\"device\":\(device),\"inode\":\(inode),\"more\":1}"),
            ("a list", "[\(device),\(inode)]"),
            ("the other order", "{\"inode\":\(inode),\"device\":\(device)}"),
            ("a negative device", "{\"device\":-1,\"inode\":\(inode)}"),
            ("a device that is too large", "{\"device\":18446744073709551616,\"inode\":\(inode)}"),
            ("a device with a fraction", "{\"device\":\(device).0,\"inode\":\(inode)}"),
            ("a device as text", "{\"device\":\"\(device)\",\"inode\":\(inode)}"),
            ("an inode with an exponent", "{\"device\":\(device),\"inode\":\(inode)e0}"),
        ] {
            withAccount("a folder with " + what, "folder", folder)
        }
        for value in ["\"false\"", "0", "1", "False", "FALSE", "no"] { withAccount("default \(value)", "isDefault", value) }
        for tool in ["gemini", "Claude", "CLAUDE", "", "claude ", "claude-code", "codex-cli"] {
            withAccount("the tool \(tool.debugDescription)", "tool", Self.quoted(tool))
        }
        withAccount("a letter of the slug written as a code", "slug", "\"\\u0077ork\"")
        withAccount("a slug with a line break in it", "slug", "\"wo\nrk\"")
        for (key, value) in [("device", c.cli.device.description), ("inode", c.cli.inode.description),
                             ("size", c.cli.size.description), ("modifiedSeconds", c.cli.modifiedSeconds.description),
                             ("modifiedNanoseconds", c.cli.modifiedNanoseconds.description)] {
            withProgram(key + " with a fraction", key, value + ".0")
            withProgram(key + " with an exponent", key, value + "e0")
            withProgram(key + " with a plus", key, "+" + value)
            withProgram(key + " with a zero in front", key, "0" + value)
            withProgram(key + " as text", key, "\"" + value + "\"")
            withProgram(key + " and a half", key, value + ".5")
            withProgram(key + " too large", key, "18446744073709551616")
        }
        withProgram("a negative device", "device", "-1")
        withProgram("a negative inode", "inode", "-1")
        withProgram("a size in hex", "size", "0x40")

        // A state that is not one of the four, written exactly.
        for text in ["logged-in", "", " ", " no-login", "no-login ", "no-login\n", "\nno-login", "No-Login", "NO-LOGIN",
                     "noLogin", "hasLogin", "cantTell", "specialSettings", "no_login", "nologin", "\"no-login\"",
                     "no-loginno-login", "has-login,no-login", "no-login\0", "\0no-login", "0", "true", "null"] {
            bad.append(("the state \(text.debugDescription)", [Gate.name, account, program, text]))
        }

        // Values the check could not look at safely. Each of these is written by the encoder itself.
        func asValues(_ what: String, ref change: (inout AccountRef) -> Void = { _ in },
                      cli alter: (inout CLIIdentity) -> Void = { _ in }) {
            var ref = c.ref, cli = c.cli
            change(&ref)
            alter(&cli)
            bad.append((what, Self.args(ref, cli, c.agreed)))
        }
        for path in ["", ".", "relative/path", "~/folder", String(c.ref.realPath.dropFirst())] {
            asValues("a recorded path \(path.debugDescription)", ref: { $0.recordedPath = path })
            asValues("a real path \(path.debugDescription)", ref: { $0.realPath = path })
        }
        for path in ["", "tool", "./tool", "bin/tool", "~/bin/tool", String(c.cli.realPath.dropFirst())] {
            asValues("a program path \(path.debugDescription)", cli: { $0.realPath = path })
        }
        asValues("a NUL in the slug", ref: { $0.slug = "wo\0rk" })
        asValues("a NUL after the recorded path", ref: { $0.recordedPath += "\0" })
        asValues("a NUL inside the recorded path", ref: { $0.recordedPath += "\0x" })
        asValues("a NUL after the real path", ref: { $0.realPath += "\0" })
        asValues("a NUL inside the real path", ref: { $0.realPath += "\0x" })
        asValues("a NUL after the program path", cli: { $0.realPath += "\0" })
        asValues("a NUL inside the program path", cli: { $0.realPath += "\0x" })
        asValues("a program path that is too long", cli: { $0.realPath = "/" + String(repeating: "a", count: 9000) })

        // These would pass if the check did not refuse them for what they are. The program file is this one,
        // and only its hash is not a hash.
        let hash = c.cli.sha256
        #expect(Probe.isSHA256(hash))
        for (what, wrong) in [("no hash", ""), ("a hash one digit short", String(hash.dropLast())),
                              ("a hash one digit long", hash + "0"), ("a hash in capitals", String(repeating: "AB", count: 32)),
                              ("a hash with another letter in it", "g" + hash.dropFirst()),
                              ("a hash with a space in it", " " + hash.dropFirst()),
                              ("a hash with a line break after it", hash + "\n")] {
            #expect(wrong != hash, Comment(rawValue: what))
            asValues(what, cli: { $0.sha256 = wrong })
        }

        // A real account with a slug so long that its argument is over the limit.
        let longSlug = String(repeating: "s", count: 9000)
        try m.add(longSlug, .claude, at: try m.folder("long"))
        let long = try Probe.capture(slug: longSlug, m.setup)
        #expect(Probe.check(long, m.setup) == .same)
        #expect(Probe.evidence(long, m.setup).state == .noLogin)
        bad.append(("an account argument that is too long", Self.args(long, c.cli, .noLogin)))

        // A real account with a NUL in its slug. The argument holds it as a code, so no byte of it is a NUL.
        try m.add("wo\0rk", .claude, at: try m.folder("nul"))
        let nul = try Probe.capture(slug: "wo\0rk", m.setup)
        #expect(Probe.check(nul, m.setup) == .same)
        #expect(Probe.evidence(nul, m.setup).state == .noLogin)
        #expect(!Self.args(nul, c.cli, .noLogin).contains { $0.utf8.contains(0) })
        bad.append(("a real account with a NUL in its slug", Self.args(nul, c.cli, .noLogin)))

        // A real Antigravity account. Nothing can be told about its login, which is a state of its own.
        let anti = try m.account("anti", .antigravity)
        #expect(Probe.check(anti, m.setup) == .same)
        #expect(Probe.evidence(anti, m.setup).state == .cantTell)
        for agreed in LoginState.allCases {
            bad.append(("an Antigravity account agreed as \(agreed.rawValue)", Self.args(anti, c.cli, agreed)))
        }

        #expect(bad.count > 250)
        for (what, list) in bad {
            #expect(list != good, Comment(rawValue: what))
            try Self.expect(m, list, .notChecked, about: what)
            #expect(m.registryReads == 0, Comment(rawValue: what))
            #expect(!m.exists(m.lockFile), Comment(rawValue: what))
        }
        #expect(m.asked == [])

        // The list as it was written still passes, and that is what makes the lock file.
        try Self.expect(m, good, nil)
        #expect(m.isPlainFile(m.lockFile))
        #expect(m.registryReads == 2)
    }

    /// Wrong arguments are refused the same way while a login is running: with the line for a check that could
    /// not be made, not the one for a running login.
    @Test func wrongArgumentsAreRefusedBeforeTheLockIsTried() throws {
        let c = try Self.ready()
        let handle = try #require(Locks.lockAsAnother(c.m.lockFile))
        defer { Locks.letGo(handle) }
        for list in [[], [Gate.name], c.args + ["more"], Array(c.args.dropLast()), [Gate.name, "{}", "{}", "no-login"]] {
            try Self.expect(c.m, list, .notChecked, lockIsFree: false)
        }
        try Self.expect(c.m, c.args, .busy, lockIsFree: false)
    }

    /// An argument may be exactly as long as the limit, counted in bytes, and not one byte longer.
    @Test func anArgumentMayBeExactlyTheLimitAndNoLonger() throws {
        let limit = Gate.argumentLimit
        let ref = AccountRef(slug: "", tool: .claude, isDefault: false, recordedPath: "/a", realPath: "/a",
                             folder: DirIdentity(device: 1, inode: 2))
        let cli = CLIIdentity(realPath: "/", device: 1, inode: 2, size: 3, modifiedSeconds: 4, modifiedNanoseconds: 5,
                              sha256: String(repeating: "0", count: 64))
        let roomInAccount = limit - (try #require(Gate.encoded(ref))).utf8.count
        let roomInProgram = limit - (try #require(Gate.encoded(cli))).utf8.count
        #expect(roomInAccount > 8000)
        #expect(roomInProgram > 8000)
        for extra in [0, 1] {
            var longRef = ref
            longRef.slug = String(repeating: "s", count: roomInAccount + extra)
            var list = Self.args(longRef, cli, .noLogin)
            #expect(list[1].utf8.count == limit + extra)
            #expect(Gate.parse(list) == (extra == 0 ? Gate.Request(ref: longRef, cli: cli, agreed: .noLogin) : nil))

            var longCLI = cli
            longCLI.realPath = "/" + String(repeating: "a", count: roomInProgram + extra)
            list = Self.args(ref, longCLI, .noLogin)
            #expect(list[2].utf8.count == limit + extra)
            #expect(Gate.parse(list) == (extra == 0 ? Gate.Request(ref: ref, cli: longCLI, agreed: .noLogin) : nil))
        }
        // Bytes, not letters: far fewer letters than the limit, and still too long.
        var wide = ref
        wide.slug = String(repeating: "é", count: roomInAccount / 2 + 1)
        let list = Self.args(wide, cli, .noLogin)
        #expect(list[1].count < limit)
        #expect(list[1].utf8.count > limit)
        #expect(Gate.parse(list) == nil)
        wide.slug = String(repeating: "é", count: roomInAccount / 2)
        #expect(Gate.parse(Self.args(wide, cli, .noLogin)) != nil)
    }

    /// What the encoder writes, the check reads back as the same values, byte for byte, whatever is in them.
    /// Every argument is one line.
    @Test func whatIsWrittenIsReadBackExactly() throws {
        let texts = ["work", "two words", "quote\"d", "back\\slash", "new\nline", "return\rhere", "tab\there",
                     "caf\u{E9}", "cafe\u{301}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1D11E}", "$HOME", "`id`", "$(id)", "a;b|c&d",
                     "it's", "a/b", "\u{1}\u{1F}", "\u{7F}", "\u{2028}", "{\"slug\":\"x\"}", "-", " "]
        let hash = String(repeating: "0123456789abcdef", count: 4)
        var count = 0
        for text in texts {
            for agreed in LoginState.allCases {
                let tool: Identity.Tool = count.isMultiple(of: 2) ? .claude : .codex
                let ref = AccountRef(slug: text, tool: tool, isDefault: count.isMultiple(of: 3),
                                     recordedPath: "/" + text, realPath: "/real/" + text,
                                     folder: DirIdentity(device: .max, inode: count.isMultiple(of: 2) ? .max : 0))
                let cli = CLIIdentity(realPath: "/bin/" + text, device: .max, inode: 0, size: count.isMultiple(of: 2) ? .min : .max,
                                      modifiedSeconds: -1, modifiedNanoseconds: .max, sha256: hash)
                count += 1
                let written = Gate.arguments(ref, cli: cli, agreed: agreed)
                try #require(written.count == 3)
                #expect(written[2] == agreed.rawValue)
                #expect(written.allSatisfy { argument in argument.utf8.allSatisfy { $0 >= 0x20 } })
                let read = try #require(Gate.parse([Gate.name] + written))
                #expect(read == Gate.Request(ref: ref, cli: cli, agreed: agreed))
                // Text equality treats two spellings of one letter as equal, so the bytes are compared too.
                #expect(Array(read.ref.slug.utf8) == Array(text.utf8))
                #expect(Array(read.ref.recordedPath.utf8) == Array(("/" + text).utf8))
                #expect(Array(read.ref.realPath.utf8) == Array(("/real/" + text).utf8))
                #expect(Array(read.cli.realPath.utf8) == Array(("/bin/" + text).utf8))
                #expect(Gate.arguments(read.ref, cli: read.cli, agreed: read.agreed) == written)
            }
        }
        // Two spellings of one letter are two different arguments, and each is read back as it was written.
        let one = AccountRef(slug: "caf\u{E9}", tool: .claude, isDefault: false, recordedPath: "/a", realPath: "/a",
                             folder: DirIdentity(device: 1, inode: 2))
        var two = one
        two.slug = "cafe\u{301}"
        let first = try #require(Gate.encoded(one)), second = try #require(Gate.encoded(two))
        #expect(!first.utf8.elementsEqual(second.utf8))
        #expect(Gate.exact(AccountRef.self, first).map { Array($0.slug.utf8) } == Array("caf\u{E9}".utf8))
        #expect(Gate.exact(AccountRef.self, second).map { Array($0.slug.utf8) } == Array("cafe\u{301}".utf8))
    }

    /// The exact text of the arguments, which the login script and this check have to agree on.
    @Test func theArgumentsAreWrittenThisWay() {
        let ref = AccountRef(slug: "work", tool: .claude, isDefault: false, recordedPath: "/Users/x/.claude_work",
                             realPath: "/Users/x/.claude_work", folder: DirIdentity(device: 16_777_234, inode: 123))
        let cli = CLIIdentity(realPath: "/opt/bin/claude", device: 16_777_234, inode: 456, size: 64,
                              modifiedSeconds: 1_800_000_000, modifiedNanoseconds: 5,
                              sha256: String(repeating: "ab", count: 32))
        #expect(Gate.arguments(ref, cli: cli, agreed: .noLogin) == [
            #"{"folder":{"device":16777234,"inode":123},"isDefault":false,"realPath":"/Users/x/.claude_work","#
                + #""recordedPath":"/Users/x/.claude_work","slug":"work","tool":"claude"}"#,
            #"{"device":16777234,"inode":456,"modifiedNanoseconds":5,"modifiedSeconds":1800000000,"#
                + #""realPath":"/opt/bin/claude","sha256":"abababababababababababababababababababababababababababababababab","#
                + #""size":64}"#,
            "no-login",
        ])
        let home = AccountRef(slug: "main", tool: .codex, isDefault: true, recordedPath: "/Users/x/.codex",
                              realPath: "/Users/x/.codex", folder: DirIdentity(device: 1, inode: 2))
        #expect(Gate.arguments(home, cli: cli, agreed: .hasLogin).first
            == #"{"folder":{"device":1,"inode":2},"isDefault":true,"realPath":"/Users/x/.codex","#
                + #""recordedPath":"/Users/x/.codex","slug":"main","tool":"codex"}"#)
        #expect(LoginState.allCases.map(\.rawValue) == ["has-login", "cant-tell", "special-settings", "no-login"])
        #expect(LoginState.allCases.map { Gate.arguments(ref, cli: cli, agreed: $0).last } == [
            "has-login", "cant-tell", "special-settings", "no-login",
        ])
        #expect(Gate.name == "login-gate")
        #expect(Gate.argumentLimit == 8192)
    }

    // MARK: The lines and the command

    /// The four lines, word for word. Each is one line, and nothing from the Mac is in any of them.
    @Test func theLinesAreTheseFour() {
        #expect(Gate.line(.busy) == "Ornetic: another login is running. Nothing was started.")
        #expect(Gate.line(.stateChanged)
            == "Ornetic: this account's login changed. Nothing was started. Press Log In again in Ornetic.")
        #expect(Gate.line(.accountChanged) == "Ornetic: this account changed. Nothing was started.")
        #expect(Gate.line(.notChecked)
            == "Ornetic: this login could not be checked. Nothing was started. Press Log In again in Ornetic.")
        #expect(Gate.Refusal.allCases == [.busy, .stateChanged, .accountChanged, .notChecked])
        let lines = Gate.Refusal.allCases.map { Gate.line($0) }
        #expect(Set(lines).count == 4)
        #expect(lines.allSatisfy { line in !line.isEmpty && line.unicodeScalars.allSatisfy { $0.value >= 0x20 } })
    }

    /// The command is taken by its name in first place and by nothing else.
    @Test func theCommandIsKnownByItsName() {
        #expect(Gate.handles(["login-gate"]))
        #expect(Gate.handles(["login-gate", "a", "b", "c"]))
        #expect(Gate.handles(["login-gate", "--help"]))
        #expect(!Gate.handles([]))
        #expect(!Gate.handles([""]))
        #expect(!Gate.handles(["status"]))
        #expect(!Gate.handles(["Login-Gate"]))
        #expect(!Gate.handles(["login-gates"]))
        #expect(!Gate.handles(["login"]))
        #expect(!Gate.handles(["pdctl", "login-gate"]))
        #expect(!Gate.handles(["status", "login-gate"]))
    }

    /// The ordinary command runner does not know this command. Handed a list the check would pass, it says so,
    /// starts nothing and changes nothing, so the check can only be reached before that runner is built.
    @Test func theOrdinaryRunnerDoesNotKnowTheCommand() throws {
        let c = try Self.ready(lockFile: false)
        let out = Said(), err = Said()
        let fake = FakeClaude(home: c.m.root)
        let before = try Self.snapshot(c.m.root)
        let code = PDCtl(env: c.m.env, runner: fake, store: MemorySecretStore(), probes: Probes.none,
                         out: { out.add($0) }, err: { err.add($0) }, stdinReader: { nil }).run(c.args)
        #expect(code == 2)
        #expect(out.all == [])
        #expect(err.all.count == 1)
        #expect(err.all.first?.hasPrefix("Unknown command login-gate.") == true)
        #expect(fake.allArgs.isEmpty)
        #expect(fake.pluginCalls.isEmpty)
        #expect(Self.changed(before, try Self.snapshot(c.m.root)) == [])
        #expect(!c.m.exists(c.m.lockFile))
        #expect(!PDCtl.usage.contains(Gate.name))
        // The same list, handed to the check itself, passes.
        try Self.expect(c.m, c.args, nil)
    }

    /// Where the real check looks: the home folder and the paths that follow from it. No tool has been looked
    /// for. Its readers are the real ones for whatever environment they are given.
    @Test func theRealCheckLooksOnlyUnderTheHomeFolder() throws {
        let live = Gate.liveEnvironment()
        #expect(live == PDEnvironment(home: URL(fileURLWithPath: NSHomeDirectory())))
        #expect(live.claudePath == nil)
        #expect(live.codexCommand == nil)
        #expect(live.codexService == nil)
        #expect(live.chatGPTApp == nil)
        #expect(live.grokCommand == nil)
        #expect(live.grokApp == nil)
        #expect(live.antigravityCommand == nil)
        #expect(live.antigravityApp == nil)

        let m = try Machine()
        let said = Said()
        let deps = Gate.Dependencies.live(m.env, out: { said.add($0) })
        #expect(deps.probe.dataFolder == m.env.appSupport)
        #expect(deps.lock.dataFolder == m.env.appSupport)
        #expect(deps.probe.owner == getuid())
        #expect(deps.lock.owner == getuid())
        #expect(deps.lock.ownGroup == getpgrp())
        #expect(deps.probe.defaultFolders == [.claude: m.env.defaultFolder, .codex: m.env.defaultCodexHome,
                                              .grok: m.env.defaultGrokHome,
                                              .antigravity: m.env.defaultAntigravityHome])
        #expect(try deps.probe.registry() == Registry())
        deps.out("a line")
        #expect(said.all == ["a line"])
    }
}
