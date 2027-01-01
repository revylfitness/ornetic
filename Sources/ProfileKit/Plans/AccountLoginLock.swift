import Darwin
import Foundation

/// The lock and the attempt record that keep logins one at a time.
///
/// The lock is a file in the app data folder, held for as long as its handle stays open. Whoever holds it is the
/// only one deciding about a login, running one inside Ornetic, or removing an account. The record says which
/// command-line tool a login inside Ornetic started, so that a copy of Ornetic that crashed leaves enough behind
/// for the next one to stop that tool and nothing else.
///
/// Every answer here is the refusing one when a fact cannot be established. No process is ever signalled on a
/// guess, and nothing is cleared because it is old.
public enum AccountLoginLock {
    /// The lock file's name. It stands in this file only; a check in scripts/guards.zsh keeps it so.
    private static let lockName = "login.lock"
    /// The attempt record's name.
    private static let recordName = "login-attempt.json"
    /// A record is far shorter than this. A longer file is not a record.
    private static let recordLimit = 4096

    /// How long a group that was asked to stop gets before it is killed.
    public static let stopGrace: TimeInterval = 2
    /// How long the check that a group has gone may take.
    public static let goneLimit: TimeInterval = 1
    /// The pause between two looks at a group, in thousandths of a second.
    static let lookEvery = 50

    // MARK: What the machine supplies

    /// Why the lock is held.
    public enum Purpose: String, Sendable, Hashable, CaseIterable {
        /// While Ornetic works out what a Log In press should do.
        case decision
        /// From the start of a login inside Ornetic until stopping it has fully ended.
        case attempt
        /// Around the whole of Remove Account.
        case removal
        /// The look a Terminal login takes before it starts. Such a hold reads, saves and clears no record.
        case gate
    }

    /// What the process table says about one process id.
    public enum ProcessStart: Sendable, Equatable {
        /// A process has this id, and it started at this time (microseconds since 1970).
        case at(UInt64)
        /// No process has this id.
        case noProcess
        /// The table could not be read. Nothing may be concluded, and nothing is signalled.
        case unknown
    }

    /// When this Mac started, as two times in microseconds since 1970.
    public struct Boot: Sendable, Equatable {
        /// The same for as long as the Mac stays up and different after a restart, whatever happens to the
        /// clock in between. A record carries the value of the run of the Mac it was made in.
        public var mark: UInt64
        /// No file written since the Mac started carries an earlier time than this.
        public var earliest: UInt64

        public init(mark: UInt64, earliest: UInt64) {
            self.mark = mark
            self.earliest = earliest
        }
    }

    /// One process of a group.
    public struct Member: Sendable, Equatable {
        public var pid: pid_t
        /// The id of its parent. A process whose parent has ended is given the Mac's first process, id 1.
        public var parent: pid_t

        public init(pid: pid_t, parent: pid_t) {
            self.pid = pid
            self.parent = parent
        }
    }

    public struct Dependencies: Sendable {
        /// The app data folder. It is never created here: a missing folder is an error.
        public var dataFolder: URL
        /// The user every file here must belong to.
        public var owner: uid_t
        /// The caller's own process group, which is never signalled.
        public var ownGroup: pid_t
        /// When this Mac started, or nil when that cannot be read.
        public var boot: @Sendable () -> Boot?
        public var processStart: @Sendable (pid_t) -> ProcessStart
        /// Whether a process group still has a member.
        public var groupHasMembers: @Sendable (pid_t) -> Bool
        /// Every member of a process group with its parent, or nil when the list cannot be read. Without a
        /// list, what a tool left behind is never signalled.
        public var groupMembers: @Sendable (_ group: pid_t) -> [Member]?
        /// Sends one signal to a whole process group.
        public var signalGroup: @Sendable (_ group: pid_t, _ signal: Int32) -> Void
        /// Waits this many seconds.
        public var pause: @Sendable (TimeInterval) -> Void
        /// The time on the clock, in microseconds since 1970. Only a new record's creation time uses it.
        public var now: @Sendable () -> UInt64
        /// How long a group that was asked to stop gets before it is killed.
        public var grace: TimeInterval
        /// How long the check that a group has gone may take.
        public var confirmLimit: TimeInterval
        /// Runs between locking the file and looking at its path again. Only tests set it.
        var afterLocking: @Sendable () -> Void = {}

