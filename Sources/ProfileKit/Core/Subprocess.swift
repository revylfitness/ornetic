import Darwin
import Foundation

public struct ProcessResult: Sendable, Equatable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public init(status: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
        self.status = status; self.stdout = stdout; self.stderr = stderr; self.timedOut = timedOut
    }
    public var ok: Bool { status == 0 && !timedOut }
}

/// Runs a child process in its own process group with an explicit environment,
/// stdin from /dev/null, captured output and a timeout that kills the whole group.
public enum Subprocess {
    public static func run(
        _ executable: String,
        _ args: [String],
        environment: [String: String],
        cwd: String? = nil,
        timeout: TimeInterval = 60,
        inheritFD: Int32? = nil,
        onSpawn: ((pid_t) -> Void)? = nil,
        groupGrace: TimeInterval? = nil,
        outputLimit: Int? = nil
    ) throws -> ProcessResult {
        var outPipe: [Int32] = [0, 0], errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else { throw PDError.io("pipe() failed") }

        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fa, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&fa, errPipe[1], 2)
        posix_spawn_file_actions_addclose(&fa, outPipe[0])
        posix_spawn_file_actions_addclose(&fa, errPipe[0])
        // The one extra file a child may get, always as fd 3 (plugin commands get the app lock this way).
        // With CLOEXEC_DEFAULT a dup2 onto itself would still be closed, so fd 3 is inherited explicitly.
        if let fd = inheritFD {
            if fd == 3 { posix_spawn_file_actions_addinherit_np(&fa, 3) } else { posix_spawn_file_actions_adddup2(&fa, fd, 3) }
        }
        if let cwd { posix_spawn_file_actions_addchdir_np(&fa, cwd) }

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Its own process group (so a timeout stops everything it started), no inherited files, and every
        // signal back to normal: anything the app ignores (SIGPIPE, say) would otherwise stay ignored in the child.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals); sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        let argv = ([executable] + args).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &fa, &attr, argv, envp)
        close(outPipe[1]); close(errPipe[1])
        guard rc == 0 else {
            close(outPipe[0]); close(errPipe[0])
            throw PDError.io("Couldn't start \(executable): \(String(cString: strerror(rc)))")
        }
        onSpawn?(pid)

        let outBox = DataBox(), errBox = DataBox()
        let group = DispatchGroup()
        for (fd, box) in [(outPipe[0], outBox), (errPipe[0], errBox)] {
            group.enter()
            // A thread of its own: under load a pool thread can come too late, and the output would be lost at the
            // 5-second wait below.
            Thread {
                let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                if let outputLimit {
                    // Drain excess bytes without retaining them. An extra byte tells the caller to reject the result.
                    while let chunk = try? h.read(upToCount: 65536), !chunk.isEmpty {
                        let room = max(0, outputLimit + 1 - box.data.count)
                        if room > 0 { box.data.append(chunk.prefix(room)) }
                    }
                } else { box.data = (try? h.readToEnd()) ?? Data() }
                group.leave()
            }.start()
        }

        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0
        var timedOut = false
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { break }
            if r < 0 && errno != EINTR { break }
            if Date() > deadline {
                timedOut = true
                killpg(pid, SIGTERM)
                let killAt = Date().addingTimeInterval(2)
                while waitpid(pid, &status, WNOHANG) == 0 {
                    if Date() > killAt { killpg(pid, SIGKILL); waitpid(pid, &status, 0); break }
                    usleep(20_000)
                }
                break
            }
            usleep(10_000)
        }
        if !timedOut, let grace = groupGrace {
            // The child is reaped; give anything it left in its group (git helpers, say) time to finish,
            // then stop it, so nothing from this run is still writing when the caller moves on.
            Self.waitForEmptyGroup(pid, upTo: grace)
            if Self.groupAlive(pid) {
                killpg(pid, SIGTERM)
                Self.waitForEmptyGroup(pid, upTo: 2)
            }
        }
        // Kill stragglers in the group so pipes close.
        killpg(pid, SIGKILL)
        if groupGrace != nil { Self.waitForEmptyGroup(pid, upTo: 2) }
        _ = group.wait(timeout: .now() + 5)

        let exit: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return ProcessResult(
            status: timedOut ? -1 : exit,
            stdout: String(decoding: outBox.data, as: UTF8.self),
            stderr: String(decoding: errBox.data, as: UTF8.self),
            timedOut: timedOut
        )
    }
}

