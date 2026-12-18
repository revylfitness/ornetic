import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
import Darwin

/// The lock that keeps logins one at a time, the record of a running attempt, and what happens to a record a
/// crashed copy left behind. Everything runs in temporary folders. Signals go to a list in the test: no real
/// process is ever signalled, no CLI is run, and no pause really waits. Two tests look at the real process
/// table; each starts one `/bin/sleep` of its own for that and ends it by its process id.
@Suite struct AccountLoginLockTests {
    typealias Lock = AccountLoginLock

    // MARK: A temporary machine

    /// A data folder, and a stand-in for the Mac's processes that answers what the test says and notes
    /// everything it is asked.
    final class Machine: @unchecked Sendable {
        enum Event: Equatable {
            case signal(pid_t, Int32)
            /// A pause, in thousandths of a second.
            case pause(Int)
            /// The question whether a group has members.
            case look(pid_t)
            /// The question when a process started.
            case asked(pid_t)
            /// The question which processes a group has, and what their parents are.
            case listed(pid_t)
        }

        let root: URL
        let data: URL
        var dataFolder: URL
        var owner = getuid()
        var ownGroup = getpgrp()
        var boot: Lock.Boot? = Lock.Boot(mark: 5_000_000, earliest: 4_000_000)
        var grace: TimeInterval = 2
        var confirmLimit: TimeInterval = 1
        var afterLocking: @Sendable () -> Void = {}
        /// Groups that have members.
        var alive: Set<pid_t> = []
        /// The members each group is listed with. A group that is not named here cannot be listed.
        var members: [pid_t: [Lock.Member]] = [:]
        var starts: [pid_t: Lock.ProcessStart] = [:]
        /// The signals a group ends on.
        var obeys: Set<Int32> = []
        /// How many pauses a group takes to end after such a signal.
        var lingers = 0

        private let lock = NSLock()
        private var noted: [Event] = []
        private var ending: [pid_t: Int] = [:]

        init() throws {
            let made = FileManager.default.temporaryDirectory.appendingPathComponent("pd-lock-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            root = URL(fileURLWithPath: try FileOps.strictRealPath(made))
            data = root.appendingPathComponent("data")
            dataFolder = data
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        }

        deinit {
            _ = chmod(data.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }

        var deps: Lock.Dependencies {
            var made = Lock.Dependencies(
                dataFolder: dataFolder, owner: owner, ownGroup: ownGroup,
                boot: { [self] in boot },
                processStart: { [self] pid in
                    lock.withLock {
                        noted.append(.asked(pid))
                        return starts[pid] ?? .noProcess
                    }
                },
                groupHasMembers: { [self] group in
                    lock.withLock {
                        noted.append(.look(group))
                        return alive.contains(group)
                    }
                },
                groupMembers: { [self] group in
                    lock.withLock {
                        noted.append(.listed(group))
                        return members[group]
                    }
                },
                signalGroup: { [self] group, signal in
                    lock.withLock {
                        noted.append(.signal(group, signal))
                        guard obeys.contains(signal), alive.contains(group) else { return }
                        if lingers == 0 { alive.remove(group) } else if ending[group] == nil { ending[group] = lingers }
                    }
                },
                pause: { [self] seconds in
                    lock.withLock {
                        noted.append(.pause(Int((seconds * 1000).rounded())))
                        for (group, left) in ending {
                            if left <= 1 {
                                ending[group] = nil
                                alive.remove(group)
                            } else {
                                ending[group] = left - 1
                            }
                        }
                    }
                },
                now: { 1_800_000_000_000_000 },
                grace: grace, confirmLimit: confirmLimit)
            made.afterLocking = afterLocking
            return made
        }

        var events: [Event] { lock.withLock { noted } }

        var signals: [Event] {
            events.filter { if case .signal = $0 { true } else { false } }
        }

        /// What a tool that ended leaves in its group: processes handed to the Mac's first process.
        static let orphans = [Lock.Member(pid: 4400, parent: 1), Lock.Member(pid: 4401, parent: 1)]

        /// The pauses, in thousandths of a second, before and after the hard signal (all "before" when there
        /// was none).
        var waited: (beforeKill: Int, afterKill: Int) {
            var before = 0, after = 0, killed = false
            for event in events {
                switch event {
                case .signal(_, SIGKILL): killed = true
                case .pause(let ms): if killed { after += ms } else { before += ms }
                default: break
                }
            }
            return (before, after)
        }

        var lockFile: URL { data.appendingPathComponent("login.lock") }
        var recordFile: URL { data.appendingPathComponent("login-attempt.json") }

        /// The names in the data folder, sorted.
        func listing() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: data.path).sorted()
        }

        /// A record as a crashed copy would have left it. By default it is of this run of the Mac.
        func record(tool: Identity.Tool = .claude, pid: Int32 = 4321, start: UInt64 = 1_111, group: Int32 = 4321,
                    boot: UInt64? = nil) -> Lock.Record {
            Lock.Record(tool: tool, pid: pid, startTime: start, group: group,
                        bootTime: boot ?? self.boot?.mark ?? 5_000_000, created: 1_799_999_999_000_000)
        }

        /// Puts a record's file in place without going through the code under test.
        @discardableResult func leave(_ record: Lock.Record) throws -> Data {
            let data = try AccountLoginLockTests.form(record)
            try leave(bytes: data)
            return data
        }