        /// A caller that hands over no way to list a group's members gets the answer "cannot be read".
        public init(dataFolder: URL, owner: uid_t, ownGroup: pid_t,
                    boot: @escaping @Sendable () -> Boot?,
                    processStart: @escaping @Sendable (pid_t) -> ProcessStart,
                    groupHasMembers: @escaping @Sendable (pid_t) -> Bool,
                    groupMembers: @escaping @Sendable (_ group: pid_t) -> [Member]? = { _ in nil },
                    signalGroup: @escaping @Sendable (_ group: pid_t, _ signal: Int32) -> Void,
                    pause: @escaping @Sendable (TimeInterval) -> Void,
                    now: @escaping @Sendable () -> UInt64,
                    grace: TimeInterval = AccountLoginLock.stopGrace,
                    confirmLimit: TimeInterval = AccountLoginLock.goneLimit) {
            self.dataFolder = dataFolder
            self.owner = owner
            self.ownGroup = ownGroup
            self.boot = boot
            self.processStart = processStart
            self.groupHasMembers = groupHasMembers
            self.groupMembers = groupMembers
            self.signalGroup = signalGroup
            self.pause = pause
            self.now = now
            self.grace = grace
            self.confirmLimit = confirmLimit
        }

        public static func live(_ env: PDEnvironment) -> Dependencies {
            Dependencies(
                dataFolder: env.appSupport, owner: getuid(), ownGroup: getpgrp(),
                boot: { AccountLoginLock.liveBoot() },
                processStart: { AccountLoginLock.tableStart($0) },
                groupHasMembers: { Subprocess.groupAlive($0) },
                groupMembers: { AccountLoginLock.tableMembers($0) },
                signalGroup: { group, signal in _ = AccountLoginLock.send(signal, to: group) },
                pause: { Thread.sleep(forTimeInterval: max(0, $0)) },
                now: { UInt64(max(0, Date().timeIntervalSince1970) * 1_000_000) })
        }
    }

    // MARK: The lock

    /// One hold of the lock. The lock is free again when this is released, or when nothing refers to it any more.
    public final class Held: @unchecked Sendable {
        /// The open lock file. It closes when a program started from this process is loaded, so no child keeps it.
        let handle: Int32
        /// Which file is locked: device and inode.
        let file: DirIdentity
        // Both are read and changed only under the notes' lock.
        private var why: Purpose
        private var alive = true

        fileprivate init(handle: Int32, file: DirIdentity, purpose: Purpose) {
            self.handle = handle
            self.file = file
            self.why = purpose
        }

        deinit { end() }

        /// What this hold is for.
        public var purpose: Purpose { notes.lock.withLock { why } }

        /// False once the hold has been released.
        public var isHeld: Bool { notes.lock.withLock { alive } }

        /// What this hold is for, or nil once it has been released.
        var livePurpose: Purpose? { notes.lock.withLock { alive ? why : nil } }

        /// Gives the lock up, once. The lock is let go by name and the handle is closed after it: a program being
        /// started at that moment still has a copy of the handle until it is loaded, and closing alone would leave
        /// the lock held for that long.
        public func release() { end() }

        /// Turns a hold taken for the decision into the hold of the attempt, without letting go in between.
        /// False, with nothing changed, for any other hold.
        public func turnIntoAttempt() -> Bool {
            notes.lock.withLock {
                guard alive, why == .decision else { return false }
                why = .attempt
                notes.held[file] = .attempt
                return true
            }
        }

        private func end() {
            notes.lock.withLock {
                guard alive else { return }
                alive = false
                notes.held[file] = nil
                AccountLoginLock.letGo(handle)
            }
        }
    }