public extension Subprocess {
    /// Whether any process is left in process group `pgid`. Signal 0 delivers nothing; `ESRCH` means the group is empty.
    static func groupAlive(_ pgid: pid_t) -> Bool {
        guard pgid > 1 else { return false }
        return kill(-pgid, 0) == 0 || errno == EPERM
    }

    static func waitForEmptyGroup(_ pgid: pid_t, upTo seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while groupAlive(pgid), Date() < until { usleep(20_000) }
    }

    /// When the live process `pid` started (microseconds since 1970), or nil when there's none.
    static func startTime(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec)
    }
}

/// How a quiet run ended.
public struct StatusResult: Sendable, Equatable {
    public enum End: Sendable, Equatable { case exited(Int32), signaled(Int32), timedOut, couldNotStart }
    public var end: End
    public init(_ end: End) { self.end = end }
    public var ok: Bool { end == .exited(0) }
}

public extension Subprocess {
    /// Runs a child with stdin, stdout and stderr all on /dev/null and returns only how it ended.
    /// Nothing the child prints is ever read, so it can't end up in memory, logs or errors.
    static func runStatusOnly(
        _ executable: String,
        _ args: [String],
        environment: [String: String],
        cwd: String? = nil,
        timeout: TimeInterval = 30
    ) -> StatusResult {
        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        if let cwd { posix_spawn_file_actions_addchdir_np(&fa, cwd) }

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Its own process group (so a timeout stops everything it started), no inherited files, and every
        // signal back to normal: anything the app ignores (SIGPIPE, say) would otherwise stay ignored in the child.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals); sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        let argv = ([executable] + args).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &fa, &attr, argv, envp) == 0 else { return StatusResult(.couldNotStart) }

        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0
        var timedOut = false
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { break }
            if r < 0 && errno != EINTR { break }
            if Date() > deadline {
                timedOut = true
                killpg(pid, SIGTERM)
                let killAt = Date().addingTimeInterval(2)
                while waitpid(pid, &status, WNOHANG) == 0 {
                    if Date() > killAt { killpg(pid, SIGKILL); waitpid(pid, &status, 0); break }
                    usleep(20_000)
                }
                break
            }
            usleep(10_000)
        }
        killpg(pid, SIGKILL)
        if timedOut { return StatusResult(.timedOut) }
        if (status & 0x7f) != 0 { return StatusResult(.signaled(status & 0x7f)) }
        return StatusResult(.exited((status >> 8) & 0xff))
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

// MARK: - A child that starts paused and is read piece by piece

/// What one of a streamed child's two outputs is connected to. Its input is always the null device.
public enum StreamedOutput: Sendable {
    /// The null device: whatever the child sends there is dropped by the system.
    case nullDevice
    /// A pipe. Each piece read from it is handed over as its own `Data`, in order, from a background thread.
    /// None is handed over once the child's end was reported or a stop of the child has returned.
    case pieces(@Sendable (Data) -> Void)
    /// A pipe that is read, so the child never blocks on it, and whose bytes are dropped unseen.
    case discarded
}

/// The times and the piece size a streamed child is run with.
public struct StreamTiming: Sendable, Equatable {
    /// How long a group has to end after the gentle signal before the hard one follows.
    public static let stopGrace: TimeInterval = 2
    /// How long the group is looked for, once the child was collected, before "gone" is given up.
    public static let goneLimit: TimeInterval = 1
    /// How long the pipes are still read after the child has ended.
    public static let drainLimit: TimeInterval = 1
    /// The most bytes one read takes, and so the longest piece. A larger value is cut down to this.
    public static let pieceSize = 4096

    public var grace: TimeInterval
    public var confirm: TimeInterval
    public var drain: TimeInterval
    public var pieceSize: Int