        func leave(bytes: Data) throws {
            try #require(FileManager.default.createFile(atPath: recordFile.path, contents: bytes,
                                                        attributes: [.posixPermissions: 0o600]))
        }

        /// Sets when the record's file was last written.
        func recordWritten(_ date: Date) throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: recordFile.path)
        }

        /// Sets when the record's file was last written, to the microsecond. The seconds may lie before 1970.
        func recordWritten(seconds: Int, micros: Int32) throws {
            let at = timeval(tv_sec: seconds, tv_usec: micros)
            try #require(utimes(recordFile.path, [at, at]) == 0)
        }
    }

    /// What takes from several threads gave.
    final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [Lock.Held] = []
        private var said: [String] = []

        func note(_ outcome: Lock.Outcome) {
            lock.withLock {
                said.append(AccountLoginLockTests.label(outcome))
                if let held = outcome.held { kept.append(held) }
            }
        }

        var holds: [Lock.Held] { lock.withLock { kept } }
        var labels: [String] { lock.withLock { said } }
    }

    /// A record's bytes on disk, made here on purpose and not by the code under test.
    static func form(_ record: Lock.Record) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(record)
    }

    static func label(_ outcome: Lock.Outcome) -> String {
        switch outcome {
        case .taken: "taken"
        case .heldHere(let purpose): "held here for \(purpose.rawValue)"
        case .anotherCopy: "another copy"
        case .leftoverProcess: "leftover process"
        case .damagedRecord: "damaged record"
        case .failed: "failed"
        }
    }

    static func label(_ outcome: Lock.GateOutcome) -> String {
        switch outcome {
        case .taken: "taken"
        case .busy: "busy"
        case .failed: "failed"
        }
    }

    /// Opens a file and locks it the way another copy of Ornetic would. The handle, or nil when it is locked.
    static func lockAsAnother(_ url: URL) -> Int32? {
        let handle = open(url.path, O_RDWR | O_CREAT, 0o600)
        guard handle >= 0 else { return nil }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            return nil
        }
        return handle
    }

    /// Ends a hold taken with `lockAsAnother`: the lock is let go by name, then the handle is closed. Closing alone
    /// would leave the lock held for as long as a program being started by another test still has a copy of it.
    static func letGo(_ handle: Int32) {
        _ = flock(handle, LOCK_UN)
        close(handle)
    }

    /// Whether nobody holds the lock on this file.
    static func free(_ url: URL) -> Bool {
        guard let handle = lockAsAnother(url) else { return false }
        letGo(handle)
        return true
    }

    static func micros(_ date: Date) -> UInt64 { UInt64(date.timeIntervalSince1970 * 1_000_000) }

    /// A child of the test that makes it: `/bin/sleep`, started as the first process of a new group, the way
    /// Ornetic starts a tool. It is ended once, by its own process id, and no group is ever signalled for it.
    final class Sleeper {
        let pid: pid_t
        private var running = true

        init() throws {
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setpgroup(&attributes, 0)
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            for stream in [Int32(0), 1, 2] {
                posix_spawn_file_actions_addopen(&actions, stream, "/dev/null", O_RDWR, 0)
            }
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("120"), nil]
            let envp: [UnsafeMutablePointer<CChar>?] = [nil]
            defer { for text in argv { Darwin.free(text) } }
            var child: pid_t = 0
            try #require(posix_spawn(&child, "/bin/sleep", &actions, &attributes, argv, envp) == 0)
            try #require(child > 1)
            pid = child
        }

        deinit { end() }

        /// Ends the child and waits for it. Until it has been waited for its id belongs to no other process,
        /// so the one signal sent here can reach nothing else.
        func end() {
            guard running else { return }
            running = false
            _ = kill(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        }
    }

    // MARK: The lock

    @Test func theLockIsTakenAndGivenBackAndItsFileStays() throws {
        let m = try Machine()
        let held = try #require(Lock.take(for: .decision, m.deps).held)
        #expect(held.isHeld)
        #expect(held.purpose == .decision)
        #expect(try m.listing() == ["login.lock"])
        var st = stat()
        #expect(lstat(m.lockFile.path, &st) == 0)
        #expect(st.st_mode & S_IFMT == S_IFREG)
        #expect(st.st_mode & 0o777 == 0o600)
        #expect(st.st_size == 0)
        #expect(st.st_nlink == 1)
        // A program started from here never gets the handle.
        #expect(fcntl(held.handle, F_GETFD) & FD_CLOEXEC == FD_CLOEXEC)
        #expect(!Self.free(m.lockFile))

        held.release()
        #expect(!held.isHeld)
        #expect(Self.free(m.lockFile))
        // Releasing twice is harmless: the handle's number may belong to another file by now.
        held.release()
        #expect(try m.listing() == ["login.lock"])
        #expect(try Data(contentsOf: m.lockFile).isEmpty)

        let again = try #require(Lock.take(for: .removal, m.deps).held)
        #expect(again.purpose == .removal)
        again.release()
        #expect(try m.listing() == ["login.lock"])
        #expect(try Data(contentsOf: m.lockFile).isEmpty)
        #expect(m.events.isEmpty)
    }

    @Test func aSecondTakeInThisProcessIsToldWhatTheLockIsHeldFor() throws {
        for purpose in [Lock.Purpose.decision, .attempt, .removal] {
            let m = try Machine()
            let held = try #require(Lock.take(for: purpose, m.deps).held)
            for other in [Lock.Purpose.decision, .attempt, .removal] {
                #expect(Self.label(Lock.take(for: other, m.deps)) == "held here for \(purpose.rawValue)")
            }
            #expect(Self.label(Lock.takeForGate(m.deps)) == "busy")
            #expect(held.isHeld)
            held.release()
            #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        }
    }

    @Test func aHoldByAnotherCopyIsToldApartFromOneHere() throws {
        let m = try Machine()
        let theirs = try #require(Self.lockAsAnother(m.lockFile))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "another copy")
        #expect(Self.label(Lock.take(for: .removal, m.deps)) == "another copy")
        #expect(Self.label(Lock.takeForGate(m.deps)) == "busy")
        Self.letGo(theirs)
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
    }

    @Test func aHoldTakenByTheGateIsHeldHereForTheGate() throws {
        let m = try Machine()
        let gate = try #require(Lock.takeForGate(m.deps).held)
        #expect(gate.purpose == .gate)
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "held here for gate")
        gate.release()
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
    }

    @Test func theAppCannotTakeTheLockInTheGatesName() throws {
        let m = try Machine()
        #expect(Self.label(Lock.take(for: .gate, m.deps)) == "failed")
        #expect(try m.listing().isEmpty)
    }

    @Test func aHoldThatIsDroppedFreesTheLock() throws {
        let m = try Machine()
        do {
            let held = try #require(Lock.take(for: .attempt, m.deps).held)
            #expect(held.isHeld)
        }
        #expect(Self.free(m.lockFile))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
    }

    /// A program being started from this process has a copy of the lock's handle until it is loaded. The lock is
    /// free the moment it is given up all the same, whether the hold is released or dropped.
    @Test func theLockIsFreeAtOnceEvenWhileACopyOfItsHandleIsOpen() throws {
        let m = try Machine()
        let held = try #require(Lock.take(for: .decision, m.deps).held)
        let copy = dup(held.handle)
        try #require(copy >= 0)
        defer { close(copy) }
        #expect(!Self.free(m.lockFile))
        held.release()
        #expect(Self.free(m.lockFile))
        #expect(Self.label(Lock.take(for: .attempt, m.deps)) == "taken")

        var second = -1 as Int32
        do {
            let dropped = try #require(Lock.take(for: .removal, m.deps).held)
            second = dup(dropped.handle)
            #expect(!Self.free(m.lockFile))
        }
        try #require(second >= 0)
        defer { close(second) }
        #expect(Self.free(m.lockFile))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
    }

    @Test func aHoldThatWasGivenUpIsNotTakenForOneHere() throws {
        // Once this process has let go, a hold by another copy must read as another copy's.
        let m = try Machine()
        let held = try #require(Lock.take(for: .attempt, m.deps).held)
        held.release()
        var theirs = try #require(Self.lockAsAnother(m.lockFile))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "another copy")
        Self.letGo(theirs)

        // The same after a hold that was dropped without a release.
        do {
            let dropped = try #require(Lock.take(for: .removal, m.deps).held)
            #expect(dropped.isHeld)
        }
        theirs = try #require(Self.lockAsAnother(m.lockFile))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "another copy")
        Self.letGo(theirs)

        // And after a take that gave the lock back by itself.
        try m.leave(bytes: Data("damaged".utf8))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "damaged record")
        theirs = try #require(Self.lockAsAnother(m.lockFile))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "another copy")
        #expect(Self.label(Lock.takeForGate(m.deps)) == "busy")
        Self.letGo(theirs)
    }

    @Test func givingAHoldUpAgainLeavesALaterHoldAlone() throws {
        // By the second release the first hold's handle number, and the note for its file, may belong to the
        // hold that was taken in between.
        let m = try Machine()
        for round in 0..<8 {
            let first = try #require(Lock.take(for: .decision, m.deps).held)
            first.release()
            let second = try #require(Lock.take(for: .removal, m.deps).held)
            first.release()
            #expect(second.isHeld, "round \(round)")
            #expect(!Self.free(m.lockFile), "round \(round)")
            #expect(Self.label(Lock.take(for: .decision, m.deps)) == "held here for removal", "round \(round)")
            second.release()
            #expect(Self.free(m.lockFile), "round \(round)")
        }
    }

    @Test func twoDataFoldersDoNotShareALock() throws {
        let a = try Machine(), b = try Machine()
        let first = try #require(Lock.take(for: .decision, a.deps).held)
        let second = try #require(Lock.take(for: .removal, b.deps).held)
        #expect(Self.label(Lock.take(for: .decision, a.deps)) == "held here for decision")
        #expect(Self.label(Lock.take(for: .decision, b.deps)) == "held here for removal")
        first.release()
        #expect(Self.label(Lock.take(for: .decision, b.deps)) == "held here for removal")
        second.release()
    }

    @Test func ofManyTakesAtOnceExactlyOneWins() throws {
        let m = try Machine()
        let deps = m.deps
        let tally = Tally()
        DispatchQueue.concurrentPerform(iterations: 24) { _ in
            tally.note(Lock.take(for: .decision, deps))
        }
        #expect(tally.holds.count == 1)
        #expect(tally.labels.filter { $0 == "taken" }.count == 1)
        #expect(tally.labels.filter { $0 == "held here for decision" }.count == 23)
        for held in tally.holds { held.release() }
    }

    @Test func aDecisionHoldTurnsIntoTheAttemptsHoldWithoutLettingGo() throws {
        let m = try Machine()
        let held = try #require(Lock.take(for: .decision, m.deps).held)
        #expect(held.turnIntoAttempt())
        #expect(held.purpose == .attempt)
        #expect(held.isHeld)
        #expect(!Self.free(m.lockFile))
        #expect(Self.label(Lock.take(for: .removal, m.deps)) == "held here for attempt")
        // Only a decision turns.
        #expect(!held.turnIntoAttempt())
        held.release()
        #expect(!held.turnIntoAttempt())
        #expect(held.purpose == .attempt)

        let removal = try #require(Lock.take(for: .removal, m.deps).held)
        #expect(!removal.turnIntoAttempt())
        #expect(removal.purpose == .removal)
        removal.release()

        // A decision's hold that was given up does not turn, and leaves no note of a hold behind.
        let gone = try #require(Lock.take(for: .decision, m.deps).held)
        gone.release()
        #expect(!gone.turnIntoAttempt())
        #expect(gone.purpose == .decision)
        let theirs = try #require(Self.lockAsAnother(m.lockFile))
        #expect(Self.label(Lock.take(for: .removal, m.deps)) == "another copy")
        Self.letGo(theirs)

        let gate = try #require(Lock.takeForGate(m.deps).held)
        #expect(!gate.turnIntoAttempt())
        #expect(gate.purpose == .gate)
    }

    @Test func aLinkInPlaceOfTheLockFileIsRefusedAndNotFollowed() throws {
        // A link to nothing: following it would make the file it points at.
        let m = try Machine()
        let target = m.root.appendingPathComponent("elsewhere")
        #expect(symlink(target.path, m.lockFile.path) == 0)
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(m.deps)) == "failed")
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try m.listing() == ["login.lock"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: m.lockFile.path) == target.path)

        // A link to a real file of the user's: that file is neither opened nor locked.
        let n = try Machine()
        let real = n.root.appendingPathComponent("real")
        #expect(FileManager.default.createFile(atPath: real.path, contents: Data()))
        #expect(symlink(real.path, n.lockFile.path) == 0)
        #expect(Self.label(Lock.take(for: .decision, n.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(n.deps)) == "failed")
        #expect(Self.free(real))
    }

    @Test func aLockFileOfAnotherOwnerIsRefused() throws {
        let m = try Machine()
        #expect(FileManager.default.createFile(atPath: m.lockFile.path, contents: Data()))
        m.owner = getuid() + 1
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(m.deps)) == "failed")
        #expect(Self.free(m.lockFile))
        m.owner = getuid()
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
    }

    @Test func aLockFileWithTwoNamesIsRefused() throws {
        let m = try Machine()
        #expect(FileManager.default.createFile(atPath: m.lockFile.path, contents: Data()))
        let second = m.root.appendingPathComponent("second-name")
        #expect(link(m.lockFile.path, second.path) == 0)
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(m.deps)) == "failed")
        #expect(Self.free(m.lockFile))
        #expect(unlink(second.path) == 0)
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
    }

    @Test func somethingThatIsNotAPlainFileIsRefused() throws {
        let folder = try Machine()
        try FileManager.default.createDirectory(at: folder.lockFile, withIntermediateDirectories: false)
        #expect(Self.label(Lock.take(for: .decision, folder.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(folder.deps)) == "failed")
        #expect(try folder.listing() == ["login.lock"])

        let pipe = try Machine()
        #expect(mkfifo(pipe.lockFile.path, 0o600) == 0)
        #expect(Self.label(Lock.take(for: .decision, pipe.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(pipe.deps)) == "failed")
    }

    @Test func aMissingDataFolderIsAnErrorAndIsNotMade() throws {
        let m = try Machine()
        m.dataFolder = m.root.appendingPathComponent("not-there")
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(m.deps)) == "failed")
        #expect(!FileManager.default.fileExists(atPath: m.dataFolder.path))

        // A plain file where the data folder should be.
        #expect(FileManager.default.createFile(atPath: m.dataFolder.path, contents: Data()))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(m.deps)) == "failed")
    }

    @Test func aLockFileSwappedAfterLockingIsRefused() throws {
        // Another file is put under the name; the locked one lives on under a second name.
        let m = try Machine()
        let kept = m.root.appendingPathComponent("kept")
        let lockFile = m.lockFile
        m.afterLocking = {
            _ = rename(lockFile.path, kept.path)
            _ = FileManager.default.createFile(atPath: lockFile.path, contents: Data())
        }
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        // The handle was closed, so the file that had been locked is free again.
        #expect(Self.free(kept))
        #expect(unlink(kept.path) == 0)
        #expect(Self.label(Lock.takeForGate(m.deps)) == "failed")
        #expect(Self.free(kept))
        m.afterLocking = {}
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")

        // The name is gone.
        let gone = try Machine()
        let goneFile = gone.lockFile
        gone.afterLocking = { _ = unlink(goneFile.path) }
        #expect(Self.label(Lock.take(for: .decision, gone.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(gone.deps)) == "failed")

        // The name now is a link back to the locked file.
        let linked = try Machine()
        let linkedFile = linked.lockFile
        let moved = linked.root.appendingPathComponent("moved")
        linked.afterLocking = {
            _ = rename(linkedFile.path, moved.path)
            _ = symlink(moved.path, linkedFile.path)
        }
        #expect(Self.label(Lock.take(for: .decision, linked.deps)) == "failed")
        #expect(Self.free(moved))
    }

    // MARK: The gate

    @Test func theGateMakesOnlyAnEmptyLockFile() throws {
        let m = try Machine()
        let held = try #require(Lock.takeForGate(m.deps).held)
        #expect(try m.listing() == ["login.lock"])
        #expect(try Data(contentsOf: m.lockFile).isEmpty)
        #expect(!Self.free(m.lockFile))
        held.release()
        #expect(Self.free(m.lockFile))

        // With the file there already, the folder is the same before and after.
        var before = stat(), after = stat()
        #expect(lstat(m.lockFile.path, &before) == 0)
        #expect(Self.label(Lock.takeForGate(m.deps)) == "taken")
        #expect(lstat(m.lockFile.path, &after) == 0)
        #expect(before.st_ino == after.st_ino)
        #expect(before.st_mode == after.st_mode)
        #expect(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec)
        #expect(before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec)
        #expect(try m.listing() == ["login.lock"])
        #expect(m.events.isEmpty)
    }

    @Test func theGateIsBusyWhileAnythingStandsUnderTheRecordsName() throws {
        // A record the app would clear without a signal, one it would stop a group for, and things that are
        // no record at all.
        let places: [(String, (Machine) throws -> Void)] = [
            ("a record of another run of the Mac", { m in try m.leave(m.record(boot: 77)) }),
            ("a record of a tool that still runs", { m in
                m.alive = [4321]
                m.starts = [4321: .at(1_111)]
                try m.leave(m.record())
            }),
            ("a record whose group is gone", { m in try m.leave(m.record()) }),
            ("a damaged file", { m in try m.leave(bytes: Data("not a record".utf8)) }),
            ("an empty file", { m in try m.leave(bytes: Data()) }),
            ("a link to nothing", { m in #expect(symlink("/nowhere/at/all", m.recordFile.path) == 0) }),
            ("a folder", { m in try FileManager.default.createDirectory(at: m.recordFile, withIntermediateDirectories: false) }),
        ]
        for (name, place) in places {
            let m = try Machine()
            m.obeys = [SIGTERM, SIGKILL]
            #expect(FileManager.default.createFile(atPath: m.lockFile.path, contents: Data()), "\(name)")
            try place(m)
            var before = stat(), after = stat()
            #expect(lstat(m.recordFile.path, &before) == 0, "\(name)")
            let listed = try m.listing()

            #expect(Self.label(Lock.takeForGate(m.deps)) == "busy", "\(name)")

            // Nothing was asked of the Mac, nothing signalled, nothing changed, and the lock is free again.
            #expect(m.events.isEmpty, "\(name)")
            #expect(try m.listing() == listed, "\(name)")
            #expect(listed == ["login-attempt.json", "login.lock"], "\(name)")
            #expect(lstat(m.recordFile.path, &after) == 0, "\(name)")
            #expect(before.st_ino == after.st_ino, "\(name)")
            #expect(before.st_mode == after.st_mode, "\(name)")
            #expect(before.st_size == after.st_size, "\(name)")
            #expect(before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec, "\(name)")
            #expect(Self.free(m.lockFile), "\(name)")
        }
    }

    @Test func aGateHoldSavesAndClearsNoRecord() throws {
        let m = try Machine()
        let gate = try #require(Lock.takeForGate(m.deps).held)
        #expect(!Lock.save(m.record(), holding: gate, m.deps))
        #expect(try m.listing() == ["login.lock"])
        gate.release()

        // A gate's hold from before a record came to be.
        let second = try #require(Lock.takeForGate(m.deps).held)
        let bytes = try m.leave(m.record())
        #expect(!Lock.removeRecord(holding: second, m.deps))
        #expect(try Data(contentsOf: m.recordFile) == bytes)
    }

    // MARK: The record

    @Test func aRecordIsSavedAndReadBack() throws {
        let m = try Machine()
        let held = try #require(Lock.take(for: .attempt, m.deps).held)
        #expect(Lock.readRecord(m.deps) == .absent)
        let record = Lock.Record(tool: .codex, pid: 3, startTime: 2, group: 3, bootTime: 5, created: 6)
        #expect(Lock.save(record, holding: held, m.deps))
        #expect(Lock.readRecord(m.deps) == .record(record))

        // Exactly the six values, in one fixed form, and nothing beside the two files.
        let bytes = try Data(contentsOf: m.recordFile)
        #expect(String(decoding: bytes, as: UTF8.self)
            == #"{"bootTime":5,"created":6,"group":3,"pid":3,"startTime":2,"tool":"codex"}"#)
        let fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(Set(fields.keys) == ["tool", "pid", "startTime", "group", "bootTime", "created"])
        #expect(try m.listing() == ["login-attempt.json", "login.lock"])
        var st = stat()
        #expect(lstat(m.recordFile.path, &st) == 0)
        #expect(st.st_mode & S_IFMT == S_IFREG)
        #expect(st.st_mode & 0o777 == 0o600)
        #expect(st.st_nlink == 1)
        #expect(st.st_uid == getuid())

        // A second save takes the first one's place.
        let next = Lock.Record(tool: .claude, pid: 30, startTime: 20, group: 30, bootTime: 50, created: 60)
        #expect(Lock.save(next, holding: held, m.deps))
        #expect(Lock.readRecord(m.deps) == .record(next))
        #expect(try m.listing() == ["login-attempt.json", "login.lock"])
        #expect(lstat(m.recordFile.path, &st) == 0)
        #expect(st.st_mode & 0o777 == 0o600)
        #expect(try Data(contentsOf: m.lockFile).isEmpty)
        #expect(m.events.isEmpty)
    }

    @Test func aRecordAndTheLockFileAreForTheirOwnerAlone() throws {
        // The mask for new files is left alone here: it belongs to the whole process, and other tests are
        // making files at the same time.
        let m = try Machine()
        let held = try #require(Lock.take(for: .attempt, m.deps).held)
        #expect(Lock.save(m.record(), holding: held, m.deps))
        var st = stat()
        #expect(lstat(m.recordFile.path, &st) == 0)
        #expect(st.st_mode & 0o777 == 0o600)
        #expect(lstat(m.lockFile.path, &st) == 0)
        #expect(st.st_mode & 0o077 == 0)
    }

    @Test func aSaveNeverWritesThroughWhatStandsUnderTheRecordsName() throws {
        // A link under the record's name is replaced, and the file it led to is left as it was.
        let m = try Machine()
        let held = try #require(Lock.take(for: .attempt, m.deps).held)
        let target = m.root.appendingPathComponent("target")
        try Data("kept".utf8).write(to: target)
        #expect(symlink(target.path, m.recordFile.path) == 0)
        #expect(Lock.save(m.record(), holding: held, m.deps))
        #expect(try Data(contentsOf: target) == Data("kept".utf8))
        var st = stat()
        #expect(lstat(m.recordFile.path, &st) == 0)
        #expect(st.st_mode & S_IFMT == S_IFREG)
        #expect(Lock.readRecord(m.deps) == .record(m.record()))

        // The file of an earlier record is never changed either: a new file takes its name.
        let first = try Data(contentsOf: m.recordFile)
        let second = m.root.appendingPathComponent("second-name")
        #expect(link(m.recordFile.path, second.path) == 0)
        let next = m.record(pid: 5000, group: 5000)
        #expect(Lock.save(next, holding: held, m.deps))
        #expect(try Data(contentsOf: second) == first)
        #expect(Lock.readRecord(m.deps) == .record(next))
        #expect(lstat(m.recordFile.path, &st) == 0)
        #expect(st.st_nlink == 1)
        #expect(try m.listing() == ["login-attempt.json", "login.lock"])
    }

    @Test func onlyAHolderOfThisLockSavesARecord() throws {
        let m = try Machine()
        let held = try #require(Lock.take(for: .attempt, m.deps).held)

        // A record Ornetic never makes: an id that reaches too far, a group that is not the tool's own process
        // id, a time of zero, a tool with no login inside Ornetic, and the caller's own group.
        let unsound = [m.record(pid: 1), m.record(pid: 0), m.record(pid: -7), m.record(group: 1), m.record(group: 0),
                       m.record(group: -7), m.record(pid: 1, group: 1), m.record(pid: 0, group: 0),
                       m.record(pid: -7, group: -7), m.record(group: 4322), m.record(group: 4320),
                       m.record(pid: 5000), m.record(start: 0), m.record(boot: 0), m.record(tool: .antigravity),
                       m.record(group: m.ownGroup), m.record(pid: m.ownGroup, group: m.ownGroup)]
        for record in unsound {
            #expect(!Lock.save(record, holding: held, m.deps), "\(record)")
        }
        #expect(try m.listing() == ["login.lock"])
        // The same values with the two ids alike are saved.
        #expect(Lock.save(m.record(pid: 4322, group: 4322), holding: held, m.deps))
        #expect(Lock.removeRecord(holding: held, m.deps))
        #expect(try m.listing() == ["login.lock"])

        // A hold on another data folder's lock.
        let other = try Machine()
        let theirs = try #require(Lock.take(for: .attempt, other.deps).held)
        #expect(!Lock.save(m.record(), holding: theirs, m.deps))
        #expect(try m.listing() == ["login.lock"])
        #expect(try other.listing() == ["login.lock"])

        // A hold that was given up.
        held.release()
        #expect(!Lock.save(m.record(), holding: held, m.deps))
        #expect(try m.listing() == ["login.lock"])

        // A hold on a lock file that is no longer the one under the name.
        let stale = try #require(Lock.take(for: .attempt, m.deps).held)
        #expect(unlink(m.lockFile.path) == 0)
        #expect(FileManager.default.createFile(atPath: m.lockFile.path, contents: Data()))
        #expect(!Lock.save(m.record(), holding: stale, m.deps))
        #expect(!Lock.removeRecord(holding: stale, m.deps))
        #expect(try m.listing() == ["login.lock"])
    }

    @Test func aSaveThatFailsLeavesNothingBehind() throws {
        // The record's name is taken by a folder that is not empty, so the last step fails.
        let m = try Machine()
        let held = try #require(Lock.take(for: .attempt, m.deps).held)
        try FileManager.default.createDirectory(at: m.recordFile.appendingPathComponent("inside"), withIntermediateDirectories: true)
        #expect(!Lock.save(m.record(), holding: held, m.deps))
        #expect(try m.listing() == ["login-attempt.json", "login.lock"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: m.recordFile.path) == ["inside"])

        // Nothing can be made in the data folder at all.
        let locked = try Machine()
        let hold = try #require(Lock.take(for: .attempt, locked.deps).held)
        #expect(chmod(locked.data.path, 0o500) == 0)
        #expect(!Lock.save(locked.record(), holding: hold, locked.deps))
        #expect(chmod(locked.data.path, 0o700) == 0)
        #expect(try locked.listing() == ["login.lock"])

        // The new file turns out not to be the owner's.
        let foreign = try Machine()
        let theirs = try #require(Lock.take(for: .attempt, foreign.deps).held)
        foreign.owner = getuid() + 1
        #expect(!Lock.save(foreign.record(), holding: theirs, foreign.deps))
        #expect(try foreign.listing() == ["login.lock"])
    }

    @Test func aRecordIsReadStrictly() throws {
        let m = try Machine()
        let record = m.record()
        let good = try Self.form(record)

        try m.leave(bytes: good)
        #expect(Lock.readRecord(m.deps) == .record(record))

        // Another owner.
        m.owner = getuid() + 1
        #expect(Lock.readRecord(m.deps) == .unreadable)
        m.owner = getuid()

        // Not the one form a record has: more, less, or the same values written another way.
        let text = String(decoding: good, as: UTF8.self)
        let wrong: [(String, Data)] = [
            ("empty", Data()),
            ("not JSON", Data("hello".utf8)),
            ("a line end after it", good + Data("\n".utf8)),
            ("a space in it", Data(text.replacingOccurrences(of: ",", with: ", ").utf8)),
            ("one more value", Data(text.replacingOccurrences(of: "{", with: #"{"also":1,"#).utf8)),
            ("a link kept in it", Data(text.replacingOccurrences(of: "}", with: #","url":"https://example.com"}"#).utf8)),
            ("one value missing", Data(text.replacingOccurrences(of: #""created":1799999999000000,"#, with: "").utf8)),
            ("another order", Data(#"{"tool":"claude","pid":4321,"startTime":1111,"group":4321,"bootTime":5000000,"created":1799999999000000}"#.utf8)),
            ("a tool Ornetic does not know", Data(text.replacingOccurrences(of: "claude", with: "other").utf8)),
            ("a number as text", Data(text.replacingOccurrences(of: "4321,", with: #""4321","#).utf8)),
            ("longer than a record", good + Data(repeating: 32, count: 5000)),
            ("process id 1", try Self.form(m.record(pid: 1))),
            ("process id 0", try Self.form(m.record(pid: 0))),
            ("group 1", try Self.form(m.record(group: 1))),
            ("group 0", try Self.form(m.record(group: 0))),
            ("a negative group", try Self.form(m.record(group: -4321))),
            ("process id and group 1", try Self.form(m.record(pid: 1, group: 1))),
            ("process id and group 0", try Self.form(m.record(pid: 0, group: 0))),
            ("a negative process id and group", try Self.form(m.record(pid: -4321, group: -4321))),
            ("a group one above the process id", try Self.form(m.record(group: 4322))),
            ("a group one below the process id", try Self.form(m.record(group: 4320))),
            ("a process id that is not the group", try Self.form(m.record(pid: 5000))),
            ("no start time", try Self.form(m.record(start: 0))),
            ("no boot time", try Self.form(m.record(boot: 0))),
            ("a tool with no login inside Ornetic", try Self.form(m.record(tool: .antigravity))),
        ]
        for (name, bytes) in wrong {
            try m.leave(bytes: bytes)
            #expect(Lock.readRecord(m.deps) == .unreadable, "\(name)")
        }
        #expect(text.contains(#""created":1799999999000000,"#))

        // A link to a good record is not followed.
        #expect(unlink(m.recordFile.path) == 0)
        let elsewhere = m.root.appendingPathComponent("elsewhere.json")
        try good.write(to: elsewhere)
        #expect(symlink(elsewhere.path, m.recordFile.path) == 0)
        #expect(Lock.readRecord(m.deps) == .unreadable)

        // A folder.
        #expect(unlink(m.recordFile.path) == 0)
        try FileManager.default.createDirectory(at: m.recordFile, withIntermediateDirectories: false)
        #expect(Lock.readRecord(m.deps) == .unreadable)
        #expect(rmdir(m.recordFile.path) == 0)
        #expect(Lock.readRecord(m.deps) == .absent)

        // A file that cannot be opened.
        try m.leave(bytes: good)
        #expect(chmod(m.recordFile.path, 0o000) == 0)
        #expect(Lock.readRecord(m.deps) == .unreadable)
        #expect(m.events.isEmpty)
    }

    @Test func onlyAHolderDeletesTheRecordAndOnlyTheRecord() throws {
        let m = try Machine()
        let held = try #require(Lock.take(for: .attempt, m.deps).held)
        #expect(Lock.save(m.record(), holding: held, m.deps))
        let extra = m.data.appendingPathComponent("something-else")
        #expect(FileManager.default.createFile(atPath: extra.path, contents: Data("kept".utf8)))

        #expect(Lock.removeRecord(holding: held, m.deps))
        #expect(try m.listing() == ["login.lock", "something-else"])
        #expect(Lock.readRecord(m.deps) == .absent)
        // With none there, the answer is still that none is left.
        #expect(Lock.removeRecord(holding: held, m.deps))

        #expect(Lock.save(m.record(), holding: held, m.deps))
        held.release()
        #expect(!Lock.removeRecord(holding: held, m.deps))
        #expect(Lock.readRecord(m.deps) == .record(m.record()))
        #expect(try m.listing() == ["login-attempt.json", "login.lock", "something-else"])

        // A record the folder does not let go of is not reported as gone.
        let stuck = try Machine()
        let hold = try #require(Lock.take(for: .attempt, stuck.deps).held)
        #expect(Lock.save(stuck.record(), holding: hold, stuck.deps))
        #expect(chmod(stuck.data.path, 0o500) == 0)
        #expect(!Lock.removeRecord(holding: hold, stuck.deps))
        #expect(chmod(stuck.data.path, 0o700) == 0)
        #expect(Lock.readRecord(stuck.deps) == .record(stuck.record()))
    }

    @Test func aNewRecordCarriesTheToolsStartAndTheMacsMark() throws {
        let m = try Machine()
        m.boot = Lock.Boot(mark: 900, earliest: 800)
        m.starts = [611: .at(12_345)]
        #expect(Lock.record(tool: .codex, pid: 611, group: 611, m.deps)
            == Lock.Record(tool: .codex, pid: 611, startTime: 12_345, group: 611, bootTime: 900,
                           created: 1_800_000_000_000_000))
        // Without the tool's start time or the Mac's, there is no record to save.
        #expect(Lock.record(tool: .codex, pid: 999, group: 999, m.deps) == nil)
        m.starts = [611: .unknown]
        #expect(Lock.record(tool: .codex, pid: 611, group: 611, m.deps) == nil)
        m.starts = [611: .at(12_345)]
        // A tool that is not the first process of its own group is not one Ornetic started.
        for group in [Int32(612), 610, 1, 0, -611] {
            #expect(Lock.record(tool: .codex, pid: 611, group: group, m.deps) == nil, "group \(group)")
        }
        #expect(Lock.record(tool: .antigravity, pid: 611, group: 611, m.deps) == nil)
        #expect(Lock.record(tool: .codex, pid: 611, group: 611, m.deps) != nil)
        m.boot = nil
        #expect(Lock.record(tool: .codex, pid: 611, group: 611, m.deps) == nil)
        #expect(m.signals.isEmpty)
    }

    // MARK: A record left by a copy that crashed

    @Test func noRecordMeansNothingIsAskedOfTheMac() throws {
        let m = try Machine()
        m.boot = nil
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        #expect(m.events.isEmpty)
    }

    @Test func ruleOneARecordOfAnotherRunOfTheMacIsDeletedWithoutASignal() throws {
        // Everything else says "still running": the boot time alone decides, and it is looked at first.
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.obeys = [SIGTERM, SIGKILL]
        try m.leave(m.record(boot: 4_999_999))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        #expect(m.events.isEmpty)
        #expect(try m.listing() == ["login.lock"])
        #expect(m.alive == [4321])

        // A mark later than this run's is as foreign as an earlier one.
        let later = try Machine()
        later.alive = [4321]
        later.starts = [4321: .at(1_111)]
        later.obeys = [SIGTERM, SIGKILL]
        try later.leave(later.record(boot: 5_000_001))
        #expect(Self.label(Lock.take(for: .decision, later.deps)) == "taken")
        #expect(later.events.isEmpty)
        #expect(try later.listing() == ["login.lock"])
        #expect(later.alive == [4321])
    }

    @Test func ruleTwoARecordWhoseGroupIsEmptyIsDeleted() throws {
        let m = try Machine()
        m.starts = [4321: .at(1_111)]
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .removal, m.deps)) == "taken")
        // The group was looked at once; the process was not even asked about.
        #expect(m.events == [.look(4321)])
        #expect(try m.listing() == ["login.lock"])
    }

    @Test func ruleThreeTheToolThatStillRunsIsAskedToStop() throws {
        // The tool is known by its start time, so its group is stopped without a look at the other members:
        // even a list that cannot be read, or one with a parent outside the group, changes nothing here.
        let lists: [[Lock.Member]?] = [nil, [], Machine.orphans, [Lock.Member(pid: 4321, parent: 77)]]
        for list in lists {
            let m = try Machine()
            m.alive = [4321]
            m.starts = [4321: .at(1_111)]
            m.obeys = [SIGTERM]
            m.members = list.map { [4321: $0] } ?? [:]
            try m.leave(m.record())
            #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken", "\(String(describing: list))")
            #expect(m.events == [.look(4321), .asked(4321), .signal(4321, SIGTERM), .look(4321)],
                    "\(String(describing: list))")
            #expect(try m.listing() == ["login.lock"], "\(String(describing: list))")
        }
    }

    @Test func ruleThreeAGroupThatTakesAWhileIsWaitedForAndNotKilled() throws {
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.obeys = [SIGTERM]
        m.lingers = 3
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        #expect(m.signals == [.signal(4321, SIGTERM)])
        #expect(m.waited.beforeKill == 150)
        #expect(try m.listing() == ["login.lock"])
    }

    @Test func ruleThreeAGroupThatIgnoresTheRequestIsKilledAfterTheGrace() throws {
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.obeys = [SIGKILL]
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        #expect(m.signals == [.signal(4321, SIGTERM), .signal(4321, SIGKILL)])
        // The whole grace, in short pauses, lies between the two signals; none follows the second.
        #expect(m.waited.beforeKill == 2000)
        #expect(m.waited.afterKill == 0)
        let pauses = m.events.compactMap { if case .pause(let ms) = $0 { ms } else { nil } }
        #expect(pauses.count == 40)
        #expect(pauses.filter { $0 == 50 }.count == 40)
        #expect(m.events.first == .look(4321))
        #expect(m.events.last == .look(4321))
        #expect(try m.listing() == ["login.lock"])
    }

    @Test func ruleThreeAGroupThatDiesSlowlyAfterTheHardSignalIsWaitedFor() throws {
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.obeys = [SIGKILL]
        m.lingers = 4
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        #expect(m.signals == [.signal(4321, SIGTERM), .signal(4321, SIGKILL)])
        #expect(m.waited.beforeKill == 2000)
        #expect(m.waited.afterKill == 200)
        #expect(try m.listing() == ["login.lock"])
    }

    @Test func ruleThreeAStopThatCannotBeConfirmedKeepsTheRecord() throws {
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        let bytes = try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "leftover process")
        #expect(m.signals == [.signal(4321, SIGTERM), .signal(4321, SIGKILL)])
        #expect(m.waited.beforeKill == 2000)
        #expect(m.waited.afterKill == 1000)
        // The record is untouched and the lock is free: the next press tries again.
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        #expect(try m.listing() == ["login-attempt.json", "login.lock"])
        #expect(Self.free(m.lockFile))
        #expect(Self.label(Lock.take(for: .removal, m.deps)) == "leftover process")
        #expect(try Data(contentsOf: m.recordFile) == bytes)
    }

    @Test func ruleThreeAGroupThatEndsTooLateAfterTheHardSignalStillKeepsTheRecord() throws {
        // It would end one pause after the limit. Not confirmed in time is not confirmed.
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.obeys = [SIGKILL]
        m.lingers = 21
        let bytes = try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "leftover process")
        #expect(m.waited.afterKill == 1000)
        #expect(try Data(contentsOf: m.recordFile) == bytes)
    }

    @Test func ruleFourAProcessIdGivenToANewProcessIsNeverSignalled() throws {
        // The id is alive, with another start time, and a group with the recorded id has members. That group
        // is somebody else's.
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(2_222)]
        m.obeys = [SIGTERM, SIGKILL]
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        #expect(m.signals.isEmpty)
        #expect(m.events == [.look(4321), .asked(4321)])
        #expect(m.alive == [4321])
        #expect(try m.listing() == ["login.lock"])
    }

    @Test func ruleFiveWhatTheToolLeftBehindIsStopped() throws {
        // The tool is gone, and every process left in its group has been handed to the Mac's first process.
        let m = try Machine()
        m.alive = [4321]
        m.members = [4321: Machine.orphans]
        m.obeys = [SIGTERM]
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        // The members are listed once, before the first signal.
        #expect(m.events == [.look(4321), .asked(4321), .listed(4321), .signal(4321, SIGTERM), .look(4321)])
        #expect(try m.listing() == ["login.lock"])

        let hard = try Machine()
        hard.alive = [4321]
        hard.members = [4321: Machine.orphans]
        hard.obeys = [SIGKILL]
        try hard.leave(hard.record())
        #expect(Self.label(Lock.take(for: .decision, hard.deps)) == "taken")
        #expect(hard.signals == [.signal(4321, SIGTERM), .signal(4321, SIGKILL)])
        #expect(hard.events.filter { $0 == .listed(4321) }.count == 1)
        #expect(hard.events.prefix(3) == [.look(4321), .asked(4321), .listed(4321)])
        #expect(hard.waited.beforeKill == 2000)
        #expect(hard.waited.afterKill == 0)
        #expect(try hard.listing() == ["login.lock"])

        // One process alone, handed to the first process.
        let single = try Machine()
        single.alive = [4321]
        single.members = [4321: [Lock.Member(pid: 4400, parent: 1)]]
        single.obeys = [SIGTERM]
        try single.leave(single.record())
        #expect(Self.label(Lock.take(for: .decision, single.deps)) == "taken")
        #expect(single.signals == [.signal(4321, SIGTERM)])
        #expect(try single.listing() == ["login.lock"])
    }

    @Test func ruleFiveAChainOfLeftoversIsStopped() throws {
        // A member's parent may be another member, as long as the chain ends at the Mac's first process.
        let chains: [[Lock.Member]] = [
            [Lock.Member(pid: 4400, parent: 1), Lock.Member(pid: 4401, parent: 4400)],
            [Lock.Member(pid: 4401, parent: 4400), Lock.Member(pid: 4400, parent: 1)],
            [Lock.Member(pid: 4400, parent: 1), Lock.Member(pid: 4401, parent: 4400),
             Lock.Member(pid: 4402, parent: 4401), Lock.Member(pid: 4403, parent: 4400),
             Lock.Member(pid: 4404, parent: 1)],
        ]
        for chain in chains {
            let m = try Machine()
            m.alive = [4321]
            m.members = [4321: chain]
            m.obeys = [SIGKILL]
            try m.leave(m.record())
            #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken", "\(chain)")
            #expect(m.signals == [.signal(4321, SIGTERM), .signal(4321, SIGKILL)], "\(chain)")
            #expect(try m.listing() == ["login.lock"], "\(chain)")
        }
    }

    @Test func ruleFiveAGroupWithAParentOutsideItIsNeverSignalled() throws {
        // A member whose parent is neither the Mac's first process nor another member was started by something
        // that still runs. The group took the id after the tool's own group had ended, and it is left alone.
        let own = getpid()
        let groups: [(String, [Lock.Member])] = [
            ("one member of a running parent", [Lock.Member(pid: 4400, parent: 900)]),
            ("the first of two", [Lock.Member(pid: 4400, parent: 900), Lock.Member(pid: 4401, parent: 1)]),
            ("the last of three", [Lock.Member(pid: 4400, parent: 1), Lock.Member(pid: 4401, parent: 4400),
                                   Lock.Member(pid: 4402, parent: 900)]),
            ("the one in the middle", [Lock.Member(pid: 4400, parent: 1), Lock.Member(pid: 4401, parent: 900),
                                       Lock.Member(pid: 4402, parent: 4401)]),
            ("every member", [Lock.Member(pid: 4400, parent: 900), Lock.Member(pid: 4401, parent: 901)]),
            ("a child of the group's old id, which no process has", [Lock.Member(pid: 4400, parent: 4321)]),
            ("a child of this very process", [Lock.Member(pid: 4400, parent: own), Lock.Member(pid: 4401, parent: 1)]),
            ("a parent of 0", [Lock.Member(pid: 4400, parent: 0), Lock.Member(pid: 4401, parent: 1)]),
            ("a parent below 0", [Lock.Member(pid: 4400, parent: -1)]),
            ("a parent of 2", [Lock.Member(pid: 4400, parent: 2)]),
        ]
        for (name, members) in groups {
            let m = try Machine()
            m.alive = [4321]
            m.members = [4321: members]
            m.obeys = [SIGTERM, SIGKILL]
            let bytes = try m.leave(m.record())
            #expect(Self.label(Lock.take(for: .decision, m.deps)) == "leftover process", "\(name)")
            // Not one signal, no waiting, and the record and the group are as they were.
            #expect(m.events == [.look(4321), .asked(4321), .listed(4321)], "\(name)")
            #expect(m.signals.isEmpty, "\(name)")
            #expect(m.alive == [4321], "\(name)")
            #expect(try Data(contentsOf: m.recordFile) == bytes, "\(name)")
            #expect(try m.listing() == ["login-attempt.json", "login.lock"], "\(name)")
            #expect(Self.free(m.lockFile), "\(name)")
            // The next press finds the same and does the same.
            #expect(Self.label(Lock.take(for: .removal, m.deps)) == "leftover process", "\(name)")
            #expect(m.signals.isEmpty, "\(name)")
            #expect(try Data(contentsOf: m.recordFile) == bytes, "\(name)")
        }
    }

    @Test func ruleFiveAListThatCannotBeReadSignalsNothing() throws {
        let m = try Machine()
        m.alive = [4321]
        m.obeys = [SIGTERM, SIGKILL]
        // Another group can be listed; the record's own cannot.
        m.members = [4322: Machine.orphans]
        let bytes = try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(m.events == [.look(4321), .asked(4321), .listed(4321)])
        #expect(m.signals.isEmpty)
        #expect(m.alive == [4321])
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        #expect(try m.listing() == ["login-attempt.json", "login.lock"])
        #expect(Self.free(m.lockFile))

        // A caller that hands over no way to list a group gets the same answer.
        var plain = Lock.Dependencies(
            dataFolder: m.data, owner: getuid(), ownGroup: getpgrp(),
            boot: { Lock.Boot(mark: 5_000_000, earliest: 4_000_000) },
            processStart: { _ in .noProcess }, groupHasMembers: { _ in true },
            signalGroup: m.deps.signalGroup, pause: { _ in }, now: { 0 })
        #expect(plain.groupMembers(4321) == nil)
        #expect(Self.label(Lock.take(for: .decision, plain)) == "failed")
        #expect(m.signals.isEmpty)
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        // With a list handed over, the same caller stops the group: the list alone held it back.
        plain.groupMembers = { _ in Machine.orphans }
        #expect(Self.label(Lock.take(for: .decision, plain)) == "leftover process")
        #expect(m.signals == [.signal(4321, SIGTERM), .signal(4321, SIGKILL)])
    }

    @Test func ruleFiveAGroupThatHasGoneMeanwhileIsCleared() throws {
        // The group had members at the first look and has none when they are listed: it ended in between.
        let m = try Machine()
        m.alive = [4321]
        m.members = [4321: []]
        m.obeys = [SIGTERM, SIGKILL]
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        #expect(m.events == [.look(4321), .asked(4321), .listed(4321)])
        #expect(m.signals.isEmpty)
        #expect(try m.listing() == ["login.lock"])
    }

    @Test func ruleFiveAStopThatCannotBeConfirmedKeepsTheRecord() throws {
        let m = try Machine()
        m.alive = [4321]
        m.members = [4321: Machine.orphans]
        let bytes = try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "leftover process")
        #expect(m.signals == [.signal(4321, SIGTERM), .signal(4321, SIGKILL)])
        #expect(m.waited.beforeKill == 2000)
        #expect(m.waited.afterKill == 1000)
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        #expect(Self.free(m.lockFile))
    }

    @Test func aRecordWhoseGroupIsNotItsProcessIdIsTreatedAsUnreadable() throws {
        // Ornetic starts a tool as the first process of a new group, so a record of its own names one number
        // twice. A record that names two was not saved by it, however well it is formed: nothing it names is
        // asked about or signalled. It stays when it was written since the Mac started and goes when it was
        // written before.
        let now = Date()
        let boot = Self.micros(now.addingTimeInterval(-3600))
        let pairs: [(pid: Int32, group: Int32)] = [(4321, 5000), (5000, 4321), (4321, 4322), (4321, 4320)]
        for (pid, group) in pairs {
            let name = "process \(pid), group \(group)"
            // Everything else says "a tool that still runs" for one id and "leftovers" for the other.
            let prepare: (Machine) -> Void = { m in
                m.boot = Lock.Boot(mark: boot, earliest: boot)
                m.alive = [pid, group]
                m.starts = [pid: .at(1_111)]
                m.members = [pid: Machine.orphans, group: Machine.orphans]
                m.obeys = [SIGTERM, SIGKILL]
            }

            let since = try Machine()
            prepare(since)
            let bytes = try since.leave(since.record(pid: pid, group: group))
            #expect(Lock.readRecord(since.deps) == .unreadable, "\(name)")
            #expect(Self.label(Lock.take(for: .decision, since.deps)) == "damaged record", "\(name)")
            #expect(since.events.isEmpty, "\(name)")
            #expect(try Data(contentsOf: since.recordFile) == bytes, "\(name)")
            #expect(try since.listing() == ["login-attempt.json", "login.lock"], "\(name)")
            #expect(Self.free(since.lockFile), "\(name)")
            #expect(Self.label(Lock.take(for: .removal, since.deps)) == "damaged record", "\(name)")
            #expect(try Data(contentsOf: since.recordFile) == bytes, "\(name)")

            let before = try Machine()
            prepare(before)
            try before.leave(before.record(pid: pid, group: group))
            try before.recordWritten(now.addingTimeInterval(-7200))
            #expect(Lock.readRecord(before.deps) == .unreadable, "\(name)")
            #expect(Self.label(Lock.take(for: .decision, before.deps)) == "taken", "\(name)")
            #expect(before.events.isEmpty, "\(name)")
            #expect(try before.listing() == ["login.lock"], "\(name)")
        }

        // The same record with the two ids alike is read, and its tool is stopped.
        let alike = try Machine()
        alike.boot = Lock.Boot(mark: boot, earliest: boot)
        alike.alive = [4321]
        alike.starts = [4321: .at(1_111)]
        alike.obeys = [SIGTERM]
        try alike.leave(alike.record())
        #expect(Lock.readRecord(alike.deps) == .record(alike.record()))
        #expect(Self.label(Lock.take(for: .decision, alike.deps)) == "taken")
        #expect(alike.signals == [.signal(4321, SIGTERM)])
    }

    @Test func ruleSixAnUnreadableRecordWrittenSinceBootStaysHoweverOldItIs() throws {
        // The Mac has been up for more than a year and the file is almost as old.
        let m = try Machine()
        let now = Date()
        let boot = Self.micros(now.addingTimeInterval(-400 * 86_400))
        m.boot = Lock.Boot(mark: boot, earliest: boot)
        m.alive = [4321]
        m.obeys = [SIGTERM, SIGKILL]
        let bytes = Data("damaged".utf8)
        try m.leave(bytes: bytes)
        try m.recordWritten(now.addingTimeInterval(-399 * 86_400))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "damaged record")
        #expect(m.events.isEmpty)
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        #expect(try m.listing() == ["login-attempt.json", "login.lock"])
        #expect(Self.free(m.lockFile))
        // Asking again changes nothing.
        #expect(Self.label(Lock.take(for: .removal, m.deps)) == "damaged record")
        #expect(try Data(contentsOf: m.recordFile) == bytes)

        // Written a moment ago.
        let fresh = try Machine()
        fresh.boot = Lock.Boot(mark: boot, earliest: boot)
        try fresh.leave(bytes: Data())
        #expect(Self.label(Lock.take(for: .decision, fresh.deps)) == "damaged record")
        #expect(try fresh.listing() == ["login-attempt.json", "login.lock"])

        // Made before the Mac started and written again since: the last writing is what counts.
        let again = try Machine()
        again.boot = Lock.Boot(mark: boot, earliest: boot)
        try again.leave(bytes: Data("damaged".utf8))
        try again.recordWritten(now.addingTimeInterval(-500 * 86_400))
        try again.recordWritten(now.addingTimeInterval(-86_400))
        var st = stat()
        #expect(lstat(again.recordFile.path, &st) == 0)
        #expect(UInt64(st.st_birthtimespec.tv_sec) * 1_000_000 < boot)
        #expect(UInt64(st.st_mtimespec.tv_sec) * 1_000_000 > boot)
        #expect(Self.label(Lock.take(for: .decision, again.deps)) == "damaged record")
        #expect(try again.listing() == ["login-attempt.json", "login.lock"])
    }

    @Test func ruleSixAnUnreadableRecordWrittenBeforeBootIsDeleted() throws {
        let m = try Machine()
        let now = Date()
        let boot = Self.micros(now.addingTimeInterval(-3600))
        m.boot = Lock.Boot(mark: boot, earliest: boot)
        try m.leave(bytes: Data("damaged".utf8))
        try m.recordWritten(now.addingTimeInterval(-7200))
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "taken")
        #expect(m.events.isEmpty)
        #expect(try m.listing() == ["login.lock"])
    }

    @Test func ruleSixGoesByTheEarliestTimeAFileOfThisRunCanCarry() throws {
        // The clock was set back after the Mac started: files written since can carry times before the mark,
        // but not before the earliest time.
        let now = Date()
        let mark = Self.micros(now.addingTimeInterval(-3600))
        let earliest = Self.micros(now.addingTimeInterval(-7200))

        let between = try Machine()
        between.boot = Lock.Boot(mark: mark, earliest: earliest)
        try between.leave(bytes: Data("damaged".utf8))
        try between.recordWritten(now.addingTimeInterval(-5400))
        #expect(Self.label(Lock.take(for: .decision, between.deps)) == "damaged record")
        #expect(try between.listing() == ["login-attempt.json", "login.lock"])

        let before = try Machine()
        before.boot = Lock.Boot(mark: mark, earliest: earliest)
        try before.leave(bytes: Data("damaged".utf8))
        try before.recordWritten(now.addingTimeInterval(-9000))
        #expect(Self.label(Lock.take(for: .decision, before.deps)) == "taken")
        #expect(try before.listing() == ["login.lock"])
    }

    @Test func ruleSixKeepsARecordWrittenAtTheVeryMomentTheMacStarted() throws {
        // Only a time strictly before the earliest one counts as before the Mac started.
        let seconds = 1_700_000_000
        let cases: [(micros: Int32, answer: String)] = [
            (250_000, "damaged record"), (250_001, "damaged record"), (249_999, "taken"),
        ]
        for (micros, answer) in cases {
            let m = try Machine()
            m.boot = Lock.Boot(mark: 1_700_000_500_000_000, earliest: 1_700_000_000_250_000)
            try m.leave(bytes: Data("damaged".utf8))
            try m.recordWritten(seconds: seconds, micros: micros)
            var st = stat()
            #expect(lstat(m.recordFile.path, &st) == 0, "\(micros)")
            #expect(st.st_mtimespec.tv_sec == seconds, "\(micros)")
            #expect(st.st_mtimespec.tv_nsec == Int(micros) * 1000, "\(micros)")
            #expect(Self.label(Lock.take(for: .decision, m.deps)) == answer, "\(micros)")
            #expect(try m.listing() == (answer == "taken" ? ["login.lock"] : ["login-attempt.json", "login.lock"]),
                    "\(micros)")
            #expect(m.events.isEmpty, "\(micros)")
        }
    }

    @Test func ruleSixKeepsARecordWhoseTimeMakesNoSense() throws {
        // A time before 1970 is no time a record was ever written at, so it proves nothing about this run.
        let m = try Machine()
        let bytes = Data("damaged".utf8)
        try m.leave(bytes: bytes)
        try m.recordWritten(seconds: -86_400, micros: 0)
        var st = stat()
        #expect(lstat(m.recordFile.path, &st) == 0)
        #expect(st.st_mtimespec.tv_sec == -86_400)
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "damaged record")
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        #expect(Self.free(m.lockFile))
    }

    @Test func ruleSixCoversEverythingThatIsNotARecord() throws {
        let now = Date()
        let boot = Self.micros(now.addingTimeInterval(-3600))

        // A link, even one to a good record, is not followed: the link's own time counts.
        let link = try Machine()
        link.boot = Lock.Boot(mark: boot, earliest: boot)
        let elsewhere = link.root.appendingPathComponent("elsewhere.json")
        try Self.form(link.record(boot: 77)).write(to: elsewhere)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7200)], ofItemAtPath: elsewhere.path)
        #expect(symlink(elsewhere.path, link.recordFile.path) == 0)
        #expect(Self.label(Lock.take(for: .decision, link.deps)) == "damaged record")
        #expect(try link.listing() == ["login-attempt.json", "login.lock"])
        #expect(FileManager.default.fileExists(atPath: elsewhere.path))

        // A folder.
        let folder = try Machine()
        folder.boot = Lock.Boot(mark: boot, earliest: boot)
        try FileManager.default.createDirectory(at: folder.recordFile, withIntermediateDirectories: false)
        #expect(Self.label(Lock.take(for: .decision, folder.deps)) == "damaged record")
        #expect(try folder.listing() == ["login-attempt.json", "login.lock"])

        // A record with something added to it, whose tool would otherwise be stopped.
        let added = try Machine()
        added.boot = Lock.Boot(mark: boot, earliest: boot)
        added.alive = [4321]
        added.obeys = [SIGTERM, SIGKILL]
        let text = String(decoding: try Self.form(added.record(boot: boot)), as: UTF8.self)
        try added.leave(bytes: Data(text.replacingOccurrences(of: "{", with: #"{"also":1,"#).utf8))
        #expect(Self.label(Lock.take(for: .decision, added.deps)) == "damaged record")
        #expect(added.events.isEmpty)
        #expect(try added.listing() == ["login-attempt.json", "login.lock"])
    }

    @Test func whenTheMacsStartCannotBeReadNothingIsDecided() throws {
        // A good record that would be stopped, and a damaged one that would be deleted.
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.obeys = [SIGTERM, SIGKILL]
        let bytes = try m.leave(m.record())
        m.boot = nil
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(m.events.isEmpty)
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        #expect(Self.free(m.lockFile))

        let damaged = try Machine()
        try damaged.leave(bytes: Data("damaged".utf8))
        try damaged.recordWritten(Date(timeIntervalSince1970: 1_000_000))
        damaged.boot = nil
        #expect(Self.label(Lock.take(for: .decision, damaged.deps)) == "failed")
        #expect(try damaged.listing() == ["login-attempt.json", "login.lock"])
        #expect(Self.free(damaged.lockFile))
    }

    @Test func whenTheProcessTableCannotBeReadNothingIsSignalled() throws {
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .unknown]
        m.obeys = [SIGTERM, SIGKILL]
        let bytes = try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(m.signals.isEmpty)
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        #expect(Self.free(m.lockFile))
        #expect(m.alive == [4321])
    }

    @Test func aRecordThatCannotBeDeletedIsAnError() throws {
        // The record is of another run of the Mac, but the folder does not let it go.
        let m = try Machine()
        #expect(FileManager.default.createFile(atPath: m.lockFile.path, contents: Data()))
        let bytes = try m.leave(m.record(boot: 77))
        #expect(chmod(m.data.path, 0o500) == 0)
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(chmod(m.data.path, 0o700) == 0)
        #expect(try Data(contentsOf: m.recordFile) == bytes)
        #expect(Self.free(m.lockFile))
    }

    @Test func aRecordsNameThatCannotBeAskedAboutRefusesEverything() throws {
        // The data folder's path is so long that the lock file's name still fits in a path and the record's
        // does not. Whether a record is there cannot be found out, so nobody gets the lock.
        let m = try Machine()
        var folder = m.root
        while 1008 - folder.path.utf8.count > 200 {
            folder.appendPathComponent(String(repeating: "d", count: 99), isDirectory: true)
        }
        folder.appendPathComponent(String(repeating: "d", count: 1008 - folder.path.utf8.count - 1), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(folder.path.utf8.count == 1008)
        m.dataFolder = folder
        let lockFile = folder.appendingPathComponent("login.lock", isDirectory: false)
        let recordPath = folder.appendingPathComponent("login-attempt.json", isDirectory: false).path
        var st = stat()
        let asked = lstat(recordPath, &st), why = errno
        #expect(asked == -1)
        #expect(why == ENAMETOOLONG)

        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.obeys = [SIGTERM, SIGKILL]
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "failed")
        #expect(Self.label(Lock.take(for: .removal, m.deps)) == "failed")
        #expect(Self.label(Lock.takeForGate(m.deps)) == "failed")
        #expect(Lock.readRecord(m.deps) == .unreadable)
        #expect(m.events.isEmpty)
        // The lock itself could be taken, and was given back each time.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["login.lock"])
        #expect(Self.free(lockFile))
    }

    @Test func aGroupThatMustNeverBeSignalledNeverIs() throws {
        // Group 0 would mean the caller's own group, group 1 and below every process of the user. Such a
        // record was never saved by Ornetic, so it counts as damaged.
        // That holds whether the record names the tool's process under the same id or under another.
        for group in [Int32(0), 1, -1, -4321] {
            for pid in [group, 4321] {
                let m = try Machine()
                m.alive = [group, 4321]
                m.starts = [pid: .at(1_111)]
                m.members = [group: Machine.orphans, 4321: Machine.orphans]
                m.obeys = [SIGTERM, SIGKILL]
                let bytes = try m.leave(m.record(pid: pid, group: group))
                #expect(Self.label(Lock.take(for: .decision, m.deps)) == "damaged record", "\(pid) in \(group)")
                #expect(m.events.isEmpty, "\(pid) in \(group)")
                #expect(try Data(contentsOf: m.recordFile) == bytes, "\(pid) in \(group)")
            }
        }

        // The test's own group, with the tool "still running" and with only "leftovers". The record is one
        // Ornetic could have saved, so it is read; the group is what stops the signal.
        let own = getpgrp()
        for running in [true, false] {
            let m = try Machine()
            #expect(m.ownGroup == own)
            m.alive = [own]
            m.starts = running ? [own: .at(1_111)] : [:]
            m.members = [own: Machine.orphans]
            m.obeys = [SIGTERM, SIGKILL]
            let bytes = try m.leave(m.record(pid: own, group: own))
            #expect(Lock.readRecord(m.deps) == .record(m.record(pid: own, group: own)), "running \(running)")
            #expect(Self.label(Lock.take(for: .decision, m.deps)) == "damaged record", "running \(running)")
            #expect(m.signals.isEmpty, "running \(running)")
            #expect(m.events == (running ? [.look(own), .asked(own)] : [.look(own), .asked(own), .listed(own)]),
                    "running \(running)")
            #expect(try Data(contentsOf: m.recordFile) == bytes, "running \(running)")
            #expect(Self.free(m.lockFile), "running \(running)")
        }

        // Where no signal is called for, such a record is cleared like any other.
        let reused = try Machine()
        reused.alive = [own]
        reused.starts = [own: .at(2_222)]
        try reused.leave(reused.record(pid: own, group: own))
        #expect(Self.label(Lock.take(for: .decision, reused.deps)) == "taken")
        #expect(reused.signals.isEmpty)
        #expect(try reused.listing() == ["login.lock"])
    }

    @Test func aLimitThatMakesNoSenseMeansNoWaitingAtAll() throws {
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.grace = -.infinity
        m.confirmLimit = .nan
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "leftover process")
        #expect(m.events == [.look(4321), .asked(4321), .signal(4321, SIGTERM), .look(4321),
                             .signal(4321, SIGKILL), .look(4321)])
    }

    @Test func aLimitBeyondAnHourIsCutToAnHour() throws {
        let m = try Machine()
        m.alive = [4321]
        m.starts = [4321: .at(1_111)]
        m.grace = 1e30
        m.confirmLimit = 1
        try m.leave(m.record())
        #expect(Self.label(Lock.take(for: .decision, m.deps)) == "leftover process")
        #expect(m.waited.beforeKill == 3_600_000)
        #expect(m.waited.afterKill == 1000)
        #expect(m.signals == [.signal(4321, SIGTERM), .signal(4321, SIGKILL)])
    }

    // MARK: The live machine, without a signal

    @Test func theLiveSenderRefusesWhatMustNeverBeSignalled() throws {
        // A list in the test stands in for the system call: nothing here reaches a process.
        var delivered: [[Int32]] = []
        let deliver: (pid_t, Int32) -> Int32 = { group, signal in
            delivered.append([group, signal])
            return 0
        }
        let own = getpgrp()
        for group in [Int32(0), 1, -1, -4321, own] {
            #expect(!Lock.send(SIGTERM, to: group, with: deliver), "group \(group)")
            #expect(!Lock.send(SIGKILL, to: group, with: deliver), "group \(group)")
        }
        // The caller's group is read anew, and one that is handed over is refused as well.
        #expect(!Lock.send(SIGTERM, to: 777, ownGroup: 777, with: deliver))
        // Only the two stopping signals are ever sent.
        for signal in [Int32(0), SIGHUP, SIGINT, SIGSTOP, SIGCONT, SIGUSR1, -1] {
            #expect(!Lock.send(signal, to: 4321, ownGroup: 9, with: deliver), "signal \(signal)")
        }
        #expect(delivered.isEmpty)

        #expect(Lock.send(SIGTERM, to: 4321, ownGroup: 9, with: deliver))
        #expect(Lock.send(SIGKILL, to: 4322, ownGroup: 9, with: deliver))
        #expect(delivered == [[4321, SIGTERM], [4322, SIGKILL]])
        // A signal the system refuses is reported as not sent.
        #expect(!Lock.send(SIGTERM, to: 4321, ownGroup: 9, with: { _, _ in -1 }))
    }

    @Test func theProcessTableGivesStartTimesAndTellsAGoneProcessFromAnError() throws {
        let mine = try #require(Subprocess.startTime(getpid()))
        #expect(Lock.tableStart(getpid()) == .at(mine))
        #expect(Lock.tableStart(getpid()) == .at(mine))
        // The first process belongs to another user, and the table still answers.
        guard case .at(let first) = Lock.tableStart(1) else {
            Issue.record("the first process has no start time")
            return
        }
        #expect(first <= mine)
        // No process can have this id.
        #expect(Lock.tableStart(99_999_999) == .noProcess)
        #expect(Lock.tableStart(0) == .unknown)
        #expect(Lock.tableStart(-1) == .unknown)
    }

    @Test func theProcessTableListsAGroupsMembersWithTheirParents() throws {
        // Only looking. The one process this test ends is the child it starts here.
        let child = try Sleeper()
        #expect(getpgid(child.pid) == child.pid)
        #expect(child.pid != getpgrp())
        #expect(Lock.tableMembers(child.pid) == [Lock.Member(pid: child.pid, parent: getpid())])
        #expect(Lock.tableMembers(child.pid) == [Lock.Member(pid: child.pid, parent: getpid())])
        // This test's own group lists this very process, with its real parent.
        let mine = try #require(Lock.tableMembers(getpgrp()))
        #expect(mine.filter { $0.pid == getpid() } == [Lock.Member(pid: getpid(), parent: getppid())])
        #expect(!mine.contains { $0.pid == child.pid })
        #expect(Set(mine.map(\.pid)).count == mine.count)
        // No group can have this id: the list is read, and it is empty.
        #expect(Lock.tableMembers(99_999_999) == [])
        // A group id that no tool of Ornetic's can have is not listed at all.
        for group in [Int32(1), 0, -1, -4321] {
            #expect(Lock.tableMembers(group) == nil, "group \(group)")
        }
        // Once the child has ended and been waited for, its group has no member.
        child.end()
        #expect(Lock.tableMembers(child.pid) == [])
    }

    @Test func theMacsStartIsReadTheSameWayEveryTime() throws {
        let boot = try #require(Lock.liveBoot())
        #expect(Lock.liveBoot() == boot)
        #expect(Lock.tableStart(1) == .at(boot.mark))
        #expect(boot.earliest <= boot.mark)
        #expect(boot.earliest > 0)
        let kernel = try #require(Lock.kernelBootTime())
        #expect(boot.earliest == min(boot.mark, kernel))
        // Both lie in the past, and this test's own process started after them.
        let mine = try #require(Subprocess.startTime(getpid()))
        #expect(boot.mark <= mine)
        #expect(boot.mark < Self.micros(Date()))
    }

    @Test func theLiveMachineIsWiredToTheAppsOwnFolderAndLimits() throws {
        let m = try Machine()
        let env = PDEnvironment(home: m.root.appendingPathComponent("home"), appSupport: m.data)
        var live = Lock.Dependencies.live(env)
        // The real sender is taken out before anything else is done: whatever this test asks for, a signal
        // can only reach the list of the temporary machine.
        live.signalGroup = m.deps.signalGroup
        #expect(live.dataFolder == m.data)
        #expect(live.owner == getuid())
        #expect(live.ownGroup == getpgrp())
        #expect(live.grace == 2)
        #expect(live.confirmLimit == 1)
        #expect(Lock.stopGrace == 2)
        #expect(Lock.goneLimit == 1)
        #expect(live.boot() == Lock.liveBoot())
        #expect(live.processStart(getpid()) == Lock.tableStart(getpid()))
        #expect(live.processStart(99_999_999) == .noProcess)
        // The first process is another user's, and its start time is still read and not taken for "gone".
        #expect(live.processStart(1) == Lock.tableStart(1))
        #expect(live.processStart(1) != .noProcess)
        #expect(live.processStart(1) != .unknown)
        // Only looking: this process's own group has members, a group that cannot be has none.
        #expect(live.groupHasMembers(getpgrp()))
        #expect(!live.groupHasMembers(99_999_999))
        let now = live.now()
        #expect(now > 1_700_000_000_000_000)
        #expect(now <= Self.micros(Date()) + 1_000_000)
        // The live pause really waits, here for a fiftieth of a second, and a length below zero is no wait.
        let before = DispatchTime.now().uptimeNanoseconds
        live.pause(0.02)
        live.pause(-5)
        #expect(DispatchTime.now().uptimeNanoseconds - before >= 15_000_000)

        // The real pieces together, on a temporary folder: take, save, read, clear. The record names a child
        // this test started in a group of its own, as a tool is started, and no other process or group.
        let tool = try Sleeper()
        #expect(live.groupHasMembers(tool.pid))
        #expect(live.groupMembers(tool.pid) == [Lock.Member(pid: tool.pid, parent: getpid())])
        #expect(live.groupMembers(99_999_999) == [])
        let held = try #require(Lock.take(for: .decision, live).held)
        #expect(held.turnIntoAttempt())
        let record = try #require(Lock.record(tool: .claude, pid: tool.pid, group: tool.pid, live))
        #expect(record.pid == tool.pid)
        #expect(record.group == tool.pid)
        #expect(record.startTime == Subprocess.startTime(tool.pid))
        #expect(record.bootTime == Lock.liveBoot()?.mark)
        // A group that is not the tool's own, or the test's own group, gives no record to save.
        #expect(Lock.record(tool: .claude, pid: tool.pid, group: tool.pid + 1, live) == nil)
        #expect(Lock.record(tool: .claude, pid: getpid(), group: tool.pid, live) == nil)
        #expect(Lock.save(record, holding: held, live))
        #expect(Lock.readRecord(live) == .record(record))
        #expect(Lock.removeRecord(holding: held, live))
        #expect(try m.listing() == ["login.lock"])
        // Nothing was signalled through the lock's sender, and the child is ended by its own id alone.
        #expect(m.signals.isEmpty)
        #expect(m.events.isEmpty)
        tool.end()
        #expect(!live.groupHasMembers(tool.pid))
    }
}
