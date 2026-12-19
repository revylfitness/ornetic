import Darwin
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The runner that starts a login's command-line tool: what it hands over to be run, the order of its steps,
/// what a failed start leaves behind, and how the tool is stopped.
///
/// No real tool is run. The file that stands for one is the system's shell, a native program whose identity is
/// taken from the file as it is; given the fixed arguments it runs the small script of that name from the one
/// folder on the child's search path, so the script sees exactly what the tool would have been given. The data
/// folder, the home folder and the account folder are temporary. Tests end only children they started.
@Suite struct AccountLoginRunnerTests {
    typealias Lock = AccountLoginLock
    typealias Runner = AccountLoginRunner

    static let limit: TimeInterval = 10
    /// The file that stands for a tool.
    static let shell = "/bin/sh"

    static func waitUntil(_ limit: TimeInterval = limit, _ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(limit)
        while !done() {
            if Date() >= end { return false }
            usleep(10_000)
        }
        return true
    }

    /// Whether no process has this id any more. Nothing is sent: the system is only asked.
    static func gone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

    /// The record in what was read, or nil when there is none that can be read.
    static func recorded(_ state: Lock.RecordState) -> Lock.Record? {
        if case .record(let record) = state { record } else { nil }
    }

    static func kind(_ output: StreamedOutput) -> String {
        switch output {
        case .nullDevice: "null"
        case .pieces: "pieces"
        case .discarded: "discarded"
        }
    }

    /// A number for the thread that asks, which no other thread has while that thread lives.
    static func thisThread() -> mach_port_t { pthread_mach_thread_np(pthread_self()) }

    /// The identity of a program file, read from the file as it is now.
    static func identity(of path: String) throws -> CLIIdentity {
        var st = stat()
        try #require(lstat(path, &st) == 0)
        return CLIIdentity(
            realPath: path, device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino),
            size: Int64(st.st_size), modifiedSeconds: Int64(st.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(st.st_mtimespec.tv_nsec), sha256: String(repeating: "0", count: 64))
    }