    public init(grace: TimeInterval = StreamTiming.stopGrace, confirm: TimeInterval = StreamTiming.goneLimit,
                drain: TimeInterval = StreamTiming.drainLimit, pieceSize: Int = StreamTiming.pieceSize) {
        self.grace = max(0, grace)
        self.confirm = max(0, confirm)
        self.drain = max(0, drain)
        self.pieceSize = min(max(1, pieceSize), StreamTiming.pieceSize)
    }
}

/// Why a streamed child could not be started. Nothing is left running and nothing is left open.
public enum StreamFailure: Error, Sendable, Equatable {
    /// The program's path or the working folder is not absolute, a text holds a zero byte, or an environment
    /// entry has no name.
    case badInput
    /// A step before the start failed; the number is the system's error.
    case setup(Int32)
    /// The system could not start the program; the number is its error.
    case start(Int32)
    /// The child did not come up as the leader of a group of its own. It was killed and collected.
    case wrongGroup
}

/// How a streamed child ended. It is reported once.
public struct StreamedEnd: Sendable, Equatable {
    public enum How: Sendable, Equatable {
        case exited(Int32)
        case signaled(Int32)
        /// The wait was lost: something else collected the child. How it ended is not known, and from that
        /// moment no signal is sent any more.
        case lost
    }

    public let how: How
    /// True only when the child was collected here and its group was then seen to be empty.
    public let groupGone: Bool

    public init(how: How, groupGone: Bool) {
        self.how = how
        self.groupGone = groupGone
    }

    /// What a stop may answer: the child was collected here and its whole group is gone.
    public var confirmed: Bool { how != .lost && groupGone }
}

/// The places a test may step in: the call that signals a group, two points of the wait, and one of the reading.
struct StreamSeams: Sendable {
    /// Sends one signal to one group and gives the system's answer. Signal 0 only asks whether a member that
    /// can be signalled is there.
    var signal: @Sendable (_ group: pid_t, _ signal: Int32) -> Int32 = { killpg($0, $1) }
    /// Runs on the waiting thread before it waits for the child for the first time.
    var beforeWaiting: (@Sendable () -> Void)? = nil
    /// Runs on the waiting thread after the cleanup, just before the child is collected.
    var beforeCollecting: (@Sendable () -> Void)? = nil
    /// Runs on a reading thread that has read a piece for a receiver, before it looks whether the piece may
    /// still be handed over.
    var beforeHanding: (@Sendable () -> Void)? = nil
}

/// A child started by `Subprocess.stream`. It is paused until `resume()`, and `stop()` ends its whole group.
/// Whoever starts one must resume it or stop it; a child that is only dropped stays paused.
public final class StreamedChild: @unchecked Sendable {   // every `var` is read and written only while holding `state`
    public let pid: pid_t
    /// The child leads a group of its own, so its group's id is its process id.
    public let group: pid_t

    private let timing: StreamTiming
    private let seams: StreamSeams
    private let ended: @Sendable (StreamedEnd) -> Void
    private let state = NSCondition()
    private var resumed = false
    private var stopAsked = false
    /// When the gentle signal went out, on the clock that does not jump.
    private var gentleAt: TimeInterval?
    private var hardSent = false
    /// False from the moment the child is about to be collected, or the wait was lost: the group's id may then
    /// belong to something else.
    private var maySignal = true
    /// How many signals went out from here. The waiting thread reads it to learn that one went out while it
    /// was looking at the child.
    private var signalsSent = 0
    private var readersLeft: Int
    private var drainUntil: TimeInterval?
    private var end: StreamedEnd?
    /// True once no piece may be handed to a receiver any more: from just before the end is reported, and from
    /// just before a `stop()` returns. What is read after that is dropped.
    private var cut = false
    /// The reading threads that are inside a receiver right now, each with one piece.
    private var handing: [pthread_t] = []

    /// What the system says of a child that has ended: it exited, a signal killed it, or it left a core file.
    private static let endings: Set<Int32> = [CLD_EXITED, CLD_KILLED, CLD_DUMPED]
    /// How long the waiting thread sleeps over a child that is stopped but has not ended, unless a signal
    /// going out from here wakes it sooner.
    private static let stoppedTick: TimeInterval = 0.1
    /// How often a wait looks again at something that gives no sign of its own.
    private static let tick: TimeInterval = 0.02
    /// The longest a reader sits in one wait for bytes before it looks at the drain time again.
    private static let readTick: TimeInterval = 0.1
    /// What `stop()` allows on top of the cleanup's own limits before it answers "not confirmed".
    private static let stopSlack: TimeInterval = 1

    fileprivate init(pid: pid_t, timing: StreamTiming, seams: StreamSeams, readers: Int,
                     ended: @escaping @Sendable (StreamedEnd) -> Void) {
        self.pid = pid
        self.group = pid
        self.timing = timing
        self.seams = seams
        self.readersLeft = readers
        self.ended = ended
    }