    /// Which lock files this process holds, and what for. A second open of a locked file is refused by the
    /// system whoever holds it, so this is how a hold by this process is told from a hold by another copy.
    private final class Notes: @unchecked Sendable {
        let lock = NSLock()
        var held: [DirIdentity: Purpose] = [:]
    }

    private static let notes = Notes()

    /// What a take by the app gave.
    public enum Outcome: Sendable {
        case taken(Held)
        /// This process already holds the lock, for this purpose.
        case heldHere(Purpose)
        /// Another copy of Ornetic, or a Terminal login's check, holds the lock.
        case anotherCopy
        /// What an earlier login left running could not be confirmed stopped. The record stays.
        case leftoverProcess
        /// The record cannot be trusted and may describe something still running. It stays.
        case damagedRecord
        /// Any other error. The lock is not held.
        case failed

        public var held: Held? { if case .taken(let held) = self { held } else { nil } }
    }

    /// What a take by a Terminal login's check gave.
    public enum GateOutcome: Sendable {
        case taken(Held)
        /// Someone holds the lock, or something stands under the record's name.
        case busy
        case failed

        public var held: Held? { if case .taken(let held) = self { held } else { nil } }
    }

    /// Takes the lock for the app, without waiting. A record left by a copy that crashed is dealt with before
    /// the answer; when that ends badly the lock is given up again.
    public static func take(for purpose: Purpose, _ deps: Dependencies) -> Outcome {
        guard purpose != .gate else { return .failed }
        switch acquire(purpose, deps) {
        case .failed: return .failed
        case .busy(let here):
            if let here { return .heldHere(here) }
            return .anotherCopy
        case .held(let held):
            let end: Outcome
            switch recover(deps) {
            case .clean: return .taken(held)
            case .leftover: end = .leftoverProcess
            case .damaged: end = .damagedRecord
            case .failed: end = .failed
            }
            held.release()
            return end
        }
    }

    /// Takes the lock for a Terminal login's check, without waiting. It signals nothing and changes nothing,
    /// except that an empty lock file is made when there is none. Anything at all under the record's name,
    /// even a damaged file or a link, means a login may be running.
    public static func takeForGate(_ deps: Dependencies) -> GateOutcome {
        switch acquire(.gate, deps) {
        case .failed: return .failed
        case .busy: return .busy
        case .held(let held):
            switch AccountLoginProbe.seen(recordPath(deps), follow: false) {
            case .missing: return .taken(held)
            case .found:
                held.release()
                return .busy
            case .failed:
                held.release()
                return .failed
            }
        }
    }

    private enum Acquired {
        case held(Held)
        /// The file is locked already: by this process for the given purpose, or by someone else.
        case busy(Purpose?)
        case failed
    }

    /// Lets the lock on this handle go, then closes it. Closing alone frees the lock only once every copy of the
    /// handle is closed, and a program being started from this process has a copy until it is loaded. Letting go
    /// by name frees it at once, and does nothing when this handle holds no lock.
    fileprivate static func letGo(_ handle: Int32) {
        _ = flock(handle, LOCK_UN)
        close(handle)
    }

    /// Opens and locks the lock file. Any error at any step gives `failed`, with the handle closed.
    private static func acquire(_ purpose: Purpose, _ deps: Dependencies) -> Acquired {
        let path = lockPath(deps)
        notes.lock.lock()
        defer { notes.lock.unlock() }
        // A link in the last part of the path is not followed, and a new file is for its owner alone.
        let handle = path.withCString { open($0, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600) }
        guard handle >= 0 else { return .failed }
        var keep = false
        defer { if !keep { letGo(handle) } }
        var st = stat()
        guard fstat(handle, &st) == 0, AccountLoginProbe.kind(st) == S_IFREG, st.st_uid == deps.owner,
              st.st_nlink == 1
        else { return .failed }
        let file = AccountLoginProbe.identity(st)
        if flock(handle, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { return .failed }
            return .busy(notes.held[file])
        }
        deps.afterLocking()
        // The name must still lead to the file that was locked, or the lock guards nothing.
        guard case .found(let now) = AccountLoginProbe.seen(path, follow: false),
              AccountLoginProbe.kind(now) == S_IFREG, AccountLoginProbe.identity(now) == file
        else { return .failed }
        keep = true
        notes.held[file] = purpose
        return .held(Held(handle: handle, file: file, purpose: purpose))
    }