    static func setModified(_ url: URL, seconds: Int, nanoseconds: Int) throws {
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: seconds, tv_nsec: nanoseconds)]
        try #require(utimensat(AT_FDCWD, url.path, &times, 0) == 0)
    }

    /// A value that several threads may read and change.
    final class Kept<T: Sendable>: @unchecked Sendable {   // `value` is touched only while holding `lock`
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func change(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    /// What one start gave, with everything its callbacks were handed.
    struct Run {
        let result: Result<Runner.Started, Runner.Failure>
        let pieces: Kept<[Data]>
        let ends: Kept<[StreamedEnd]>

        var started: Runner.Started? { if case .success(let started) = result { started } else { nil } }
        var failure: Runner.Failure? { if case .failure(let failure) = result { failure } else { nil } }
        var text: String { String(decoding: pieces.get().reduce(Data(), +), as: UTF8.self) }

        func firstEnd(within limit: TimeInterval = AccountLoginRunnerTests.limit) -> StreamedEnd? {
            _ = AccountLoginRunnerTests.waitUntil(limit) { !ends.get().isEmpty }
            return ends.get().first
        }
    }

    /// Stands in for the system's start. It starts nothing and notes what the runner does with what it gives.
    final class Fake: @unchecked Sendable {   // every stored `var` is read and written only while holding `lock`
        /// No process can have this id, and nothing here ever signals it.
        static let pid: pid_t = 1_999_999_001
        static let start: UInt64 = 1_700_000_000_000_000
        /// The process table as the runner's record is to see it: the id above started at the time above.
        static let known: @Sendable (pid_t) -> Lock.ProcessStart = { $0 == pid ? .at(start) : .noProcess }

        private let lock = NSLock()
        private var noted: [String] = []
        private var orders: [Runner.Order] = []
        private var endings: [@Sendable (StreamedEnd) -> Void] = []
        private var set = Settings()

        struct Settings {
            var fails = false
            var resumes = true
            var stops = true
            var early: StreamedEnd?
            var onResume: @Sendable () -> Void = {}
            var onStop: @Sendable () -> Void = {}
        }

        /// Whether the start itself fails.
        var fails: Bool {
            get { lock.withLock { set.fails } }
            set { lock.withLock { set.fails = newValue } }
        }
        /// What letting the tool run answers.
        var resumes: Bool {
            get { lock.withLock { set.resumes } }
            set { lock.withLock { set.resumes = newValue } }
        }
        /// What a stop answers.
        var stops: Bool {
            get { lock.withLock { set.stops } }
            set { lock.withLock { set.stops = newValue } }
        }
        /// An end that is reported before the start has returned.
        var early: StreamedEnd? {
            get { lock.withLock { set.early } }
            set { lock.withLock { set.early = newValue } }
        }
        /// Runs when the tool is let run.
        var onResume: @Sendable () -> Void {
            get { lock.withLock { set.onResume } }
            set { lock.withLock { set.onResume = newValue } }
        }
        /// Runs when the tool is told to stop, before the stop answers.
        var onStop: @Sendable () -> Void {
            get { lock.withLock { set.onStop } }
            set { lock.withLock { set.onStop = newValue } }
        }

        var events: [String] { lock.withLock { noted } }
        func note(_ event: String) { lock.withLock { noted.append(event) } }
        var order: Runner.Order? { lock.withLock { orders.last } }
        var launches: Int { lock.withLock { orders.count } }
        var ended: (@Sendable (StreamedEnd) -> Void)? { lock.withLock { endings.last } }

        var launch: Runner.Launch {
            { [self] order, ended in
                lock.withLock {
                    noted.append("launch")
                    orders.append(order)
                    endings.append(ended)
                }
                if fails { return .failure(.start(ENOENT)) }
                if let early { ended(early) }
                return .success(Runner.Paused(
                    pid: Self.pid, group: Self.pid,
                    resume: { [self] in
                        note("resume")
                        onResume()
                        return resumes
                    },
                    stop: { [self] in
                        note("stop")
                        onStop()
                        return stops
                    }))
            }
        }
    }

    /// One test's folders, its lock, and every child the real start gave it.
    final class Stage {
        let root: URL
        let home: URL
        let data: URL
        let bin: URL
        let attempt: URL
        let account: URL
        let out: URL
        let env: PDEnvironment
        let relay: AccountLoginEnvironment.Relay
        /// What stands for Ornetic's own environment: five values a login takes over, and others it must not.
        let parent: [String: String]
        /// Every child the real start made, so that none outlives its test.
        let seen = Kept<[Runner.Paused]>([])

        init() throws {
            let made = FileManager.default.temporaryDirectory
                .appendingPathComponent("pd-runner-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            root = URL(fileURLWithPath: try FileOps.strictRealPath(made))
            home = root.appendingPathComponent("home")
            data = root.appendingPathComponent("data")
            bin = root.appendingPathComponent("bin")
            attempt = root.appendingPathComponent("attempt")
            account = root.appendingPathComponent("account")
            out = root.appendingPathComponent("out")
            for folder in [home, data, bin, attempt, account, out] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            // The child's search path is this one folder, so nothing of the system's is ever found on it.
            env = PDEnvironment(home: home, appSupport: data, childPATH: bin.path)
            relay = AccountLoginEnvironment.Relay(browser: bin.appendingPathComponent("open-link").path,
                                                  socket: root.appendingPathComponent("relay.sock").path)
            parent = [
                "USER": "tester", "LOGNAME": "tester-name", "TMPDIR": "/tmp/pd-runner-tmp", "SHELL": "/bin/sh",
                "LANG": "C", "HOME": "/decoy/home", "PATH": "/decoy/bin", "DECOY_TOKEN": "decoy-value",
                "CLAUDE_CONFIG_DIR": "/decoy/claude", "CODEX_HOME": "/decoy/codex", "BROWSER": "/decoy/browser",
            ]
            // Both names lead to a script that does nothing until a test writes its own.
            try script("auth", "exit 0")
            try script("login", "exit 0")
        }

        /// Ends whatever is left, then removes the folders for good.
        func finish() {
            for paused in seen.get() { _ = paused.stop() }
            _ = chmod(data.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }

        func path(_ name: String) -> String { out.appendingPathComponent(name).path }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: path(name)) }
        func text(_ name: String) -> String? { try? String(contentsOfFile: path(name), encoding: .utf8) }
        func lines(_ name: String) -> [String] { (text(name) ?? "").split(separator: "\n").map(String.init) }
        func touch(_ name: String) { FileManager.default.createFile(atPath: path(name), contents: Data()) }

        /// Writes the script that the stand-in runs for one of the two first arguments.
        func script(_ name: String, _ body: String) throws {
            let file = bin.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        /// The script's name for a tool: the first of its fixed arguments.
        static func scriptName(_ tool: Identity.Tool) -> String { tool == .claude ? "auth" : "login" }

        /// A script line that puts text into a file of the test's in one step, so a reader never sees half.
        func put(_ what: String, into name: String) -> String {
            "\(what) > '\(path(name)).part' && /bin/mv '\(path(name)).part' '\(path(name))'"
        }

        func ref(_ tool: Identity.Tool, isDefault: Bool = false) throws -> AccountRef {
            var st = stat()
            try #require(lstat(account.path, &st) == 0)
            return AccountRef(slug: "work", tool: tool, isDefault: isDefault, recordedPath: account.path,
                              realPath: account.path,
                              folder: DirIdentity(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino)))
        }

        /// The lock's surroundings: the real process table and clock, this test's data folder, short waits,
        /// and no way to signal anything.
        func deps(processStart: @escaping @Sendable (pid_t) -> Lock.ProcessStart = { Lock.tableStart($0) })
            -> Lock.Dependencies {
            Lock.Dependencies(
                dataFolder: data, owner: getuid(), ownGroup: getpgrp(),
                boot: { Lock.liveBoot() },
                processStart: processStart,
                groupHasMembers: { Subprocess.groupAlive($0) },
                signalGroup: { _, _ in },
                pause: { Thread.sleep(forTimeInterval: max(0, $0)) },
                now: { UInt64(max(0, Date().timeIntervalSince1970) * 1_000_000) },
                grace: 0.4, confirmLimit: 1)
        }

        func take(_ purpose: Lock.Purpose = .attempt, _ deps: Lock.Dependencies? = nil) throws -> Lock.Held {
            try #require(Lock.take(for: purpose, deps ?? self.deps()).held)
        }

        /// The real start, which also keeps what it made.
        var watched: Runner.Launch {
            { [seen] order, ended in
                let result = Runner.live(order, ended)
                if case .success(let paused) = result { seen.change { $0.append(paused) } }
                return result
            }
        }

        /// The environment a login of this account is to get, written out by hand.
        func expectedEnvironment(_ tool: Identity.Tool) -> Set<String> {
            var values = [
                "HOME": env.home.path, "PATH": bin.path, "USER": "tester", "LOGNAME": "tester-name",
                "TMPDIR": "/tmp/pd-runner-tmp", "SHELL": "/bin/sh", "LANG": "C", "TERM": "dumb", "NO_COLOR": "1",
                "DISABLE_AUTOUPDATER": "1",
            ]
            if tool == .claude {
                values["BROWSER"] = relay.browser
                values["ORNETIC_LOGIN_SOCKET"] = relay.socket
                values["CLAUDE_CONFIG_DIR"] = URL(fileURLWithPath: account.path).standardizedFileURL.path
            } else {
                values["CODEX_HOME"] = account.path
            }
            return Set(values.map { "\($0.key)=\($0.value)" })
        }

        /// Starts with exactly what is given.
        func start(_ ref: AccountRef, cli: CLIIdentity, relay: AccountLoginEnvironment.Relay?, attemptFolder: URL?,
                   holding held: Lock.Held, _ deps: Lock.Dependencies,
                   mayResume: @escaping @Sendable () -> Bool = { true }, launch: Runner.Launch? = nil) -> Run {
            let pieces = Kept<[Data]>([])
            let ends = Kept<[StreamedEnd]>([])
            let result = Runner.start(
                ref, cli: cli, relay: relay, attemptFolder: attemptFolder, holding: held, lock: deps, env: env,
                parent: parent, mayResume: mayResume,
                output: { piece in pieces.change { $0.append(piece) } },
                ended: { end in ends.change { $0.append(end) } },
                launch: launch ?? watched)
            return Run(result: result, pieces: pieces, ends: ends)
        }

        /// Starts a tool with the relay and the folder that fit it, and the shell standing for its file.
        func begin(_ tool: Identity.Tool, cli: CLIIdentity? = nil, holding held: Lock.Held, _ deps: Lock.Dependencies,
                   mayResume: @escaping @Sendable () -> Bool = { true }, launch: Runner.Launch? = nil) throws -> Run {
            start(try ref(tool), cli: try cli ?? AccountLoginRunnerTests.identity(of: AccountLoginRunnerTests.shell),
                  relay: tool == .claude ? relay : nil, attemptFolder: tool == .claude ? attempt : nil,
                  holding: held, deps, mayResume: mayResume, launch: launch)
        }
    }

    // MARK: What is run

    @Test func theFixedArgumentsAreTheTwoApprovedCommands() {
        #expect(LoginArguments.claudeCode == ["auth", "login"])
        #expect(LoginArguments.codex == ["login", "--device-auth"])
    }

    @Test(arguments: [Identity.Tool.claude, .codex])
    func theToolGetsItsFixedArgumentsAndNothingElse(_ tool: Identity.Tool) throws {
        let stage = try Stage()
        defer { stage.finish() }
        let mine = Stage.scriptName(tool)
        let other = Stage.scriptName(tool == .claude ? .codex : .claude)
        try stage.script(mine, """
            { printf '%s\\n' "$0" "$#"; for each in "$@"; do printf '%s\\n' "$each"; done; } > '\(stage.path("args.part"))'
            /bin/mv '\(stage.path("args.part"))' '\(stage.path("args"))'
            exit 0
            """)
        try stage.script(other, ": > '\(stage.path("the-other-tool-ran"))'")
        let deps = stage.deps()
        let run = try stage.begin(tool, holding: try stage.take(), deps)
        #expect(run.started != nil)
        #expect(Self.waitUntil { stage.exists("args") })
        // The name the shell was given first, how many came after it, and each of those.
        #expect(stage.lines("args") == (tool == .claude ? ["auth", "1", "login"] : ["login", "1", "--device-auth"]))
        #expect(run.firstEnd() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(!stage.exists("the-other-tool-ran"))
    }

    @Test(arguments: [Identity.Tool.claude, .codex])
    func whatIsHandedOverIsTheIdentifiedFileTheFixedListAndTheBuiltEnvironment(_ tool: Identity.Tool) throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = stage.deps(processStart: Fake.known)
        let cli = try Self.identity(of: Self.shell)
        let run = try stage.begin(tool, cli: cli, holding: try stage.take(), deps, launch: fake.launch)
        #expect(run.started != nil)
        let order = try #require(fake.order)
        #expect(fake.launches == 1)
        #expect(order.program == cli.realPath)
        #expect(order.program == "/bin/sh")
        #expect(order.arguments == (tool == .claude ? ["auth", "login"] : ["login", "--device-auth"]))
        let built = try #require(AccountLoginEnvironment.build(
            for: try stage.ref(tool), relay: tool == .claude ? stage.relay : nil, stage.env, parent: stage.parent))
        #expect(order.environment == built.list)
        #expect(Set(order.environment) == stage.expectedEnvironment(tool))
        #expect(order.environment.count == stage.expectedEnvironment(tool).count)
        #expect(order.folder == (tool == .claude ? stage.attempt.path : "/"))
        #expect(Self.kind(order.output) == (tool == .claude ? "null" : "pieces"))
        #expect(Self.kind(order.errors) == (tool == .claude ? "null" : "discarded"))
        // The times a stop may take are the lock's own.
        #expect(order.timing == StreamTiming(grace: 0.4, confirm: 1))
    }

    @Test(arguments: [Identity.Tool.claude, .codex])
    func theChildSeesExactlyTheLoginEnvironment(_ tool: Identity.Tool) throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script(Stage.scriptName(tool), stage.put("/usr/bin/env", into: "environment"))
        let run = try stage.begin(tool, holding: try stage.take(), stage.deps())
        #expect(run.started != nil)
        #expect(Self.waitUntil { stage.exists("environment") })
        // The shell that runs the script adds these names by itself.
        let shellsOwn: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_"]
        let seen = Set(stage.lines("environment").filter { line in
            !shellsOwn.contains(String(line.prefix { $0 != "=" }))
        })
        #expect(seen == stage.expectedEnvironment(tool))
        #expect(!(stage.text("environment") ?? "decoy").contains("decoy"))
        #expect(run.firstEnd() == StreamedEnd(how: .exited(0), groupGone: true))
    }

    /// The script lines that note where the child is and what its three streams are.
    static func surroundings(_ stage: Stage) -> String {
        """
        input=other; output=other; errors=other
        [ /dev/fd/0 -ef /dev/null ] && input=null
        [ /dev/fd/1 -ef /dev/null ] && output=null
        [ /dev/fd/2 -ef /dev/null ] && errors=null
        [ -p /dev/fd/0 ] && input=pipe
        [ -p /dev/fd/1 ] && output=pipe
        [ -p /dev/fd/2 ] && errors=pipe
        \(stage.put("printf '%s\\n' \"$(pwd -P)\" \"$input\" \"$output\" \"$errors\"", into: "surroundings"))
        echo said-on-output
        echo said-on-errors >&2
        exit 0
        """
    }

    @Test func claudeCodeStartsInTheAttemptFolderConnectedToNothing() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("auth", Self.surroundings(stage))
        let run = try stage.begin(.claude, holding: try stage.take(), stage.deps())
        #expect(run.started != nil)
        #expect(Self.waitUntil { stage.exists("surroundings") })
        #expect(stage.lines("surroundings") == [stage.attempt.path, "null", "null", "null"])
        #expect(run.firstEnd() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(run.pieces.get().isEmpty)
    }

    @Test func codexStartsInTheTopFolderAndOnlyItsOutputArrives() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("login", Self.surroundings(stage))
        let run = try stage.begin(.codex, holding: try stage.take(), stage.deps())
        #expect(run.started != nil)
        #expect(Self.waitUntil { stage.exists("surroundings") })
        #expect(stage.lines("surroundings") == ["/", "null", "pipe", "pipe"])
        #expect(run.firstEnd() == StreamedEnd(how: .exited(0), groupGone: true))
        // The pipes are read to their end before the end is reported.
        #expect(run.text == "said-on-output\n")
        #expect(!run.text.contains("errors"))
    }

    @Test func theChildLeadsAGroupOtherThanThisProcesss() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("login", stage.put("/bin/ps -o pid=,pgid= -p $$", into: "ids"))
        let run = try stage.begin(.codex, holding: try stage.take(), stage.deps())
        let started = try #require(run.started)
        #expect(started.group == started.pid)
        #expect(started.group != getpgrp())
        #expect(started.group > 1)
        #expect(Self.waitUntil { stage.exists("ids") })
        let ids = (stage.text("ids") ?? "").split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        #expect(ids == ["\(started.pid)", "\(started.pid)"])
        #expect(run.firstEnd() == StreamedEnd(how: .exited(0), groupGone: true))
    }

    // MARK: The record comes first

    @Test(arguments: [Identity.Tool.claude, .codex])
    func theRecordIsOnDiskBeforeTheChildHasRunAnything(_ tool: Identity.Tool) throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script(Stage.scriptName(tool), """
            \(stage.put("echo $$", into: "ran"))
            while [ ! -e '\(stage.path("go"))' ]; do /bin/sleep 0.05; done
            exit 0
            """)
        let deps = stage.deps()
        let ran = stage.path("ran")
        let atTheQuestion = Kept<[Lock.RecordState]>([])
        let ranByThen = Kept<[Bool]>([])
        let run = try stage.begin(tool, holding: try stage.take(), deps, mayResume: {
            // A child that was let run too early has written its file long before this wait is over.
            usleep(300_000)
            atTheQuestion.change { $0.append(Lock.readRecord(deps)) }
            ranByThen.change { $0.append(FileManager.default.fileExists(atPath: ran)) }
            return true
        })
        let started = try #require(run.started)
        #expect(ranByThen.get() == [false])
        let states = atTheQuestion.get()
        #expect(states.count == 1)
        guard case .record(let record)? = states.first else {
            Issue.record("no record was on disk when the runner asked whether the tool may run")
            return
        }
        #expect(record.tool == tool)
        #expect(record.pid == started.pid)
        #expect(record.group == started.group)
        #expect(record.startTime == started.started)
        #expect(Lock.ProcessStart.at(record.startTime) == Lock.tableStart(started.pid))
        #expect(record.bootTime == Lock.liveBoot()?.mark)
        // Only now does the child run, and it is the very process the record names.
        #expect(Self.waitUntil { stage.exists("ran") })
        #expect(stage.lines("ran") == ["\(started.pid)"])
        #expect(Lock.readRecord(deps) == .record(record))
        stage.touch("go")
        #expect(run.firstEnd() == StreamedEnd(how: .exited(0), groupGone: true))
    }

    @Test func theStepsRunInOrderAndAStartedToolKeepsItsRecord() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = stage.deps(processStart: Fake.known)
        let states = Kept<[String: Lock.RecordState]>([:])
        fake.onResume = { states.change { $0["resume"] = Lock.readRecord(deps) } }
        let run = try stage.begin(.codex, holding: try stage.take(), deps, mayResume: {
            fake.note("asked")
            states.change { $0["asked"] = Lock.readRecord(deps) }
            return true
        }, launch: fake.launch)
        let started = try #require(run.started)
        #expect(fake.events == ["launch", "asked", "resume"])
        let expected = Lock.RecordState.record(Lock.Record(
            tool: .codex, pid: Fake.pid, startTime: Fake.start, group: Fake.pid,
            bootTime: try #require(Lock.liveBoot()).mark,
            created: Self.recorded(Lock.readRecord(deps))?.created ?? 0))
        #expect(states.get()["asked"] == expected)
        #expect(states.get()["resume"] == expected)
        #expect(started.pid == Fake.pid)
        #expect(started.group == Fake.pid)
        #expect(started.started == Fake.start)

        // The handle's stop is the tool's own stop, with its answer as it is, and the record stays through it.
        #expect(started.stop())
        #expect(fake.events == ["launch", "asked", "resume", "stop"])
        fake.stops = false
        #expect(!started.stop())
        #expect(fake.events == ["launch", "asked", "resume", "stop", "stop"])
        #expect(Lock.readRecord(deps) == expected)
        #expect(run.ends.get().isEmpty)
    }

    @Test func theStartTimeHandedBackIsTheOneInTheSavedRecord() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        // The process table gives a later time each time it is asked, so a second reading would differ.
        let asked = Kept<UInt64>(0)
        let deps = stage.deps(processStart: { pid in
            guard pid == Fake.pid else { return .noProcess }
            asked.change { $0 += 1 }
            return .at(Fake.start + asked.get())
        })
        let run = try stage.begin(.claude, holding: try stage.take(), deps, launch: fake.launch)
        let started = try #require(run.started)
        let record = try #require(Self.recorded(Lock.readRecord(deps)))
        #expect(asked.get() >= 1)
        #expect(started.started == record.startTime)
        #expect(started.started > Fake.start)
        // Asking the table again gives another time; what was handed back stays the record's.
        #expect(deps.processStart(Fake.pid) != .at(started.started))
    }

    // MARK: Starts that fail

    @Test func aRecordThatCannotBeSavedMeansTheChildNeverRanAndIsGone() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("auth", stage.put("echo $$", into: "ran"))
        let deps = stage.deps()
        let held = try stage.take()
        // Nothing new can be made in the data folder any more.
        #expect(chmod(stage.data.path, 0o500) == 0)
        let asked = Kept<[Bool]>([])
        let run = try stage.begin(.claude, holding: held, deps, mayResume: {
            asked.change { $0.append(true) }
            return true
        })
        #expect(run.failure == Runner.Failure(step: .record, ending: .confirmedGone, recordRemains: false))
        #expect(run.failure?.shown == .couldNotStart)
        let made = stage.seen.get()
        #expect(made.count == 1)
        for paused in made {
            #expect(Self.gone(paused.pid))
            #expect(!Subprocess.groupAlive(paused.group))
        }
        #expect(!stage.exists("ran"))
        #expect(asked.get().isEmpty)
        #expect(Lock.readRecord(deps) == .absent)
        #expect(run.ends.get().isEmpty)
        #expect(run.pieces.get().isEmpty)
    }

    @Test func aStartTimeThatCannotBeReadMeansNoRecordAndNoRun() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("login", stage.put("echo $$", into: "ran"))
        let deps = stage.deps(processStart: { _ in .unknown })
        let run = try stage.begin(.codex, holding: try stage.take(), deps)
        #expect(run.failure == Runner.Failure(step: .record, ending: .confirmedGone, recordRemains: false))
        let made = stage.seen.get()
        #expect(made.count == 1)
        for paused in made {
            #expect(Self.gone(paused.pid))
            #expect(!Subprocess.groupAlive(paused.group))
        }
        #expect(!stage.exists("ran"))
        #expect(Lock.readRecord(deps) == .absent)
        #expect(run.ends.get().isEmpty)
    }

    @Test func aHoldOfAnotherLockSavesNothingAndTheChildNeverRuns() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let elsewhere = try Stage()
        defer { elsewhere.finish() }
        try stage.script("login", stage.put("echo $$", into: "ran"))
        let deps = stage.deps()
        // A login's hold, but of the lock in another data folder.
        let run = try stage.begin(.codex, holding: try elsewhere.take(), deps)
        #expect(run.failure == Runner.Failure(step: .record, ending: .confirmedGone, recordRemains: false))
        let made = stage.seen.get()
        #expect(made.count == 1)
        for paused in made { #expect(Self.gone(paused.pid)) }
        #expect(!stage.exists("ran"))
        #expect(Lock.readRecord(deps) == .absent)
        #expect(Lock.readRecord(elsewhere.deps()) == .absent)
    }

    @Test(arguments: [Identity.Tool.claude, .codex])
    func aStartThatIsCalledOffKillsThePausedChildAndTakesItsRecordBack(_ tool: Identity.Tool) throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script(Stage.scriptName(tool), """
            \(stage.put("echo $$", into: "ran"))
            echo said-on-output
            """)
        let deps = stage.deps()
        let atTheQuestion = Kept<[Lock.RecordState]>([])
        let run = try stage.begin(tool, holding: try stage.take(), deps, mayResume: {
            atTheQuestion.change { $0.append(Lock.readRecord(deps)) }
            return false
        })
        #expect(run.failure == Runner.Failure(step: .calledOff, ending: .confirmedGone, recordRemains: false))
        #expect(run.failure?.shown == nil)
        let made = stage.seen.get()
        #expect(made.count == 1)
        let states = atTheQuestion.get()
        #expect(states.count == 1)
        for paused in made {
            // The record was there, naming this child, while the question was asked.
            if case .record(let record)? = states.first {
                #expect(record.pid == paused.pid)
                #expect(record.group == paused.group)
                #expect(record.tool == tool)
            } else {
                Issue.record("no record was on disk when the runner asked whether the tool may run")
            }
            #expect(Self.gone(paused.pid))
            #expect(!Subprocess.groupAlive(paused.group))
        }
        #expect(!stage.exists("ran"))
        #expect(Lock.readRecord(deps) == .absent)
        #expect(run.ends.get().isEmpty)
        #expect(run.pieces.get().isEmpty)
    }

    @Test func afterAFailedStartTheRecordGoesOnlyWhenTheToolIsConfirmedGone() throws {
        /// When the tool's start time can be read, which a record cannot be made without.
        enum Makes { case always, notAtFirst, never }
        struct Case {
            let name: String
            var makes = Makes.always
            var may = true
            var resumes = true
            let stops: Bool
            let expected: Runner.Failure
            let shown: AccountLoginFailure?
            let events: [String]
        }
        let cases = [
            Case(name: "called off, gone", may: false, stops: true,
                 expected: Runner.Failure(step: .calledOff, ending: .confirmedGone, recordRemains: false),
                 shown: nil, events: ["launch", "asked", "stop"]),
            Case(name: "called off, not confirmed", may: false, stops: false,
                 expected: Runner.Failure(step: .calledOff, ending: .notConfirmed, recordRemains: true),
                 shown: .stopUnconfirmed, events: ["launch", "asked", "stop"]),
            Case(name: "not resumed, gone", resumes: false, stops: true,
                 expected: Runner.Failure(step: .resume, ending: .confirmedGone, recordRemains: false),
                 shown: .couldNotStart, events: ["launch", "asked", "resume", "stop"]),
            Case(name: "not resumed, not confirmed", resumes: false, stops: false,
                 expected: Runner.Failure(step: .resume, ending: .notConfirmed, recordRemains: true),
                 shown: .stopUnconfirmed, events: ["launch", "asked", "resume", "stop"]),
            Case(name: "no record, gone", makes: .never, stops: true,
                 expected: Runner.Failure(step: .record, ending: .confirmedGone, recordRemains: false),
                 shown: .couldNotStart, events: ["launch", "stop"]),
            // The tool may still be there, so the record is tried a second time. It fails again: nothing is
            // on disk, and the failure says so.
            Case(name: "no record either time, not confirmed", makes: .never, stops: false,
                 expected: Runner.Failure(step: .record, ending: .notConfirmed, recordRemains: false),
                 shown: .stopUnconfirmed, events: ["launch", "stop"]),
            // The second time it works: the tool that may still be there can be found by a later start.
            Case(name: "no record at first, not confirmed", makes: .notAtFirst, stops: false,
                 expected: Runner.Failure(step: .record, ending: .notConfirmed, recordRemains: true),
                 shown: .stopUnconfirmed, events: ["launch", "stop"]),
            // A tool that is confirmed gone needs no record, so there is no second time.
            Case(name: "no record at first, gone", makes: .notAtFirst, stops: true,
                 expected: Runner.Failure(step: .record, ending: .confirmedGone, recordRemains: false),
                 shown: .couldNotStart, events: ["launch", "stop"]),
        ]
        for each in cases {
            let stage = try Stage()
            defer { stage.finish() }
            let fake = Fake()
            fake.resumes = each.resumes
            fake.stops = each.stops
            fake.early = StreamedEnd(how: .signaled(SIGKILL), groupGone: true)
            // Each time a record is made, the tool's start time is asked for once.
            let looks = Kept<Int>(0)
            let makes = each.makes
            let deps = stage.deps(processStart: { pid in
                looks.change { $0 += 1 }
                switch makes {
                case .always: return Fake.known(pid)
                case .notAtFirst: return looks.get() > 1 ? Fake.known(pid) : .unknown
                case .never: return .unknown
                }
            })
            let may = each.may
            let run = try stage.begin(.codex, holding: try stage.take(), deps, mayResume: {
                fake.note("asked")
                return may
            }, launch: fake.launch)
            #expect(run.failure == each.expected, "\(each.name)")
            #expect(run.failure?.shown == each.shown, "\(each.name)")
            #expect(fake.events == each.events, "\(each.name)")
            // The record is made a second time only when it was not made the first time and the tool could
            // not be confirmed gone.
            #expect(looks.get() == (each.makes != .always && !each.stops ? 2 : 1), "\(each.name)")
            // What the failure says about the record is what is on disk.
            let state = Lock.readRecord(deps)
            let somethingThere = state != Lock.RecordState.absent
            #expect(somethingThere == each.expected.recordRemains, "\(each.name)")
            if each.expected.recordRemains {
                guard case .record(let record) = state else {
                    Issue.record("\(each.name): the record that stays cannot be read")
                    continue
                }
                #expect(record.pid == Fake.pid, "\(each.name)")
                #expect(record.group == Fake.pid, "\(each.name)")
                #expect(record.startTime == Fake.start, "\(each.name)")
                #expect(record.tool == .codex, "\(each.name)")
            }
            // Nothing a failed start's tool says or ends with reaches the caller, then or later.
            fake.ended?(StreamedEnd(how: .signaled(SIGKILL), groupGone: true))
            if case .pieces(let deliver)? = fake.order?.output { deliver(Data("late".utf8)) }
            usleep(50_000)
            #expect(run.ends.get().isEmpty, "\(each.name)")
            #expect(run.pieces.get().isEmpty, "\(each.name)")
        }
    }

    @Test func aRecordThatCouldNotBeSavedIsSavedOnceMoreWhenTheToolCannotBeConfirmedGone() throws {
        struct Case {
            let name: String
            /// Whether the data folder takes new files again by the time the tool has been told to stop.
            let opens: Bool
            let stops: Bool
            let expected: Runner.Failure
            let shown: AccountLoginFailure?
        }
        let cases = [
            // Saving fails both times: nothing is on disk, and the failure says so. Only the lock that the
            // caller still holds keeps another login from starting beside a tool that may still be there.
            Case(name: "saving fails both times", opens: false, stops: false,
                 expected: Runner.Failure(step: .record, ending: .notConfirmed, recordRemains: false),
                 shown: .stopUnconfirmed),
            Case(name: "saving fails once and then works", opens: true, stops: false,
                 expected: Runner.Failure(step: .record, ending: .notConfirmed, recordRemains: true),
                 shown: .stopUnconfirmed),
            // Saving would work by now, but a tool that is confirmed gone gets no record.
            Case(name: "saving would work again and the tool is gone", opens: true, stops: true,
                 expected: Runner.Failure(step: .record, ending: .confirmedGone, recordRemains: false),
                 shown: .couldNotStart),
        ]
        for each in cases {
            let stage = try Stage()
            defer { stage.finish() }
            let fake = Fake()
            fake.stops = each.stops
            let deps = stage.deps(processStart: Fake.known)
            let held = try stage.take()
            // Nothing new can be made in the data folder, so the record cannot be saved.
            #expect(chmod(stage.data.path, 0o500) == 0, "\(each.name)")
            let folder = stage.data.path
            let opens = each.opens
            let atTheStop = Kept<[Lock.RecordState]>([])
            fake.onStop = {
                atTheStop.change { $0.append(Lock.readRecord(deps)) }
                if opens { _ = chmod(folder, 0o700) }
            }
            let asked = Kept<Int>(0)
            let run = try stage.begin(.codex, holding: held, deps, mayResume: {
                asked.change { $0 += 1 }
                return true
            }, launch: fake.launch)
            #expect(run.failure == each.expected, "\(each.name)")
            #expect(run.failure?.shown == each.shown, "\(each.name)")
            // The tool was stopped once, never let run, and nobody was asked whether it may.
            #expect(fake.events == ["launch", "stop"], "\(each.name)")
            #expect(asked.get() == 0, "\(each.name)")
            // Nothing was on disk when the tool was told to stop: the first save had failed.
            #expect(atTheStop.get() == [.absent], "\(each.name)")
            let state = Lock.readRecord(deps)
            if each.expected.recordRemains {
                #expect(Self.recorded(state)?.pid == Fake.pid, "\(each.name)")
                #expect(Self.recorded(state)?.group == Fake.pid, "\(each.name)")
                #expect(Self.recorded(state)?.startTime == Fake.start, "\(each.name)")
                #expect(Self.recorded(state)?.tool == .codex, "\(each.name)")
            } else {
                #expect(state == .absent, "\(each.name)")
            }
            // No half-made file is left beside the record's place.
            let left = try FileManager.default.contentsOfDirectory(atPath: folder)
            #expect(left.filter { $0.contains("pd-tmp") }.isEmpty, "\(each.name)")
            #expect(run.ends.get().isEmpty, "\(each.name)")
            #expect(run.pieces.get().isEmpty, "\(each.name)")
        }
    }

    @Test func whatAFailedStartSaysOfTheRecordIsWhatIsOnDiskAfterIt() throws {
        // A record that this start saved is gone by the time the tool could not be confirmed gone. The start
        // has every reason to think its record is still there, and says what is there: nothing.
        do {
            let stage = try Stage()
            defer { stage.finish() }
            let fake = Fake()
            fake.stops = false
            let deps = stage.deps(processStart: Fake.known)
            let place = stage.data.appendingPathComponent("login-attempt.json").path
            let atTheStop = Kept<[Bool]>([])
            fake.onStop = {
                atTheStop.change { $0.append(Self.recorded(Lock.readRecord(deps))?.pid == Fake.pid) }
                _ = unlink(place)
            }
            let run = try stage.begin(.codex, holding: try stage.take(), deps, mayResume: { false },
                                      launch: fake.launch)
            #expect(run.failure == Runner.Failure(step: .calledOff, ending: .notConfirmed, recordRemains: false))
            #expect(run.failure?.shown == .stopUnconfirmed)
            #expect(atTheStop.get() == [true])
            #expect(Lock.readRecord(deps) == .absent)
        }
        // A record that cannot be taken away stays, though the tool is confirmed gone, and the start says so.
        do {
            let stage = try Stage()
            defer { stage.finish() }
            let fake = Fake()
            let deps = stage.deps(processStart: Fake.known)
            let folder = stage.data.path
            fake.onStop = { _ = chmod(folder, 0o500) }
            let run = try stage.begin(.codex, holding: try stage.take(), deps, mayResume: { false },
                                      launch: fake.launch)
            #expect(run.failure == Runner.Failure(step: .calledOff, ending: .confirmedGone, recordRemains: true))
            #expect(run.failure?.shown == nil)
            #expect(Self.recorded(Lock.readRecord(deps))?.pid == Fake.pid)
        }
        // No record can be made, either time, and something that is no record turns up under the record's
        // name while the tool is being stopped. The start saved nothing, and says what is there: something.
        do {
            let stage = try Stage()
            defer { stage.finish() }
            let fake = Fake()
            fake.stops = false
            let deps = stage.deps(processStart: { _ in .unknown })
            let place = stage.data.appendingPathComponent("login-attempt.json")
            fake.onStop = { _ = try? Data("not a record".utf8).write(to: place) }
            let run = try stage.begin(.codex, holding: try stage.take(), deps, launch: fake.launch)
            #expect(run.failure == Runner.Failure(step: .record, ending: .notConfirmed, recordRemains: true))
            #expect(run.failure?.shown == .stopUnconfirmed)
            #expect(Lock.readRecord(deps) == .unreadable)
        }
    }

    @Test func aStartTheSystemRefusesStartsNothingAndSavesNothing() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        fake.fails = true
        let deps = stage.deps(processStart: Fake.known)
        let asked = Kept<[Bool]>([])
        let run = try stage.begin(.codex, holding: try stage.take(), deps, mayResume: {
            asked.change { $0.append(true) }
            return true
        }, launch: fake.launch)
        #expect(run.failure == Runner.Failure(step: .launch, ending: .nothingStarted, recordRemains: false))
        #expect(run.failure?.shown == .couldNotStart)
        #expect(fake.events == ["launch"])
        #expect(asked.get().isEmpty)
        #expect(Lock.readRecord(deps) == .absent)
        // Nothing of a start that never happened reaches the caller, whatever comes through later.
        fake.ended?(StreamedEnd(how: .lost, groupGone: false))
        if case .pieces(let deliver)? = fake.order?.output { deliver(Data("late".utf8)) }
        #expect(run.ends.get().isEmpty)
        #expect(run.pieces.get().isEmpty)
    }

    /// A file that starts the way a native program does and may be run, though it cannot really run.
    static func makeProgram(_ url: URL, filler: UInt8 = 7) throws {
        try (Data([0xCF, 0xFA, 0xED, 0xFE]) + Data(repeating: filler, count: 60)).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @Test func aToolFileThatChangedSinceItWasIdentifiedIsNotStarted() throws {
        let changes: [(String, (URL, CLIIdentity) throws -> CLIIdentity)] = [
            ("written again a second later", { file, identity in
                try Self.makeProgram(file, filler: 9)
                try Self.setModified(file, seconds: Int(identity.modifiedSeconds) + 1, nanoseconds: Int(identity.modifiedNanoseconds))
                return identity
            }),
            ("one byte longer, with its old time", { file, identity in
                let handle = try FileHandle(forWritingTo: file)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([7]))
                try handle.close()
                try Self.setModified(file, seconds: Int(identity.modifiedSeconds), nanoseconds: Int(identity.modifiedNanoseconds))
                return identity
            }),
            ("only its time moved", { file, identity in
                try Self.setModified(file, seconds: Int(identity.modifiedSeconds),
                                nanoseconds: (Int(identity.modifiedNanoseconds) + 1) % 1_000_000_000)
                return identity
            }),
            ("another file of the same bytes and time in its place", { file, identity in
                let next = file.deletingLastPathComponent().appendingPathComponent("next")
                try Self.makeProgram(next)
                try Self.setModified(next, seconds: Int(identity.modifiedSeconds), nanoseconds: Int(identity.modifiedNanoseconds))
                try #require(rename(next.path, file.path) == 0)
                return identity
            }),
            ("no longer allowed to run", { file, identity in
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                return identity
            }),
            ("removed", { file, identity in
                try FileManager.default.removeItem(at: file)
                return identity
            }),
            ("named by a link to it", { file, identity in
                let link = file.deletingLastPathComponent().appendingPathComponent("link")
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: file.path)
                var other = identity
                other.realPath = link.path
                return other
            }),
            ("named without its folder", { _, identity in
                var other = identity
                other.realPath = "tool"
                return other
            }),
        ]
        for (name, change) in changes {
            let stage = try Stage()
            defer { stage.finish() }
            let file = stage.root.appendingPathComponent("tool")
            try Self.makeProgram(file)
            let identity = try Self.identity(of: file.path)
            let deps = stage.deps(processStart: Fake.known)
            let held = try stage.take()

            let changed = try change(file, identity)
            let fake = Fake()
            let run = try stage.begin(.codex, cli: changed, holding: held, deps, launch: fake.launch)
            #expect(run.failure == Runner.Failure(step: .toolChanged, ending: .nothingStarted, recordRemains: false),
                    "\(name)")
            #expect(run.failure?.shown == .notSafe, "\(name)")
            #expect(fake.launches == 0, "\(name)")
            #expect(Lock.readRecord(deps) == .absent, "\(name)")
        }
    }

    @Test func aToolFileThatIsAsItWasIdentifiedPassesTheCheck() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let file = stage.root.appendingPathComponent("tool")
        try Self.makeProgram(file)
        let identity = try Self.identity(of: file.path)
        let deps = stage.deps(processStart: Fake.known)
        let fake = Fake()
        let run = try stage.begin(.codex, cli: identity, holding: try stage.take(), deps, launch: fake.launch)
        #expect(run.started != nil)
        #expect(fake.order?.program == file.path)
    }

    @Test func theRealShellUnderAnIdentityThatNoLongerFitsIsNotStarted() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("auth", stage.put("echo $$", into: "ran"))
        var identity = try Self.identity(of: Self.shell)
        identity.size += 1
        let deps = stage.deps()
        let run = try stage.begin(.claude, cli: identity, holding: try stage.take(), deps)
        #expect(run.failure == Runner.Failure(step: .toolChanged, ending: .nothingStarted, recordRemains: false))
        #expect(stage.seen.get().isEmpty)
        #expect(!stage.exists("ran"))
        #expect(Lock.readRecord(deps) == .absent)
    }

    @Test func aFileThatCannotBeStartedGivesTheLaunchFailure() throws {
        let stage = try Stage()
        defer { stage.finish() }
        // It passes the check of its identity, and the system then refuses to run it.
        let file = stage.root.appendingPathComponent("tool")
        try Self.makeProgram(file)
        let deps = stage.deps()
        let run = try stage.begin(.codex, cli: try Self.identity(of: file.path), holding: try stage.take(), deps)
        #expect(run.failure == Runner.Failure(step: .launch, ending: .nothingStarted, recordRemains: false))
        #expect(run.failure?.shown == .couldNotStart)
        #expect(stage.seen.get().isEmpty)
        #expect(Lock.readRecord(deps) == .absent)
        #expect(run.ends.get().isEmpty)
    }

    @Test func antigravityIsRefused() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = stage.deps(processStart: Fake.known)
        let held = try stage.take()
        let cli = try Self.identity(of: Self.shell)
        // With and without what the other two tools take.
        for (relay, folder) in [(stage.relay, stage.attempt), (nil, nil)] as [(AccountLoginEnvironment.Relay?, URL?)] {
            let run = stage.start(try stage.ref(.antigravity), cli: cli, relay: relay, attemptFolder: folder,
                                  holding: held, deps, launch: fake.launch)
            #expect(run.failure == Runner.Failure(step: .tool, ending: .nothingStarted, recordRemains: false))
            #expect(run.failure?.shown == .notSafe)
        }
        #expect(fake.launches == 0)
        #expect(Lock.readRecord(deps) == .absent)
    }

    @Test func aLockThatIsNotALoginsOwnOrIsReleasedIsRefused() throws {
        let refused = Runner.Failure(step: .lock, ending: .nothingStarted, recordRemains: false)
        for purpose in [Lock.Purpose.decision, .removal] {
            let stage = try Stage()
            defer { stage.finish() }
            let fake = Fake()
            let deps = stage.deps(processStart: Fake.known)
            let held = try stage.take(purpose, deps)
            let run = try stage.begin(.codex, holding: held, deps, launch: fake.launch)
            #expect(run.failure == refused, "\(purpose)")
            #expect(run.failure?.shown == .notSafe)
            #expect(fake.launches == 0)
            #expect(Lock.readRecord(deps) == .absent)
        }

        // The same hold is taken once it has become a login's, and refused again once it is released.
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = stage.deps(processStart: Fake.known)
        let held = try stage.take(.decision, deps)
        #expect(try stage.begin(.codex, holding: held, deps, launch: fake.launch).failure == refused)
        #expect(held.turnIntoAttempt())
        #expect(try stage.begin(.codex, holding: held, deps, launch: fake.launch).started != nil)
        #expect(fake.launches == 1)
        held.release()
        let after = try stage.begin(.codex, holding: held, deps, launch: fake.launch)
        // The record of the tool that was started is still there, and the failure says so.
        #expect(after.failure == Runner.Failure(step: .lock, ending: .nothingStarted, recordRemains: true))
        #expect(fake.launches == 1)
    }

    @Test func aRelayOrAFolderThatDoesNotFitTheToolIsRefused() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = stage.deps(processStart: Fake.known)
        let held = try stage.take()
        let cli = try Self.identity(of: Self.shell)
        let web = try #require(URL(string: "https://example.com/attempt"))
        let misfits: [(String, Identity.Tool, AccountLoginEnvironment.Relay?, URL?)] = [
            ("Claude Code without the relay", .claude, nil, stage.attempt),
            ("Claude Code without a folder", .claude, stage.relay, nil),
            ("Claude Code with a folder that is no file path", .claude, stage.relay, web),
            ("Claude Code with a relay path that is not absolute", .claude,
             AccountLoginEnvironment.Relay(browser: "open-link", socket: stage.relay.socket), stage.attempt),
            ("Codex with the relay", .codex, stage.relay, nil),
            ("Codex with a folder", .codex, nil, stage.attempt),
            ("Codex with both", .codex, stage.relay, stage.attempt),
        ]
        for (name, tool, relay, folder) in misfits {
            let run = stage.start(try stage.ref(tool), cli: cli, relay: relay, attemptFolder: folder, holding: held,
                                  deps, launch: fake.launch)
            #expect(run.failure == Runner.Failure(step: .environment, ending: .nothingStarted, recordRemains: false),
                    "\(name)")
            #expect(run.failure?.shown == .notSafe, "\(name)")
        }
        #expect(fake.launches == 0)
        #expect(Lock.readRecord(deps) == .absent)
    }

    @Test func anEarlierRecordKeepsANewToolFromStarting() throws {
        let refused = Runner.Failure(step: .earlierRecord, ending: .nothingStarted, recordRemains: true)

        // A record that can be read.
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = stage.deps(processStart: Fake.known)
        let held = try stage.take()
        let earlier = Lock.Record(tool: .claude, pid: 1_999_999_777, startTime: 5, group: 1_999_999_777,
                                  bootTime: 7, created: 9)
        #expect(Lock.save(earlier, holding: held, deps))
        let run = try stage.begin(.codex, holding: held, deps, launch: fake.launch)
        #expect(run.failure == refused)
        #expect(run.failure?.shown == .notSafe)
        #expect(fake.launches == 0)
        #expect(Lock.readRecord(deps) == .record(earlier))

        // Something under the record's name that is no record.
        let other = try Stage()
        defer { other.finish() }
        let otherDeps = other.deps(processStart: Fake.known)
        let otherHeld = try other.take(.attempt, otherDeps)
        try Data("not a record".utf8).write(to: other.data.appendingPathComponent("login-attempt.json"))
        #expect(Lock.readRecord(otherDeps) == .unreadable)
        #expect(try other.begin(.codex, holding: otherHeld, otherDeps, launch: fake.launch).failure == refused)
        #expect(fake.launches == 0)
    }

    // MARK: The stop and the end

    @Test func stopEndsTheToolWithItsGroupAndLeavesTheRecord() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("auth", """
            /bin/sleep 30 &
            \(stage.put("echo $!", into: "grandchild"))
            while :; do /bin/sleep 0.05; done
            """)
        let deps = stage.deps()
        let run = try stage.begin(.claude, holding: try stage.take(), deps)
        let started = try #require(run.started)
        #expect(Self.waitUntil { stage.exists("grandchild") })
        let grandchild = try #require(pid_t(stage.lines("grandchild").first ?? ""))
        #expect(!Self.gone(grandchild))
        let record = Lock.readRecord(deps)
        #expect(Self.recorded(record)?.pid == started.pid)
        #expect(Self.recorded(record)?.group == started.group)

        #expect(started.stop())
        #expect(Self.gone(started.pid))
        #expect(Self.gone(grandchild))
        #expect(!Subprocess.groupAlive(started.group))
        #expect(run.firstEnd() == StreamedEnd(how: .signaled(SIGTERM), groupGone: true))
        // Whoever stopped the tool decides what becomes of the record.
        #expect(Lock.readRecord(deps) == record)
        #expect(started.stop())
        #expect(run.ends.get().count == 1)
        #expect(Lock.readRecord(deps) == record)
    }

    @Test func theEndIsReportedOnceWithTheExitStatusAndTheRecordStays() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("login", "exit 7")
        let deps = stage.deps()
        let run = try stage.begin(.codex, holding: try stage.take(), deps)
        let started = try #require(run.started)
        #expect(run.firstEnd() == StreamedEnd(how: .exited(7), groupGone: true))
        #expect(started.stop())
        usleep(150_000)
        #expect(run.ends.get() == [StreamedEnd(how: .exited(7), groupGone: true)])
        #expect(Self.recorded(Lock.readRecord(deps))?.pid == started.pid)
    }

    @Test func anEndThatComesBeforeTheStartIsDecidedIsHandedOnOnce() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let early = StreamedEnd(how: .exited(3), groupGone: true)
        fake.early = early
        let deps = stage.deps(processStart: Fake.known)
        let endsAtTheQuestion = Kept<[Int]>([])
        let pieces = Kept<[Data]>([])
        let ends = Kept<[StreamedEnd]>([])
        let result = Runner.start(
            try stage.ref(.codex), cli: try Self.identity(of: Self.shell), relay: nil, attemptFolder: nil,
            holding: try stage.take(), lock: deps, env: stage.env, parent: stage.parent,
            mayResume: {
                endsAtTheQuestion.change { $0.append(ends.get().count) }
                return true
            },
            output: { piece in pieces.change { $0.append(piece) } },
            ended: { end in ends.change { $0.append(end) } },
            launch: fake.launch)
        #expect((try? result.get()) != nil)
        // It was held back while the start could still fail, and handed on when the tool was let run. It
        // comes from a thread of its own, so it is waited for.
        #expect(endsAtTheQuestion.get() == [0])
        #expect(Self.waitUntil { !ends.get().isEmpty })
        usleep(100_000)
        #expect(ends.get() == [early])
    }

    @Test func anEndKeptWhileTheStartIsDecidedNeverRunsOnTheThreadThatStarts() throws {
        /// Where the early end comes from.
        enum From: CaseIterable {
            /// The start of the tool reports it, on the thread that is starting.
            case theLaunch
            /// Another thread reports it while the caller is asked whether the tool may run.
            case anotherThread
            /// Letting the tool run reports it, on the thread that is starting.
            case theResume
        }
        let early = StreamedEnd(how: .exited(3), groupGone: true)
        // Often enough that an end which only sometimes ran on the starting thread would show.
        for round in 0..<8 {
            for from in From.allCases {
                let stage = try Stage()
                defer { stage.finish() }
                let fake = Fake()
                if from == .theLaunch { fake.early = early }
                if from == .theResume { fake.onResume = { fake.ended?(early) } }
                let deps = stage.deps(processStart: Fake.known)
                let starter = Self.thisThread()
                /// The thread each end that the caller was handed ran on.
                let handed = Kept<[mach_port_t]>([])
                let ends = Kept<[StreamedEnd]>([])
                let endsAtTheQuestion = Kept<[Int]>([])
                let result = Runner.start(
                    try stage.ref(.codex), cli: try Self.identity(of: Self.shell), relay: nil, attemptFolder: nil,
                    holding: try stage.take(), lock: deps, env: stage.env, parent: stage.parent,
                    mayResume: {
                        if from == .anotherThread {
                            let told = DispatchSemaphore(value: 0)
                            Thread.detachNewThread {
                                fake.ended?(early)
                                told.signal()
                            }
                            if told.wait(timeout: .now() + Self.limit) == .timedOut {
                                Issue.record("an end kept while the start is decided: reporting the end did not return")
                            }
                        }
                        endsAtTheQuestion.change { $0.append(ends.get().count) }
                        return true
                    },
                    output: { _ in },
                    ended: { end in
                        let here = Self.thisThread()
                        handed.change { $0.append(here) }
                        ends.change { $0.append(end) }
                    },
                    launch: fake.launch)
                #expect((try? result.get()) != nil, "round \(round), \(from)")
                // The end was held back while the start could still fail.
                #expect(endsAtTheQuestion.get() == [0], "round \(round), \(from)")
                #expect(Self.waitUntil { !ends.get().isEmpty }, "round \(round), \(from)")
                // A second handing-on would come within this time.
                usleep(30_000)
                #expect(ends.get() == [early], "round \(round), \(from)")
                #expect(handed.get().count == 1, "round \(round), \(from)")
                #expect(!handed.get().contains(starter), "round \(round), \(from)")
            }
        }
    }

    @Test func nothingTheToolSaysAfterItsEndReachesTheCaller() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = stage.deps(processStart: Fake.known)
        let run = try stage.begin(.codex, holding: try stage.take(), deps, launch: fake.launch)
        #expect(run.started != nil)
        guard case .pieces(let deliver)? = fake.order?.output else {
            Issue.record("Codex's output is not read")
            return
        }
        deliver(Data("before".utf8))
        #expect(run.pieces.get() == [Data("before".utf8)])
        let end = StreamedEnd(how: .exited(0), groupGone: true)
        fake.ended?(end)
        #expect(run.ends.get() == [end])
        // Whatever stands in the stream's place hands over more: none of it is passed on.
        deliver(Data("late".utf8))
        deliver(Data())
        let told = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            deliver(Data("late, from another thread".utf8))
            told.signal()
        }
        #expect(told.wait(timeout: .now() + Self.limit) == .success)
        #expect(run.pieces.get() == [Data("before".utf8)])
        // The tool ends once. A second end is not passed on either, and opens nothing again.
        fake.ended?(StreamedEnd(how: .signaled(SIGKILL), groupGone: false))
        deliver(Data("later still".utf8))
        usleep(50_000)
        #expect(run.ends.get() == [end])
        #expect(run.pieces.get() == [Data("before".utf8)])
    }

    @Test func nothingTheToolSaysAfterAnEndThatWasKeptReachesTheCaller() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let early = StreamedEnd(how: .exited(3), groupGone: true)
        fake.early = early
        // A piece that comes while the start is still being decided, after the end that is being kept.
        fake.onResume = {
            if case .pieces(let deliver)? = fake.order?.output { deliver(Data("while starting".utf8)) }
        }
        let deps = stage.deps(processStart: Fake.known)
        let run = try stage.begin(.codex, holding: try stage.take(), deps, launch: fake.launch)
        #expect(run.started != nil)
        #expect(fake.events == ["launch", "resume"])
        // And one that comes once the start is decided, whether or not the kept end has been handed on yet.
        if case .pieces(let deliver)? = fake.order?.output { deliver(Data("after the start".utf8)) }
        #expect(run.firstEnd() == early)
        if case .pieces(let deliver)? = fake.order?.output { deliver(Data("after the end".utf8)) }
        usleep(50_000)
        #expect(run.ends.get() == [early])
        #expect(run.pieces.get().isEmpty)
    }

    @Test func whatAStartedToolSaysAndItsEndReachTheCaller() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = stage.deps(processStart: Fake.known)
        let run = try stage.begin(.codex, holding: try stage.take(), deps, launch: fake.launch)
        #expect(run.started != nil)
        guard case .pieces(let deliver)? = fake.order?.output else {
            Issue.record("Codex's output is not read")
            return
        }
        deliver(Data("one".utf8))
        deliver(Data("two".utf8))
        #expect(run.pieces.get() == [Data("one".utf8), Data("two".utf8)])
        let end = StreamedEnd(how: .signaled(SIGTERM), groupGone: false)
        fake.ended?(end)
        #expect(run.ends.get() == [end])
    }

    @Test func theFailureToShowFollowsTheStepAndWhetherTheToolIsGone() {
        let shown: [Runner.Step: AccountLoginFailure?] = [
            .tool: .notSafe, .lock: .notSafe, .earlierRecord: .notSafe, .toolChanged: .notSafe,
            .environment: .notSafe, .launch: .couldNotStart, .record: .couldNotStart, .calledOff: nil,
            .resume: .couldNotStart,
        ]
        #expect(shown.count == Runner.Step.allCases.count)
        for step in Runner.Step.allCases {
            for remains in [false, true] {
                for ending in [Runner.Ending.nothingStarted, .confirmedGone] {
                    #expect(Runner.Failure(step: step, ending: ending, recordRemains: remains).shown == shown[step],
                            "\(step)")
                }
                #expect(Runner.Failure(step: step, ending: .notConfirmed, recordRemains: remains).shown
                        == .stopUnconfirmed, "\(step)")
            }
        }
    }
}