    /// Lets the paused child run. True when the signal to go on was delivered, now or by an earlier call.
    /// False, with nothing sent, once a stop was asked for or the child has ended.
    public func resume() -> Bool {
        state.lock()
        defer { state.unlock() }
        guard !stopAsked, end == nil else { return false }
        if resumed { return true }
        guard sendLocked(SIGCONT) else { return false }
        resumed = true
        return true
    }

    /// Ends the child's whole group and waits for that: the gentle signal, the grace, the hard signal, the
    /// collecting, and the check that the group is gone. A child that was never resumed cannot act on a gentle
    /// signal, so it gets the hard one at once. True only when the child was collected here and its group was
    /// seen empty. Safe to call again and after the child ended by itself: the answer is then the same.
    ///
    /// Whatever it answers, no piece of the child's output is handed over once it has returned: what is read
    /// later is dropped, and a piece that a receiver is being handed at that moment is waited for. A receiver
    /// may call it from inside its own delivery; that one call waits for no delivery, its own included.
    public func stop() -> Bool {
        state.lock()
        defer { state.unlock() }
        if end == nil {
            stopAsked = true
            if resumed {
                gentleLocked()
                waitLocked(until: (gentleAt ?? Self.now()) + timing.grace) { end != nil }
            }
            if end == nil { hardLocked() }
            waitLocked(until: Self.now() + 2 * timing.confirm + timing.drain + Self.stopSlack) { end != nil }
        }
        cutLocked()
        return end?.confirmed ?? false
    }

    // MARK: The waiting thread

    /// Waits for the child without collecting it, so its process id and its group's id stay taken; cleans up
    /// what is left of the group and of the pipes; only then collects the child and checks that the group is gone.
    fileprivate func watch() {
        seams.beforeWaiting?()
        guard sawTheEnd() else { return finishLost() }
        stopOtherMembers()
        drain()
        seams.beforeCollecting?()
        guard let status = collect() else { return finishLost() }
        let gone = seenEmpty()
        let signal = status & 0x7f
        finish(StreamedEnd(how: signal == 0 ? .exited((status >> 8) & 0xff) : .signaled(signal), groupGone: gone))
    }

    /// True once the child has ended and is still there to be collected. False when the wait fails for any
    /// reason but an interruption: then something else has collected the child.
    ///
    /// The system answers this wait for a child that is only stopped as well: one still paused from its start,
    /// or one a signal stopped later. That is no end. The thread then sleeps a little, or until a signal goes
    /// out from here, and waits again.
    private func sawTheEnd() -> Bool {
        while true {
            state.lock()
            let sentBefore = signalsSent
            state.unlock()
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0 {
                if errno == EINTR { continue }
                return false
            }
            if info.si_pid == pid, Self.endings.contains(info.si_code) { return true }
            state.lock()
            if signalsSent == sentBefore {
                _ = state.wait(until: Date().addingTimeInterval(Self.stoppedTick))
            }
            state.unlock()
        }
    }

    /// Whatever else is still in the group is stopped the way `stop()` does it: the gentle signal, the grace
    /// counted from that signal, then the hard one.
    private func stopOtherMembers() {
        state.lock()
        defer { state.unlock() }
        guard membersLocked() else { return }
        if !hardSent {
            gentleLocked()
            waitLocked(until: (gentleAt ?? Self.now()) + timing.grace) { !membersLocked() }
        }
        guard membersLocked() else { return }
        hardLocked()
        waitLocked(until: Self.now() + timing.confirm) { !membersLocked() }
    }

    /// Gives the readers the drain time to reach the end of their pipes, and waits for them to close them.
    private func drain() {
        state.lock()
        defer { state.unlock() }
        let limit = Self.now() + timing.drain
        drainUntil = limit
        waitLocked(until: limit + 2 * Self.readTick) { readersLeft == 0 }
    }

    /// Collects the child and gives its raw status, or nil when something else collected it first. No signal
    /// is sent from just before this on: once the child is collected its ids are free to be used again.
    private func collect() -> Int32? {
        state.lock()
        maySignal = false
        state.unlock()
        var status: Int32 = 0
        while true {
            let got = waitpid(pid, &status, 0)
            if got == pid { return status }
            if got == -1 && errno == EINTR { continue }
            return nil
        }
    }