    /// Whether this hold is alive, is the app's, and is on the lock file of this data folder.
    private static func owns(_ held: Held, _ deps: Dependencies) -> Bool {
        guard let purpose = held.livePurpose, purpose != .gate,
              case .found(let st) = AccountLoginProbe.seen(lockPath(deps), follow: false)
        else { return false }
        return AccountLoginProbe.identity(st) == held.file
    }

    private static func lockPath(_ deps: Dependencies) -> String {
        deps.dataFolder.appendingPathComponent(lockName, isDirectory: false).path
    }

    private static func recordPath(_ deps: Dependencies) -> String {
        deps.dataFolder.appendingPathComponent(recordName, isDirectory: false).path
    }

    // MARK: The attempt record

    /// What a login inside Ornetic started. It holds these six values and nothing else: no link and no code.
    public struct Record: Codable, Equatable, Sendable {
        public var tool: Identity.Tool
        /// The command-line tool's process id.
        public var pid: Int32
        /// When that process started (microseconds since 1970).
        public var startTime: UInt64
        /// Its process group.
        public var group: Int32
        /// The mark of the run of the Mac the record was made in.
        public var bootTime: UInt64
        /// When the record was made (microseconds since 1970).
        public var created: UInt64

        public init(tool: Identity.Tool, pid: Int32, startTime: UInt64, group: Int32, bootTime: UInt64,
                    created: UInt64) {
            self.tool = tool
            self.pid = pid
            self.startTime = startTime
            self.group = group
            self.bootTime = bootTime
            self.created = created
        }
    }

    /// What stands under the record's name.
    public enum RecordState: Equatable, Sendable {
        case absent
        case record(Record)
        /// Something is there that is not a record Ornetic saved, or it cannot be looked at.
        case unreadable
    }

    /// The record for a tool that was just started, or nil when its start time or the Mac's cannot be read.
    public static func record(tool: Identity.Tool, pid: pid_t, group: pid_t, _ deps: Dependencies) -> Record? {
        guard case .at(let start) = deps.processStart(pid), let boot = deps.boot() else { return nil }
        let made = Record(tool: tool, pid: pid, startTime: start, group: group, bootTime: boot.mark,
                          created: deps.now())
        return sound(made) ? made : nil
    }