    /// Whether the group is seen empty within the time allowed for that.
    private func seenEmpty() -> Bool {
        let limit = Self.now() + timing.confirm
        while Subprocess.groupAlive(group) {
            if Self.now() >= limit { return false }
            usleep(useconds_t(Self.tick * 1_000_000))
        }
        return true
    }

    private func finishLost() {
        state.lock()
        maySignal = false
        state.unlock()
        drain()
        finish(StreamedEnd(how: .lost, groupGone: false))
    }

    /// Reports the end. Pieces are cut off first, so the end is the last thing a caller hears of the child.
    private func finish(_ result: StreamedEnd) {
        state.lock()
        maySignal = false
        end = result
        state.broadcast()
        cutLocked()
        state.unlock()
        ended(result)
    }

    /// Cuts the pieces off: none is handed over from here on, and one that a receiver is being handed right
    /// now is waited for. Needs `state` held, and lets go of it only while it waits. A thread that is itself
    /// inside a receiver, because that receiver stops the child, does not wait: it would wait for itself.
    private func cutLocked() {
        cut = true
        let caller = pthread_self()
        guard !handing.contains(where: { pthread_equal($0, caller) != 0 }) else { return }
        while !handing.isEmpty { state.wait() }
    }

    // MARK: The reading threads

    /// Reads one pipe to its end, or until the drain time is over, one piece at a time, then closes it.
    /// Each piece goes to this pipe's own receiver and to nothing else; without a receiver it is dropped,
    /// and so is every piece read after the pieces were cut off. The pipe is read on all the same, so the
    /// child never waits for room in it.
    fileprivate func readPieces(from pipeEnd: Int32, _ deliver: (@Sendable (Data) -> Void)?) {
        defer {
            _ = close(pipeEnd)
            state.lock()
            readersLeft -= 1
            state.broadcast()
            state.unlock()
        }
        let size = min(max(1, timing.pieceSize), StreamTiming.pieceSize)
        var buffer = [UInt8](repeating: 0, count: size)
        while true {
            state.lock()
            let until = drainUntil
            state.unlock()
            var patience = Self.readTick
            if let until {
                let left = until - Self.now()
                if left <= 0 { return }
                patience = min(patience, left)
            }
            var waiting = pollfd(fd: pipeEnd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&waiting, 1, Int32((patience * 1000).rounded(.up)))
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if ready == 0 { continue }
            let (count, failure) = buffer.withUnsafeMutableBytes { bytes -> (Int, Int32) in
                let count = Darwin.read(pipeEnd, bytes.baseAddress, size)
                return (count, errno)
            }
            if count > 0 {
                if let deliver {
                    seams.beforeHanding?()
                    hand(Data(buffer[0..<count]), to: deliver)
                }
            } else if count == 0 || (failure != EINTR && failure != EAGAIN) {
                return
            }
        }
    }

    /// Hands one piece to its receiver, unless the pieces were cut off. Whether they were is looked at while
    /// holding `state`, immediately before the receiver is called, and in the same hold this thread is noted
    /// as being inside a receiver: whoever cuts the pieces off either sees that and waits for the receiver to
    /// return, or has cut them off already and the piece is dropped. The receiver itself runs without `state`
    /// held, so it may call back into the child.
    private func hand(_ piece: Data, to deliver: @Sendable (Data) -> Void) {
        let reader = pthread_self()
        state.lock()
        if cut {
            state.unlock()
            return
        }
        handing.append(reader)
        state.unlock()
        deliver(piece)
        state.lock()
        handing.removeAll { pthread_equal($0, reader) != 0 }
        state.broadcast()
        state.unlock()
    }

    // MARK: Signals. All of these need `state` held.

    /// Sends one signal to the child's own group, and only while that is still known to be safe.
    private func sendLocked(_ signal: Int32) -> Bool {
        guard maySignal, Subprocess.maySignal(group: group, ownGroup: getpgrp()) else { return false }
        let delivered = seams.signal(group, signal) == 0
        if signal != 0 {
            // The waiting thread may be asleep over a stopped child that this signal has just changed.
            signalsSent += 1
            state.broadcast()
        }
        return delivered
    }

    /// The gentle signal, once, and never after the hard one.
    private func gentleLocked() {
        guard gentleAt == nil, !hardSent else { return }
        gentleAt = Self.now()
        _ = sendLocked(SIGTERM)
    }

    /// The hard signal, once.
    private func hardLocked() {
        guard !hardSent else { return }
        hardSent = true
        _ = sendLocked(SIGKILL)
    }

    /// Whether the group holds a member that still runs. A child that has ended but is not yet collected does
    /// not count.
    private func membersLocked() -> Bool { sendLocked(0) }

    /// Waits, holding `state` except while asleep, until `done()` or the time given.
    private func waitLocked(until limit: TimeInterval, _ done: () -> Bool) {
        while !done() {
            let left = limit - Self.now()
            if left <= 0 { return }
            _ = state.wait(until: Date().addingTimeInterval(min(left, Self.tick)))
        }
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}

public extension Subprocess {
    /// Starts the program at `executable` and gives a handle to it while it is still paused.
    ///
    /// The program is started directly: no shell, and no search for it, so its path must be absolute. It gets
    /// exactly the arguments and the environment given (`NAME=value` entries; nothing is inherited), the working
    /// folder given, a process group of its own, no blocked signal, every signal back to what the system does
    /// by itself, and no open file but its own three: the input is the null device, and `output` and `errors`
    /// say what the other two are. The two are never joined: each pipe has its own reader and its own receiver.
    ///
    /// `ended` is called once, from a background thread, after the child's group was cleaned up, the pipes were
    /// read to their end (for at most the drain time) and the child was collected. Nothing here waits for that.
    ///
    /// Once `ended` has been called, or the child's `stop()` has returned, no piece is delivered: what is read
    /// after that is dropped. Both wait for a piece that is being delivered at that very moment, so a receiver
    /// of pieces must not wait for the end, nor for a thread that is stopping the child. It may stop the child
    /// itself.
    static func stream(
        _ executable: String,
        _ arguments: [String],
        environment: [String],
        workingFolder: String,
        output: StreamedOutput,
        errors: StreamedOutput,
        timing: StreamTiming = StreamTiming(),
        ended: @escaping @Sendable (StreamedEnd) -> Void
    ) -> Result<StreamedChild, StreamFailure> {
        stream(executable, arguments, environment: environment, workingFolder: workingFolder, output: output,
               errors: errors, timing: timing, seams: StreamSeams(), ended: ended)
    }
}

extension Subprocess {
    /// The numbers of the child's own three streams.
    private static let childInput: Int32 = 0
    private static let childOutput: Int32 = 1
    private static let childErrors: Int32 = 2
    private static let nullDevice = "/dev/null"

    /// Whether a signal may go to a group at all: never to the system's own groups, never to the caller's.
    static func maySignal(group: pid_t, ownGroup: pid_t) -> Bool {
        group > 1 && group != ownGroup
    }