    /// Saves the record in one step: a new file beside it, for its owner alone, is filled, checked and then
    /// given the record's name. Only a holder of the lock may save. On any failure nothing new is left behind.
    public static func save(_ record: Record, holding held: Held, _ deps: Dependencies) -> Bool {
        guard sound(record), record.group != deps.ownGroup, owns(held, deps), let data = encoded(record)
        else { return false }
        let path = recordPath(deps)
        let name = ".\(recordName).pd-tmp-\(UUID().uuidString.prefix(8).lowercased())"
        let temp = deps.dataFolder.appendingPathComponent(name, isDirectory: false).path
        let handle = temp.withCString { open($0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard handle >= 0 else { return false }
        defer { close(handle) }
        guard fill(handle, at: temp, with: data, deps), rename(temp, path) == 0 else {
            _ = unlink(temp)
            return false
        }
        // The record's name must now lead to the file that was just filled.
        var mine = stat()
        guard fstat(handle, &mine) == 0, case .found(let there) = AccountLoginProbe.seen(path, follow: false),
              AccountLoginProbe.identity(there) == AccountLoginProbe.identity(mine)
        else {
            _ = unlink(path)
            return false
        }
        return true
    }

    /// Puts the bytes into the new file and checks, through its handle, that this very file is a plain file of
    /// the owner's, for the owner alone, and holds exactly those bytes.
    private static func fill(_ handle: Int32, at temp: String, with data: Data, _ deps: Dependencies) -> Bool {
        guard fchmod(handle, 0o600) == 0,
              (try? data.write(to: URL(fileURLWithPath: temp, isDirectory: false))) != nil
        else { return false }
        var st = stat()
        guard fsync(handle) == 0, fstat(handle, &st) == 0, AccountLoginProbe.kind(st) == S_IFREG,
              st.st_uid == deps.owner, st.st_nlink == 1, st.st_mode & 0o777 == 0o600,
              st.st_size == off_t(data.count), lseek(handle, 0, SEEK_SET) == 0,
              AccountLoginProbe.bytes(handle, limit: recordLimit) == data
        else { return false }
        return true
    }

    /// Reads the record strictly. A link is not followed; the file must be a plain file of the owner's, short
    /// enough, and exactly what `save` would have made of its values.
    public static func readRecord(_ deps: Dependencies) -> RecordState {
        switch entry(deps) {
        case .absent: .absent
        case .record(let record): .record(record)
        case .unreadable, .failed: .unreadable
        }
    }

    /// Deletes the record, and only the record. Only a holder of the lock may. True when no record is left.
    public static func removeRecord(holding held: Held, _ deps: Dependencies) -> Bool {
        guard owns(held, deps) else { return false }
        return unlink(recordPath(deps)) == 0 || errno == ENOENT
    }

    private enum Entry {
        case absent
        case record(Record)
        case unreadable
        /// Even asking about the name failed.
        case failed
    }

    private static func entry(_ deps: Dependencies) -> Entry {
        let path = recordPath(deps)
        switch AccountLoginProbe.seen(path, follow: false) {
        case .missing: return .absent
        case .failed: return .failed
        case .found(let st):
            guard AccountLoginProbe.kind(st) == S_IFREG else { return .unreadable }
            let handle = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
            guard handle >= 0 else { return .unreadable }
            defer { close(handle) }
            var now = stat()
            guard fstat(handle, &now) == 0, AccountLoginProbe.kind(now) == S_IFREG, now.st_uid == deps.owner,
                  now.st_size >= 0, now.st_size <= off_t(recordLimit),
                  let data = AccountLoginProbe.bytes(handle, limit: recordLimit),
                  let record = try? JSONDecoder().decode(Record.self, from: data),
                  sound(record), encoded(record) == data
            else { return .unreadable }
            return .record(record)
        }
    }

    /// The one form a record has on disk. A file that differs from it by a single byte is not a record.
    private static func encoded(_ record: Record) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(record)
    }

    /// Whether Ornetic could have saved this. It starts a tool of Claude Code or Codex as the first process of
    /// a group of its own, so the group's id is the tool's process id. An id of 1 or less, a group that is not
    /// the process id, or a time of zero, was never saved by it.
    private static func sound(_ record: Record) -> Bool {
        [.claude, .codex].contains(record.tool) && record.pid > 1 && record.group == record.pid && record.startTime > 0
            && record.bootTime > 0
    }

    // MARK: A record left by a copy that crashed

    private enum Recovery { case clean, leftover, damaged, failed }

    /// Deals with a record that is still there when the app takes the lock. The rules run in this order, and
    /// the first that fits decides.
    private static func recover(_ deps: Dependencies) -> Recovery {
        switch entry(deps) {
        case .absent: return .clean
        case .failed: return .failed
        case .unreadable: return unreadable(deps)
        case .record(let record):
            guard let boot = deps.boot() else { return .failed }
            // 1. Made in another run of the Mac: every process it names is gone.
            if record.bootTime != boot.mark { return drop(deps) }
            // 2. The group has no member left.
            if !deps.groupHasMembers(record.group) { return drop(deps) }
            switch deps.processStart(record.pid) {
            case .unknown:
                return .failed
            case .at(let start) where start == record.startTime:
                // 3. The tool Ornetic started is still running. Its group is stopped.
                return stopped(record.group, deps)
            case .at:
                // 4. The id belongs to a new process, which the system allows only after the old group has
                // ended. Whatever has that group id now is not Ornetic's, so nothing is signalled.
                return drop(deps)
            case .noProcess:
                // 5. The tool is gone and a group with its id still has members. They are stopped only when
                // every one of them is what a tool that ended leaves behind.
                return leftBehind(record.group, deps)
            }
        }
    }

    /// Stops what a tool that has ended left in its group, after looking at every member of that group.
    ///
    /// When a process ends, the system hands its children to the Mac's first process. So everything a tool
    /// leaves behind has that first process as its parent, or another member of the group. A member with any
    /// other parent was started by something that is still running, a shell for one, which can only be a group
    /// that took the id after the tool's own group had ended. Such a group is not Ornetic's: nothing is
    /// signalled, and the record stays.
    ///
    /// When the members cannot be listed, nothing is signalled either and the record stays. A list with no
    /// member means the group ended between the two looks, and the record is deleted.
    private static func leftBehind(_ group: pid_t, _ deps: Dependencies) -> Recovery {
        guard let members = deps.groupMembers(group) else { return .failed }
        if members.isEmpty { return drop(deps) }
        let inside = Set(members.map(\.pid))
        guard members.allSatisfy({ $0.parent == 1 || inside.contains($0.parent) }) else { return .leftover }
        return stopped(group, deps)
    }

    /// 6. A record that cannot be read is deleted only when it was last written before this Mac started.
    /// Written since, it may describe something still running, so it stays until the Mac is restarted.
    private static func unreadable(_ deps: Dependencies) -> Recovery {
        guard let boot = deps.boot() else { return .failed }
        switch AccountLoginProbe.seen(recordPath(deps), follow: false) {
        case .missing: return .clean
        case .failed: return .failed
        case .found(let st):
            let seconds = Int64(st.st_mtimespec.tv_sec), nanos = Int64(st.st_mtimespec.tv_nsec)
            // A time that makes no sense is not a time before the Mac started.
            guard seconds >= 0, seconds < 1 << 40, nanos >= 0, nanos < 1_000_000_000 else { return .damaged }
            let written = UInt64(seconds) * 1_000_000 + UInt64(nanos) / 1000
            return written < boot.earliest ? drop(deps) : .damaged
        }
    }

    /// Stops a group and, once it is confirmed gone, deletes the record.
    private static func stopped(_ group: pid_t, _ deps: Dependencies) -> Recovery {
        switch stop(group, deps) {
        case .gone: drop(deps)
        case .remains: .leftover
        case .refused: .damaged
        }
    }

    private static func drop(_ deps: Dependencies) -> Recovery {
        unlink(recordPath(deps)) == 0 || errno == ENOENT ? .clean : .failed
    }

    private enum Stop { case gone, remains, refused }

    /// Asks a group to stop, kills it when it is still there after the grace, and says whether it has gone.
    /// A group id of 1 or less, or the caller's own group, is never signalled.
    private static func stop(_ group: pid_t, _ deps: Dependencies) -> Stop {
        guard group > 1, group != deps.ownGroup else { return .refused }
        deps.signalGroup(group, SIGTERM)
        if emptied(group, within: deps.grace, deps) { return .gone }
        deps.signalGroup(group, SIGKILL)
        return emptied(group, within: deps.confirmLimit, deps) ? .gone : .remains
    }

    /// Looks at a group until it has no member or the time is up. The time is counted in pauses, so it is
    /// never cut short by a change of the clock.
    private static func emptied(_ group: pid_t, within seconds: TimeInterval, _ deps: Dependencies) -> Bool {
        let limit = seconds.isFinite && seconds > 0 ? Int(min(seconds, 3600) * 1000) : 0
        var waited = 0
        while true {
            if !deps.groupHasMembers(group) { return true }
            if waited >= limit { return false }
            let next = min(lookEvery, limit - waited)
            deps.pause(TimeInterval(next) / 1000)
            waited += next
        }
    }

    // MARK: The live machine

    /// Sends a stopping signal to a process group. Whatever it is asked, it refuses a group id of 1 or less,
    /// which would reach every process of the user, the caller's own group, and any other signal.
    @discardableResult
    static func send(_ signal: Int32, to group: pid_t, ownGroup: pid_t = getpgrp(),
                     with deliver: (pid_t, Int32) -> Int32 = { killpg($0, $1) }) -> Bool {
        guard group > 1, group != ownGroup, signal == SIGTERM || signal == SIGKILL else { return false }
        return deliver(group, signal) == 0
    }

    /// When a process started, from the system's process table. The table answers for every process, also
    /// those of other users, and a start time in it never moves when the clock is set.
    static func tableStart(_ pid: pid_t) -> ProcessStart {
        guard pid > 0 else { return .unknown }
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0 else { return .unknown }
        if size == 0 { return .noProcess }
        guard size == MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid else { return .unknown }
        let at = info.kp_proc.p_un.__p_starttime
        guard at.tv_sec > 0, at.tv_usec >= 0, at.tv_usec < 1_000_000 else { return .unknown }
        return .at(UInt64(at.tv_sec) * 1_000_000 + UInt64(at.tv_usec))
    }

    /// How many times the list of a group's members is read again when it grew while it was being read.
    private static let listTries = 4

    /// Every process of a group with its parent, from the system's process table, or nil when the table could
    /// not be read. The table answers for the processes of every user. A group without members gives an empty
    /// list.
    static func tableMembers(_ group: pid_t) -> [Member]? {
        guard group > 1 else { return nil }
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PGRP, group]
        let row = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<listTries {
            // The system first says how much room the list needs, then fills that room.
            var needed = 0
            guard sysctl(&name, UInt32(name.count), nil, &needed, nil, 0) == 0, needed >= 0 else { return nil }
            var rows = [kinfo_proc](repeating: kinfo_proc(), count: needed / row + 8)
            let room = rows.count * row
            var filled = room
            var why: Int32 = 0
            let answer = rows.withUnsafeMutableBytes { bytes -> Int32 in
                let answer = sysctl(&name, UInt32(name.count), bytes.baseAddress, &filled, nil, 0)
                why = errno
                return answer
            }
            if answer != 0 {
                // The group grew past the room in between: the list is read again. Any other error ends it.
                guard why == ENOMEM else { return nil }
                continue
            }
            guard filled >= 0, filled <= room, filled % row == 0 else { return nil }
            let found = rows.prefix(filled / row)
            // A row of another group, or without a process id, means the answer is not the list asked for.
            guard found.allSatisfy({ $0.kp_eproc.e_pgid == group && $0.kp_proc.p_pid > 0 }) else { return nil }
            return found.map { Member(pid: $0.kp_proc.p_pid, parent: $0.kp_eproc.e_ppid) }
        }
        return nil
    }

    /// The start time the system itself reports. It moves with every setting of the clock, so it cannot tell
    /// one run of the Mac from another; it only bounds the times of files written since the Mac started.
    static func kernelBootTime() -> UInt64? {
        var name: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        var at = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctl(&name, UInt32(name.count), &at, &size, nil, 0) == 0, size == MemoryLayout<timeval>.stride,
              at.tv_sec > 0, at.tv_usec >= 0, at.tv_usec < 1_000_000
        else { return nil }
        return UInt64(at.tv_sec) * 1_000_000 + UInt64(at.tv_usec)
    }

    /// The mark is the start time of the first process, which the system sets once and never changes. The
    /// earliest time is the lower of the mark and the system's own start time: after the clock was set
    /// forward the mark is the lower one, after it was set back the system's is.
    static func liveBoot() -> Boot? {
        guard case .at(let mark) = tableStart(1), let kernel = kernelBootTime() else { return nil }
        return Boot(mark: mark, earliest: min(mark, kernel))
    }
}