    /// `stream` with the places a test may step in.
    static func stream(
        _ executable: String,
        _ arguments: [String],
        environment: [String],
        workingFolder: String,
        output: StreamedOutput,
        errors: StreamedOutput,
        timing: StreamTiming,
        seams: StreamSeams,
        ended: @escaping @Sendable (StreamedEnd) -> Void
    ) -> Result<StreamedChild, StreamFailure> {
        let texts = [executable, workingFolder] + arguments + environment
        guard executable.hasPrefix("/"), workingFolder.hasPrefix("/"),
              !texts.contains(where: { $0.utf8.contains(0) }),
              environment.allSatisfy({ ($0.firstIndex(of: "=") ?? $0.startIndex) > $0.startIndex })
        else { return .failure(.badInput) }

        // Every pipe end opened here. The child's ends are closed on the way out whatever happens; this side's
        // ends are closed as well unless the child was started and its readers took them over.
        var childEnds: [Int32] = []
        var readers: [(pipeEnd: Int32, deliver: (@Sendable (Data) -> Void)?)] = []
        var started = false
        defer {
            childEnds.forEach { _ = close($0) }
            if !started { readers.forEach { _ = close($0.pipeEnd) } }
        }

        var actions: posix_spawn_file_actions_t? = nil
        var rc = posix_spawn_file_actions_init(&actions)
        guard rc == 0 else { return .failure(.setup(rc)) }
        defer { posix_spawn_file_actions_destroy(&actions) }

        rc = posix_spawn_file_actions_addopen(&actions, childInput, nullDevice, O_RDONLY, 0)
        guard rc == 0 else { return .failure(.setup(rc)) }
        for (sink, number) in [(output, childOutput), (errors, childErrors)] {
            let deliver: (@Sendable (Data) -> Void)?
            switch sink {
            case .nullDevice:
                rc = posix_spawn_file_actions_addopen(&actions, number, nullDevice, O_WRONLY, 0)
                guard rc == 0 else { return .failure(.setup(rc)) }
                continue
            case .pieces(let receiver): deliver = receiver
            case .discarded: deliver = nil
            }
            // A pipe of its own for this stream, with a reader of its own.
            switch ownPipe() {
            case .failure(let failure): return .failure(failure)
            case .success(let ends):
                readers.append((ends.reading, deliver))
                childEnds.append(ends.writing)
                rc = posix_spawn_file_actions_adddup2(&actions, ends.writing, number)
                guard rc == 0 else { return .failure(.setup(rc)) }
            }
        }
        rc = posix_spawn_file_actions_addchdir_np(&actions, workingFolder)
        guard rc == 0 else { return .failure(.setup(rc)) }

        var attributes: posix_spawnattr_t? = nil
        rc = posix_spawnattr_init(&attributes)
        guard rc == 0 else { return .failure(.setup(rc)) }
        defer { posix_spawnattr_destroy(&attributes) }
        // A group of its own; paused until told to go on; no open file but the three named above; no signal
        // blocked, and every signal back to what the system does by itself.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        var allSignals = sigset_t(), noSignals = sigset_t()
        guard sigfillset(&allSignals) == 0, sigemptyset(&noSignals) == 0 else { return .failure(.setup(errno)) }
        rc = posix_spawnattr_setflags(&attributes, Int16(flags))
        if rc == 0 { rc = posix_spawnattr_setpgroup(&attributes, 0) }
        if rc == 0 { rc = posix_spawnattr_setsigdefault(&attributes, &allSignals) }
        if rc == 0 { rc = posix_spawnattr_setsigmask(&attributes, &noSignals) }
        guard rc == 0 else { return .failure(.setup(rc)) }

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard !argv.dropLast().contains(where: { $0 == nil }), !envp.dropLast().contains(where: { $0 == nil })
        else { return .failure(.setup(ENOMEM)) }

        var pid: pid_t = 0
        rc = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        guard rc == 0 else { return .failure(.start(rc)) }
        // A child exists from here on, paused. It must lead a group of its own that is not this process's group;
        // a child that does not is ended by its process id, which is still its own until it is collected.
        guard pid > 1, getpgid(pid) == pid, pid != getpgrp() else {
            if pid > 1 {
                _ = kill(pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            }
            return .failure(.wrongGroup)
        }

        started = true
        let child = StreamedChild(pid: pid, timing: timing, seams: seams, readers: readers.count, ended: ended)
        for reader in readers {
            let pipeEnd = reader.pipeEnd, deliver = reader.deliver
            Thread { child.readPieces(from: pipeEnd, deliver) }.start()
        }
        Thread { child.watch() }.start()
        return .success(child)
    }

    /// A new pipe whose ends both stay out of any other program this process starts, and neither of which sits
    /// on one of a child's own three numbers.
    private static func ownPipe() -> Result<(reading: Int32, writing: Int32), StreamFailure> {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return .failure(.setup(errno)) }
        switch keptApart(ends[0]) {
        case .failure(let failure):
            _ = close(ends[1])
            return .failure(failure)
        case .success(let reading):
            switch keptApart(ends[1]) {
            case .failure(let failure):
                _ = close(reading)
                return .failure(failure)
            case .success(let writing):
                return .success((reading, writing))
            }
        }
    }

    /// The descriptor itself when it sits at `floor` or above, else a copy of it there with the original closed;
    /// either way marked to be closed in any program this process starts. On failure the descriptor is closed.
    static func keptApart(_ descriptor: Int32, floor: Int32 = 3) -> Result<Int32, StreamFailure> {
        if descriptor >= floor {
            if fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 { return .success(descriptor) }
            let failure = errno
            _ = close(descriptor)
            return .failure(.setup(failure))
        }
        let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, floor)
        let failure = errno
        _ = close(descriptor)
        return copy >= 0 ? .success(copy) : .failure(.setup(failure))
    }
}
