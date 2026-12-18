import Foundation
import Testing
@testable import ProfileKit

/// `Subprocess.stream`: a child that starts paused, is read piece by piece and is stopped as a whole group.
/// Every child is a small shell script in a temporary folder, or a system tool run where it is, and each was
/// started by the test that signals it. Nothing else is ever signalled, and the test process's own signal
/// settings are never changed.
@Suite struct SubprocessStreamTests {
    // MARK: What a test works with

    /// How long a test waits for something that should happen at once.
    static let limit: TimeInterval = 10
    /// Short times, so that a test of the order of things does not wait for the real ones.
    static let quick = StreamTiming(grace: 0.4, confirm: 1, drain: 1)

    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    @discardableResult
    static func waitUntil(_ seconds: TimeInterval = limit, _ done: () -> Bool) -> Bool {
        let end = now() + seconds
        while !done() {
            if now() >= end { return false }
            usleep(10_000)
        }
        return true
    }

    /// The pieces one stream delivered, in the order they came.
    final class Pieces: @unchecked Sendable {   // `held` is guarded by `lock`
        private let lock = NSLock()
        private var held: [Data] = []

        func add(_ piece: Data) { lock.lock(); held.append(piece); lock.unlock() }
        var all: [Data] { lock.lock(); defer { lock.unlock() }; return held }
        var joined: Data { all.reduce(Data(), +) }
        var text: String { String(decoding: joined, as: UTF8.self) }
    }

    /// Every end a child reported. There must never be more than one.
    final class Ends: @unchecked Sendable {   // `seen` is guarded by `lock`
        private let lock = NSLock()
        private var seen: [StreamedEnd] = []

        func add(_ end: StreamedEnd) { lock.lock(); seen.append(end); lock.unlock() }
        var all: [StreamedEnd] { lock.lock(); defer { lock.unlock() }; return seen }
        func first(within seconds: TimeInterval = SubprocessStreamTests.limit) -> StreamedEnd? {
            SubprocessStreamTests.waitUntil(seconds) { !self.all.isEmpty }
            return all.first
        }
    }

    /// Stands where the signals leave: notes each one, and passes it on to the child's own group unless told
    /// to hold it back.
    final class Signals: @unchecked Sendable {   // everything is guarded by `lock`
        struct Call: Equatable {
            let group: pid_t
            let signal: Int32
            let at: TimeInterval
            /// Whether, at that moment, the group's leader had ended and was still there to be collected.
            let leaderWaiting: Bool
        }

        private let lock = NSLock()
        private var calls: [Call] = []
        private var forwarding = true
        private var swallowed: Set<Int32> = []

        func send(_ group: pid_t, _ signal: Int32) -> Int32 {
            let waiting = SubprocessStreamTests.leaderWaits(group)
            lock.lock()
            calls.append(Call(group: group, signal: signal, at: SubprocessStreamTests.now(), leaderWaiting: waiting))
            let forward = forwarding, swallow = swallowed.contains(signal)
            lock.unlock()
            if !forward { errno = ESRCH; return -1 }
            if swallow { return 0 }
            return killpg(group, signal)
        }

        /// Every call, the questions (signal 0) included.
        var all: [Call] { lock.lock(); defer { lock.unlock() }; return calls }
        /// The real signals, in order.
        var sent: [Int32] { all.map(\.signal).filter { $0 != 0 } }
        func first(_ signal: Int32) -> Call? { all.first { $0.signal == signal } }
        /// The time between the first of one signal and the first of another.
        func gap(_ from: Int32, _ to: Int32) -> TimeInterval? {
            guard let a = first(from), let b = first(to) else { return nil }
            return b.at - a.at
        }

        /// From now on nothing is passed on; every call is answered as if the group were gone.
        func stopForwarding() { lock.lock(); forwarding = false; lock.unlock() }
        /// These signals are answered as delivered but never sent.
        func swallow(_ signals: Set<Int32>) { lock.lock(); swallowed = signals; lock.unlock() }
    }

    /// Something a hook waits at until the test lets it pass. It never waits longer than a test may take.
    final class Gate: @unchecked Sendable {   // `isOpen` is guarded by `condition`
        private let condition = NSCondition()
        private var isOpen = false

        func open() { condition.lock(); isOpen = true; condition.broadcast(); condition.unlock() }
        func wait(upTo seconds: TimeInterval = 2 * SubprocessStreamTests.limit) {
            let end = Date().addingTimeInterval(seconds)
            condition.lock()
            while !isOpen, condition.wait(until: end) {}
            condition.unlock()
        }
    }

    /// A process id a hook needs before the test has it.
    final class PidBox: @unchecked Sendable {   // `held` is guarded by `lock`
        private let lock = NSLock()
        private var held: pid_t?

        func set(_ pid: pid_t) { lock.lock(); held = pid; lock.unlock() }
        var value: pid_t? { lock.lock(); defer { lock.unlock() }; return held }
    }

    /// What one of the two outputs is connected to in a test.
    enum Sink {
        case null, pieces, discarded

        func connected(to pieces: Pieces, then extra: (@Sendable (Data) -> Void)? = nil) -> StreamedOutput {
            switch self {
            case .null: return .nullDevice
            case .discarded: return .discarded
            case .pieces:
                return .pieces { piece in
                    pieces.add(piece)
                    extra?(piece)
                }
            }
        }
    }

    /// One started child with everything it reported.
    struct Run: Sendable {
        let child: StreamedChild
        let ends: Ends
        let output: Pieces
        let errors: Pieces
        let signals: Signals
    }

    /// A temporary folder for scripts and the files they leave, and the children started from it.
    /// `finish()` stops every child and removes the folder.
    final class Bench: @unchecked Sendable {   // `started` is guarded by `lock`
        let root: URL
        private let lock = NSLock()
        private var started: [StreamedChild] = []

        init() throws {
            let made = FileManager.default.temporaryDirectory.appendingPathComponent("pd-stream-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            root = URL(fileURLWithPath: try FileOps.strictRealPath(made))
        }

        func finish() {
            lock.lock()
            let children = started
            lock.unlock()
            children.forEach { _ = $0.stop() }
            try? FileManager.default.removeItem(at: root)
        }

        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: path(name)) }
        func text(_ name: String) -> String? { try? String(contentsOfFile: path(name), encoding: .utf8) }
        func touch(_ name: String) { FileManager.default.createFile(atPath: path(name), contents: Data()) }

        /// The number a child wrote into a file, once the whole line is there.
        func number(_ name: String) -> pid_t? {
            var found: pid_t?
            SubprocessStreamTests.waitUntil {
                if let text = text(name), text.hasSuffix("\n") { found = pid_t(text.dropLast()) }
                return found != nil
            }
            return found
        }

        /// A file with the given text and mode.
        func file(_ name: String, _ text: String, mode: mode_t) throws -> String {
            let path = self.path(name)
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
            guard chmod(path, mode) == 0 else { throw PDError.io("chmod \(path)") }
            return path
        }

        /// A shell script that can be run as a program.
        func script(_ body: String, named name: String = "child.sh", mode: mode_t = 0o755) throws -> String {
            try file(name, "#!/bin/sh\n" + body + "\n", mode: mode)
        }

        /// Starts a child, paused. With `recording`, or with a hook, the start goes through the door that lets
        /// a test stand where the signals leave; without, through the public one.
        func begin(_ program: String, _ arguments: [String] = [], environment: [String] = ["PATH=/usr/bin:/bin"],
                   folder: String = "/", output: Sink = .null, errors: Sink = .null,
                   timing: StreamTiming = SubprocessStreamTests.quick, recording: Bool = true,
                   onOutput: (@Sendable (Data) -> Void)? = nil,
                   beforeWaiting: (@Sendable () -> Void)? = nil,
                   beforeCollecting: (@Sendable () -> Void)? = nil) -> Result<Run, StreamFailure> {
            let ends = Ends(), out = Pieces(), err = Pieces(), signals = Signals()
            let result: Result<StreamedChild, StreamFailure>
            if recording || beforeWaiting != nil || beforeCollecting != nil {
                var seams = StreamSeams()
                seams.signal = { signals.send($0, $1) }
                seams.beforeWaiting = beforeWaiting
                seams.beforeCollecting = beforeCollecting
                result = Subprocess.stream(program, arguments, environment: environment, workingFolder: folder,
                                           output: output.connected(to: out, then: onOutput),
                                           errors: errors.connected(to: err), timing: timing, seams: seams) { ends.add($0) }
            } else {
                result = Subprocess.stream(program, arguments, environment: environment, workingFolder: folder,
                                           output: output.connected(to: out, then: onOutput),
                                           errors: errors.connected(to: err), timing: timing) { ends.add($0) }
            }
            return result.map { child in
                lock.lock()
                started.append(child)
                lock.unlock()
                return Run(child: child, ends: ends, output: out, errors: err, signals: signals)
            }
        }

        func start(_ program: String, _ arguments: [String] = [], environment: [String] = ["PATH=/usr/bin:/bin"],
                   folder: String = "/", output: Sink = .null, errors: Sink = .null,
                   timing: StreamTiming = SubprocessStreamTests.quick, recording: Bool = true,
                   onOutput: (@Sendable (Data) -> Void)? = nil,
                   beforeWaiting: (@Sendable () -> Void)? = nil,
                   beforeCollecting: (@Sendable () -> Void)? = nil) throws -> Run {
            try begin(program, arguments, environment: environment, folder: folder, output: output, errors: errors,
                      timing: timing, recording: recording, onOutput: onOutput, beforeWaiting: beforeWaiting,
                      beforeCollecting: beforeCollecting).get()
        }
    }

    // MARK: Looking at processes without touching them

    /// Whether a child of this process has ended and is still there to be collected. It collects nothing.
    /// The system gives an answer for a child that is only stopped, too; that one has not ended.
    static func leaderWaits(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) == 0 && info.si_pid == pid
            && [CLD_EXITED, CLD_KILLED, CLD_DUMPED].contains(info.si_code)
    }

    /// Whether no process has this id any more. Signal 0 only asks; nothing is delivered.
    static func gone(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }

    /// Ends a process that one of this test's children started and left behind, and waits until it is gone.
    /// It is only touched while it is still in the group the test knows it by.
    static func endStray(_ pid: pid_t, inGroup group: pid_t) {
        guard pid > 1, group > 1, getpgid(pid) == group else { return }
        _ = kill(pid, SIGKILL)
        waitUntil { gone(pid) }
    }

    /// How many descriptors this process has open.
    static func openDescriptors() -> Int {
        (0..<min(getdtablesize(), 4096)).filter { fcntl($0, F_GETFD) != -1 }.count
    }

    /// Runs a program the plain way and waits for it: nothing is closed for it, and no signal is unblocked or
    /// reset. Only there to show that a check can see what it looks for. Gives the raw status.
    static func plainRun(_ program: String, _ arguments: [String] = [], outputTo file: String) -> Int32? {
        var actions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 1, file, O_WRONLY | O_CREAT | O_TRUNC, 0o600) == 0,
              posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0 else { return nil }
        let argv = ([program] + arguments).map { strdup($0) } + [nil]
        let envp = [strdup("PATH=/usr/bin:/bin"), nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, program, &actions, nil, argv, envp) == 0 else { return nil }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            if errno != EINTR { return nil }
        }
        return status
    }

    /// What a thread of its own hands back to the one that waits for it.
    final class Answer<T: Sendable>: @unchecked Sendable {   // written once, before the waiting thread is woken
        var value: T?
    }

    /// Runs `body` on a thread of its own that blocks one signal for itself. No other thread's mask changes.
    /// Nil when the signal could not be blocked, and also, with a failure recorded, when `body` has not come
    /// back within twice the time a test waits for anything.
    static func onAThreadBlocking<T: Sendable>(_ signal: Int32, _ body: @escaping @Sendable () -> T) -> T? {
        let answer = Answer<T>(), done = DispatchSemaphore(value: 0)
        Thread {
            var blocked = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, signal)
            if pthread_sigmask(SIG_BLOCK, &blocked, nil) == 0 { answer.value = body() }
            done.signal()
        }.start()
        guard done.wait(timeout: .now() + 2 * limit) == .success else {
            Issue.record("the thread that blocks signal \(signal) has not come back")
            return nil
        }
        return answer.value
    }

    /// A call that runs on a thread of its own, and whose answer a test waits for only so long. The thread is
    /// the call's alone, so the call begins at once: work handed to a queue that the whole process shares can
    /// begin many seconds late when the machine is busy.
    final class Pending<T: Sendable>: @unchecked Sendable {   // `held` is guarded by `lock`
        private let lock = NSLock()
        private var held: T?
        private let done = DispatchSemaphore(value: 0)

        init(_ body: @escaping @Sendable () -> T) {
            Thread {
                let value = body()
                self.lock.lock()
                self.held = value
                self.lock.unlock()
                self.done.signal()
            }.start()
        }

        /// The call's answer, or nil when it has not come back within the time given. It may be asked again.
        func answer(within seconds: TimeInterval = 2 * SubprocessStreamTests.limit) -> T? {
            guard done.wait(timeout: .now() + seconds) == .success else { return nil }
            done.signal()
            lock.lock()
            defer { lock.unlock() }
            return held
        }
    }

    /// A child that a receiver of its pieces needs before the test has it.
    final class ChildBox: @unchecked Sendable {   // `held` is guarded by `lock`
        private let lock = NSLock()
        private var held: StreamedChild?

        func set(_ child: StreamedChild) { lock.lock(); held = child; lock.unlock() }
        var value: StreamedChild? { lock.lock(); defer { lock.unlock() }; return held }
    }

    /// Counts the pieces one child gave, and apart from them those that came after the test saw its stop
    /// return, and those that came after its end was reported.
    final class Tally: @unchecked Sendable {   // everything is guarded by `lock`
        struct Counts: Equatable {
            var pieces = 0, afterStop = 0, afterEnd = 0
        }

        private let lock = NSLock()
        private var counted = Counts()
        private var stopReturned = false, endReported = false

        func piece() {
            lock.lock()
            counted.pieces += 1
            if stopReturned { counted.afterStop += 1 }
            if endReported { counted.afterEnd += 1 }
            lock.unlock()
        }
        func noteStopReturned() { lock.lock(); stopReturned = true; lock.unlock() }
        func noteEnd() { lock.lock(); endReported = true; lock.unlock() }
        var counts: Counts { lock.lock(); defer { lock.unlock() }; return counted }
    }

    /// How often something happened on a thread that is not the test's.
    final class Count: @unchecked Sendable {   // `held` is guarded by `lock`
        private let lock = NSLock()
        private var held = 0

        func add() { lock.lock(); held += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return held }
    }

    /// One child whose pieces are counted and not kept.
    struct Counted: Sendable {
        let child: StreamedChild
        let tally: Tally
        let ends: Ends
        let signals: Signals

        /// Stops the child if a test left it running, and waits for that no longer than a test may take.
        func finish() {
            guard ends.all.isEmpty else { return }
            let child = self.child
            _ = Pending { child.stop() }.answer()
        }
    }

    /// Starts a child, paused, whose pieces are only counted. Its end is noted in the count before it is added
    /// to the ends, so once a test has seen the end, every piece that comes later is counted as one after it.
    /// `inReceiver` runs inside the receiver once the piece is counted; `beforeHanding` runs on the reading
    /// thread that has read a piece and has not handed it over yet. Signals named in `swallowing` are answered
    /// as delivered and never sent.
    static func counted(_ program: String, _ arguments: [String] = [], timing: StreamTiming,
                        swallowing swallowed: Set<Int32> = [],
                        inReceiver: (@Sendable () -> Void)? = nil,
                        beforeHanding: (@Sendable () -> Void)? = nil) throws -> Counted {
        let tally = Tally(), ends = Ends(), signals = Signals()
        signals.swallow(swallowed)
        var seams = StreamSeams()
        seams.signal = { signals.send($0, $1) }
        seams.beforeHanding = beforeHanding
        let receiver: @Sendable (Data) -> Void = { _ in
            tally.piece()
            inReceiver?()
        }
        let child = try Subprocess.stream(program, arguments, environment: ["PATH=/usr/bin:/bin"], workingFolder: "/",
                                          output: .pieces(receiver), errors: .nullDevice, timing: timing,
                                          seams: seams) { end in
            tally.noteEnd()
            ends.add(end)
        }.get()
        return Counted(child: child, tally: tally, ends: ends, signals: signals)
    }

    // MARK: Pieces

    @Test func outputArrivesInSeparatePiecesInOrder() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            printf first
            while [ ! -e "$1" ]; do /bin/sleep 0.02; done
            printf second
            """)
        let run = try bench.start(script, [bench.path("go")], output: .pieces, recording: false)
        #expect(run.child.resume())
        // The first piece is here while the child still runs and has not written the second.
        #expect(Self.waitUntil { run.output.text == "first" })
        #expect(run.output.all.count == 1)
        #expect(run.ends.all.isEmpty)
        bench.touch("go")
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(run.output.all.map { String(decoding: $0, as: UTF8.self) } == ["first", "second"])
        #expect(run.errors.all.isEmpty)
    }

    @Test func noPieceIsLongerThanThePieceSize() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let body = Data((0..<12_000).map { UInt8(65 + $0 % 23) })
        try body.write(to: URL(fileURLWithPath: bench.path("body")))
        let script = try bench.script("""
            printf a
            /bin/cat "$1"
            : > "$2"
            """)
        // The first piece is held until the child has written all the rest, so the pipe then holds far more than
        // one piece: a read that took more than the piece size would show.
        let run = try bench.start(script, [bench.path("body"), bench.path("written")], output: .pieces, recording: false,
                                  onOutput: { _ in Self.waitUntil { bench.exists("written") } })
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        let pieces = run.output.all
        #expect(pieces.count >= 4)
        #expect(pieces.allSatisfy { $0.count <= 4096 })
        #expect(pieces.contains { $0.count == 4096 })
        #expect(run.output.joined == Data("a".utf8) + body)
    }

    @Test func aSmallerPieceSizeIsKeptAndALargerOneIsCutDown() throws {
        #expect(StreamTiming().pieceSize == 4096)
        #expect(StreamTiming.pieceSize == 4096)
        #expect(StreamTiming(pieceSize: 1 << 20).pieceSize == 4096)
        #expect(StreamTiming(pieceSize: 0).pieceSize == 1)
        #expect(StreamTiming().grace == 2)
        #expect(StreamTiming().confirm == 1)
        #expect(StreamTiming().drain == 1)

        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            printf 0123456789abcdefghij0123456789
            : > "$1"
            """)
        let run = try bench.start(script, [bench.path("written")], output: .pieces,
                                  timing: StreamTiming(grace: 0.4, pieceSize: 10), recording: false,
                                  onOutput: { _ in Self.waitUntil { bench.exists("written") } })
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(run.output.all.allSatisfy { $0.count <= 10 })
        #expect(run.output.all.contains { $0.count == 10 })
        #expect(run.output.text == "0123456789abcdefghij0123456789")
    }

    @Test func theTwoPipesAreNeverMixed() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            i=0
            while [ $i -lt 200 ]; do
              echo "out-$i"
              echo "err-$i" >&2
              i=$((i+1))
            done
            """)
        let run = try bench.start(script, output: .pieces, errors: .pieces, recording: false)
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(run.output.text == (0..<200).map { "out-\($0)\n" }.joined())
        #expect(run.errors.text == (0..<200).map { "err-\($0)\n" }.joined())
    }

    @Test func aDiscardedStreamIsReadButNeverDelivered() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // The child says whether the stream is a pipe, then writes far more to it than a pipe holds: only a pipe
        // that is being read lets it get to its last line, which goes to the other stream.
        let script = try bench.script("""
            [ -p /dev/fd/$1 ] && echo pipe >&$2
            /usr/bin/head -c 307200 /dev/zero >&$1
            echo done >&$2
            """)
        let dropErrors = try bench.start(script, ["2", "1"], output: .pieces, errors: .discarded, recording: false)
        #expect(dropErrors.child.resume())
        #expect(dropErrors.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(dropErrors.output.text == "pipe\ndone\n")
        #expect(dropErrors.errors.all.isEmpty)

        let dropOutput = try bench.start(script, ["1", "2"], output: .discarded, errors: .pieces, recording: false)
        #expect(dropOutput.child.resume())
        #expect(dropOutput.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(dropOutput.errors.text == "pipe\ndone\n")
        #expect(dropOutput.output.all.isEmpty)

        let dropBoth = try bench.start(script, ["2", "1"], output: .discarded, errors: .discarded, recording: false)
        #expect(dropBoth.child.resume())
        #expect(dropBoth.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(dropBoth.output.all.isEmpty && dropBoth.errors.all.isEmpty)
    }

    @Test func theInputAndANullOutputAreTheNullDevice() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // A read from the input ends at once, and a write to a null output works. What the child found goes to
        // a file, because with both outputs null it has no other way to say it.
        let script = try bench.script("""
            if read line; then echo "read: $line" > "$1"; else echo "end of input" > "$1"; fi
            for n in 0 1 2; do
              [ /dev/fd/$n -ef /dev/null ] && echo "$n null" >> "$1"
              [ -p /dev/fd/$n ] && echo "$n pipe" >> "$1"
            done
            echo to-output || exit 11
            echo to-errors >&2 || exit 12
            exit 0
            """)
        let allNull = try bench.start(script, [bench.path("found")], recording: false)
        #expect(allNull.child.resume())
        #expect(allNull.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(bench.text("found") == "end of input\n0 null\n1 null\n2 null\n")
        #expect(allNull.output.all.isEmpty && allNull.errors.all.isEmpty)

        let oneRead = try bench.start(script, [bench.path("found-2")], output: .pieces, recording: false)
        #expect(oneRead.child.resume())
        #expect(oneRead.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(bench.text("found-2") == "end of input\n0 null\n1 pipe\n2 null\n")
        #expect(oneRead.output.text == "to-output\n")
        #expect(oneRead.errors.all.isEmpty)
    }

    // MARK: Stop

    @Test func stopSendsTheGentleSignalAndTheHardOneOnlyAfterTheGrace() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            trap 'echo gentle >> "$1"' TERM
            : > "$2"
            while :; do /bin/sleep 0.05; done
            """)
        // The real times: two seconds of grace.
        let run = try bench.start(script, [bench.path("heard"), bench.path("ready")], timing: StreamTiming())
        #expect(run.child.resume())
        #expect(Self.waitUntil { bench.exists("ready") })
        let before = Self.now()
        #expect(run.child.stop())
        let took = Self.now() - before
        #expect(took >= 1.95 && took < 8)
        #expect(bench.text("heard") == "gentle\n")
        #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL])
        #expect(Set(run.signals.all.map(\.group)) == [run.child.group])
        let gap = try #require(run.signals.gap(SIGTERM, SIGKILL))
        #expect(gap >= 1.95 && gap < 6)
        #expect(run.ends.first() == StreamedEnd(how: .signaled(SIGKILL), groupGone: true))
        #expect(!Subprocess.groupAlive(run.child.group))
    }

    @Test func aChildThatEndsOnTheGentleSignalNeedsNoHardOne() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let plain = try bench.script("""
            : > "$1"
            while :; do /bin/sleep 0.05; done
            """)
        let patient = StreamTiming(grace: 6, confirm: 1, drain: 1)
        let run = try bench.start(plain, [bench.path("ready")], timing: patient)
        #expect(run.child.resume())
        #expect(Self.waitUntil { bench.exists("ready") })
        let before = Self.now()
        #expect(run.child.stop())
        #expect(Self.now() - before < 4)
        #expect(run.signals.sent == [SIGCONT, SIGTERM])
        #expect(run.ends.first() == StreamedEnd(how: .signaled(SIGTERM), groupGone: true))

        // A child that cleans up and leaves with a status of its own is reported with that status.
        let tidy = try bench.script("""
            trap 'exit 3' TERM
            : > "$1"
            while :; do /bin/sleep 0.05; done
            """, named: "tidy.sh")
        let second = try bench.start(tidy, [bench.path("ready-2")], timing: patient)
        #expect(second.child.resume())
        #expect(Self.waitUntil { bench.exists("ready-2") })
        #expect(second.child.stop())
        #expect(second.signals.sent == [SIGCONT, SIGTERM])
        #expect(second.ends.first() == StreamedEnd(how: .exited(3), groupGone: true))
    }

    @Test func aChildThatIgnoresTheGentleSignalIsGoneWithItsGrandchild() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            trap '' TERM
            /bin/sleep 30 &
            echo $! > "$1"
            : > "$2"
            wait
            """)
        let run = try bench.start(script, [bench.path("grandchild"), bench.path("ready")],
                                  timing: StreamTiming(grace: 0.3))
        #expect(run.child.resume())
        let grandchild = try #require(bench.number("grandchild"))
        defer { Self.endStray(grandchild, inGroup: run.child.group) }
        #expect(Self.waitUntil { bench.exists("ready") })
        #expect(getpgid(grandchild) == run.child.group)
        #expect(run.child.stop())
        #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL])
        let gap = try #require(run.signals.gap(SIGTERM, SIGKILL))
        #expect(gap >= 0.28)
        #expect(run.ends.first() == StreamedEnd(how: .signaled(SIGKILL), groupGone: true))
        #expect(!Subprocess.groupAlive(run.child.group))
        #expect(Self.waitUntil { Self.gone(grandchild) })
    }

    @Test func aChildThatExitsByItselfTakesItsGrandchildWithIt() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            /bin/sleep 30 &
            echo $! > "$1"
            exit 7
            """)
        // Nobody calls stop: the cleanup after the child's own exit ends what is left of its group.
        let run = try bench.start(script, [bench.path("grandchild")], timing: StreamTiming(grace: 6))
        #expect(run.child.resume())
        let end = try #require(run.ends.first())
        let grandchild = try #require(bench.number("grandchild"))
        defer { Self.endStray(grandchild, inGroup: run.child.group) }
        #expect(end == StreamedEnd(how: .exited(7), groupGone: true))
        #expect(run.signals.sent == [SIGCONT, SIGTERM])
        // The gentle signal went out while the child was still there to be collected, so its group's id could
        // not have passed to anything else.
        #expect(run.signals.first(SIGTERM)?.leaderWaiting == true)
        #expect(!Subprocess.groupAlive(run.child.group))
        #expect(Self.waitUntil { Self.gone(grandchild) })
        #expect(run.child.stop())
        #expect(run.signals.sent == [SIGCONT, SIGTERM])
    }

    @Test func aGrandchildThatIgnoresTheGentleSignalGetsTheHardOneAfterTheGrace() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            trap '' TERM
            /bin/sleep 30 &
            echo $! > "$1"
            exit 7
            """)
        let run = try bench.start(script, [bench.path("grandchild")], timing: StreamTiming(grace: 0.3))
        #expect(run.child.resume())
        let end = try #require(run.ends.first())
        let grandchild = try #require(bench.number("grandchild"))
        defer { Self.endStray(grandchild, inGroup: run.child.group) }
        #expect(end == StreamedEnd(how: .exited(7), groupGone: true))
        #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL])
        #expect(run.signals.first(SIGTERM)?.leaderWaiting == true)
        #expect(run.signals.first(SIGKILL)?.leaderWaiting == true)
        let gap = try #require(run.signals.gap(SIGTERM, SIGKILL))
        #expect(gap >= 0.28)
        #expect(!Subprocess.groupAlive(run.child.group))
        #expect(Self.waitUntil { Self.gone(grandchild) })
    }

    @Test func aStopThatCannotEmptyTheGroupAnswersNotConfirmed() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // The child ends on the gentle signal; its grandchild ignores it, and the hard signal is held back by
        // the test, so the group cannot be emptied.
        let script = try bench.script("""
            (trap '' TERM; : > "$2"; exec /bin/sleep 30) &
            echo $! > "$1"
            wait
            """)
        let run = try bench.start(script, [bench.path("grandchild"), bench.path("ready")],
                                  timing: StreamTiming(grace: 0.3, confirm: 0.3, drain: 0.3))
        run.signals.swallow([SIGKILL])
        #expect(run.child.resume())
        let grandchild = try #require(bench.number("grandchild"))
        defer { Self.endStray(grandchild, inGroup: run.child.group) }
        #expect(Self.waitUntil { bench.exists("ready") })
        #expect(!run.child.stop())
        let end = try #require(run.ends.first())
        #expect(end == StreamedEnd(how: .signaled(SIGTERM), groupGone: false))
        #expect(!end.confirmed)
        #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL])
        #expect(!run.child.stop())
        #expect(!Self.gone(grandchild))
    }

    @Test func aStopGivesUpAfterItsLimitsWhenTheChildDoesNotEnd() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // The child is one process and starts no other: when it does end, further down, its group is empty at
        // that moment, however busy the machine is. A gentle signal that is ignored stays ignored in the
        // program the shell turns into.
        let script = try bench.script("""
            trap '' TERM
            : > "$1"
            exec /bin/sleep 30
            """)
        let run = try bench.start(script, [bench.path("ready")], timing: StreamTiming(grace: 0.2, confirm: 0.2, drain: 0.2))
        run.signals.swallow([SIGKILL])
        #expect(run.child.resume())
        #expect(Self.waitUntil { bench.exists("ready") })
        let before = Self.now()
        #expect(!run.child.stop())
        // Its limits add up to under two seconds. The time allowed here is only there to tell a stop that
        // gives up from one that never would.
        #expect(Self.now() - before < 30)
        #expect(run.ends.all.isEmpty)
        #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL])
        // The test ends its own child, which nothing has collected yet. Now the end is confirmed, and stop says so.
        #expect(kill(run.child.pid, SIGKILL) == 0)
        #expect(run.ends.first() == StreamedEnd(how: .signaled(SIGKILL), groupGone: true))
        #expect(run.child.stop())
        #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL])
    }

    // MARK: Paused until resumed

    @Test func aPausedChildRunsNothingBeforeItIsResumed() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            : > "$1"
            while [ ! -e "$2" ]; do /bin/sleep 0.02; done
            """)
        let run = try bench.start(script, [bench.path("ran"), bench.path("go")])
        usleep(300_000)
        #expect(!bench.exists("ran"))
        #expect(run.signals.all.isEmpty)
        #expect(run.ends.all.isEmpty)
        #expect(run.child.resume())
        #expect(Self.waitUntil { bench.exists("ran") })
        // A second call says the same and sends nothing more.
        #expect(run.child.resume())
        #expect(run.signals.sent == [SIGCONT])
        bench.touch("go")
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(!run.child.resume())
        #expect(run.signals.sent == [SIGCONT])
    }

    @Test func aPausedChildThatIsStoppedNeverRan() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script(": > \"$1\"")
        // A long grace: a child that cannot hear the gentle signal is not made to wait for it.
        let run = try bench.start(script, [bench.path("ran")], timing: StreamTiming(grace: 6))
        let before = Self.now()
        #expect(run.child.stop())
        #expect(Self.now() - before < 4)
        #expect(run.signals.sent == [SIGKILL])
        #expect(run.ends.first() == StreamedEnd(how: .signaled(SIGKILL), groupGone: true))
        #expect(!run.child.resume())
        usleep(200_000)
        #expect(!bench.exists("ran"))
        #expect(run.signals.sent == [SIGKILL])
    }

    @Test func aResumeAfterAStopWasAskedForSendsNothing() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            trap '' TERM
            : > "$1"
            while :; do /bin/sleep 0.05; done
            """)
        let run = try bench.start(script, [bench.path("ready")], timing: StreamTiming(grace: 1))
        #expect(run.child.resume())
        #expect(Self.waitUntil { bench.exists("ready") })
        // The stop has a thread of its own, so it begins at once. The gentle signal goes out in the same hold
        // of the child's state in which the stop is noted as asked for: once the signal is seen, the resume
        // below comes after the stop was asked for, and not before, where it would rightly be answered. The
        // test goes no further without that.
        let stop = Pending { run.child.stop() }
        try #require(Self.waitUntil(2 * Self.limit) { run.signals.sent.contains(SIGTERM) })
        // While the stop waits out the grace, a resume is refused.
        #expect(!run.child.resume())
        let stopped = stop.answer()
        #expect(stopped != nil, "the stop has not come back")
        #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL])
    }

    @Test func aChildThatASignalStopsForAWhileIsNotTakenForEnded() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            : > "$1"
            while [ ! -e "$2" ]; do /bin/sleep 0.02; done
            exit 4
            """)
        let run = try bench.start(script, [bench.path("ready"), bench.path("go")])
        #expect(run.child.resume())
        #expect(Self.waitUntil { bench.exists("ready") })
        // This test's own child, stopped where it stands and left so for a while. The system reports a stopped
        // child to the one that waits for its end; that must not count as the end.
        #expect(kill(run.child.pid, SIGSTOP) == 0)
        usleep(400_000)
        #expect(run.ends.all.isEmpty)
        #expect(run.signals.all.map(\.signal) == [SIGCONT])
        #expect(kill(run.child.pid, SIGCONT) == 0)
        bench.touch("go")
        #expect(run.ends.first() == StreamedEnd(how: .exited(4), groupGone: true))
        #expect(run.signals.sent == [SIGCONT])
    }

    // MARK: The end

    @Test func theEndCarriesTheExitStatus() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("exit $1")
        for status: Int32 in [0, 7, 255] {
            let run = try bench.start(script, ["\(status)"], recording: false)
            #expect(run.child.resume())
            #expect(run.ends.first() == StreamedEnd(how: .exited(status), groupGone: true))
        }
    }

    @Test func theEndCarriesTheSignalAChildDiedOf() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // The child signals itself.
        let script = try bench.script("""
            kill -$1 $$
            /bin/sleep 5
            exit 0
            """)
        for signal in [SIGTERM, SIGKILL, SIGUSR1] {
            let run = try bench.start(script, ["\(signal)"])
            #expect(run.child.resume())
            let end = try #require(run.ends.first())
            #expect(end == StreamedEnd(how: .signaled(signal), groupGone: true))
            #expect(end.confirmed)
            #expect(run.signals.sent == [SIGCONT])
        }
    }

    @Test func theEndIsReportedOnceAndStopAfterItIsSafe() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("exit 3")
        let run = try bench.start(script)
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(3), groupGone: true))
        #expect(run.child.stop())
        #expect(run.child.stop())
        usleep(300_000)
        #expect(run.ends.all == [StreamedEnd(how: .exited(3), groupGone: true)])
        // Nothing was signalled after the child had gone: its ids may be someone else's by now.
        #expect(run.signals.sent == [SIGCONT])
    }

    @Test func stopFromSeveralPlacesAtOnceSignalsOnceAndAnswersTheSame() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            trap '' TERM
            : > "$1"
            while :; do /bin/sleep 0.05; done
            """)
        // Time enough to see the group empty after the hard signal, however busy the machine is. It is only
        // used up when the group does not go.
        let run = try bench.start(script, [bench.path("ready")], timing: StreamTiming(grace: 0.3, confirm: 5))
        #expect(run.child.resume())
        #expect(Self.waitUntil { bench.exists("ready") })
        // Each stop has a thread of its own, so the four really are under way together.
        let stops = (0..<4).map { _ in Pending { run.child.stop() } }
        let latest = Self.now() + 3 * Self.limit
        let answers = stops.map { $0.answer(within: max(0, latest - Self.now())) }
        #expect(answers == [true, true, true, true])
        #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL])
        // The end is reported by the thread that waited for the child, which can be a moment after a stop
        // has come back with it. So the end is waited for; the pause after it is only there to show that no
        // second one follows.
        let end = StreamedEnd(how: .signaled(SIGKILL), groupGone: true)
        #expect(run.ends.first(within: 2 * Self.limit) == end)
        usleep(200_000)
        #expect(run.ends.all == [end])
        #expect(run.child.stop())
    }

    @Test func thePipesAreReadForNoLongerThanTheDrainTimeAfterTheChildEnded() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // A job in a group of its own keeps the pipe open after the child has ended. It is not part of the
        // child's group, so nothing here stops it; the reading simply ends after the drain time.
        let script = try bench.script("""
            set -m
            /bin/sleep 30 &
            echo $! > "$1"
            echo hello
            exit 0
            """)
        let run = try bench.start(script, [bench.path("job")], output: .pieces,
                                  timing: StreamTiming(grace: 0.3, confirm: 1, drain: 0.5))
        let before = Self.now()
        #expect(run.child.resume())
        let end = try #require(run.ends.first())
        let took = Self.now() - before
        let job = try #require(bench.number("job"))
        defer { Self.endStray(job, inGroup: job) }
        #expect(getpgid(job) == job)
        #expect(end == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(took >= 0.45 && took < 6)
        #expect(run.output.text == "hello\n")
        #expect(run.signals.sent == [SIGCONT])
        #expect(!Self.gone(job))
    }

    @Test func aPipeSomethingElseKeepsOpenIsNotReadOnceTheEndWasReported() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // A job in a group of its own keeps the pipe and writes into it only when the test says so, which is
        // after the end was reported. By then the reading is over and the pipe is closed on this side. The
        // job gives up waiting by itself, so it cannot stay behind for good.
        let script = try bench.script("""
            set -m
            ( trap '' PIPE
              n=0
              while [ ! -e "$2" ] && [ $n -lt 500 ]; do /bin/sleep 0.02; n=$((n + 1)); done
              echo late
              : > "$3"
              exec /bin/sleep 30 ) &
            echo $! > "$1"
            echo hello
            exit 0
            """)
        let run = try bench.start(script, [bench.path("job"), bench.path("go"), bench.path("wrote")], output: .pieces,
                                  timing: StreamTiming(grace: 0.3, confirm: 1, drain: 0.3))
        #expect(run.child.resume())
        let job = try #require(bench.number("job"))
        defer { Self.endStray(job, inGroup: job) }
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(run.output.text == "hello\n")
        bench.touch("go")
        #expect(Self.waitUntil { bench.exists("wrote") })
        usleep(300_000)
        #expect(run.output.text == "hello\n")
        #expect(run.ends.all.count == 1)
    }

    // MARK: No piece after the end, and none after a stop

    /// Long grace, short drain: a child that ends on the gentle signal is reported well inside the grace, also
    /// when a reading thread is kept busy and the pipes are given up only after the drain time.
    static let unhurried = StreamTiming(grace: 6, confirm: 1, drain: 0.3)

    @Test func noPieceArrivesOnceAStopHasReturnedOrTheEndWasReported() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // The child says one line about a hundred times a second until it is ended.
        let script = try bench.script("while :; do echo x; /bin/sleep 0.01; done")
        // The same many times over: each stop falls on another moment of the child's talking.
        for round in 0..<20 {
            let run = try Self.counted(script, timing: Self.quick)
            defer { run.finish() }
            #expect(run.child.resume())
            #expect(Self.waitUntil { run.tally.counts.pieces >= 2 }, "round \(round)")
            let confirmed = run.child.stop()
            run.tally.noteStopReturned()
            let atReturn = run.tally.counts.pieces
            #expect(confirmed, "round \(round)")
            #expect(run.ends.first() == StreamedEnd(how: .signaled(SIGTERM), groupGone: true), "round \(round)")
            usleep(100_000)
            let counts = run.tally.counts
            #expect(counts.pieces == atReturn, "round \(round)")
            #expect(counts.afterStop == 0, "round \(round)")
            #expect(counts.afterEnd == 0, "round \(round)")
            #expect(run.ends.all.count == 1, "round \(round)")
        }
    }

    @Test func aStopThatGivesUpCutsThePiecesOffAllTheSame() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // The child does not hear the gentle signal, and the test holds the hard one back, so the child talks
        // on through the whole stop and after it. Each line also goes into a file, which shows that it does.
        let script = try bench.script("""
            trap '' TERM
            while :; do echo x; echo x >> "$1"; /bin/sleep 0.01; done
            """)
        for round in 0..<3 {
            let said = "said-\(round)"
            let run = try Self.counted(script, [bench.path(said)],
                                       timing: StreamTiming(grace: 0.2, confirm: 0.2, drain: 0.2), swallowing: [SIGKILL])
            #expect(run.child.resume())
            #expect(Self.waitUntil { run.tally.counts.pieces >= 2 }, "round \(round)")
            let confirmed = run.child.stop()
            run.tally.noteStopReturned()
            let atReturn = run.tally.counts.pieces
            let saidAtReturn = bench.text(said)?.utf8.count ?? 0
            #expect(!confirmed, "round \(round)")
            // The child is given time to say more, and it does. None of it is handed over.
            #expect(Self.waitUntil { (bench.text(said)?.utf8.count ?? 0) >= saidAtReturn + 20 }, "round \(round)")
            usleep(100_000)
            #expect(run.tally.counts.pieces == atReturn, "round \(round)")
            #expect(run.tally.counts.afterStop == 0, "round \(round)")
            #expect(run.ends.all.isEmpty, "round \(round)")
            #expect(run.signals.sent == [SIGCONT, SIGTERM, SIGKILL], "round \(round)")
            // The test ends its own child, which nothing has collected yet. Its end is reported, and still
            // nothing more is handed over.
            #expect(kill(run.child.pid, SIGKILL) == 0, "round \(round)")
            #expect(run.ends.first(within: 2 * Self.limit)?.how == .signaled(SIGKILL), "round \(round)")
            usleep(200_000)
            #expect(run.tally.counts.pieces == atReturn, "round \(round)")
            #expect(run.tally.counts.afterEnd == 0, "round \(round)")
            #expect(run.ends.all.count == 1, "round \(round)")
        }
    }

    @Test func aPieceThatWasReadButNotYetHandedOverIsDroppedAfterTheEnd() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // Once the child ends by itself, and once it is stopped.
        for stopped in [false, true] {
            let gate = Gate(), reached = Count(), passed = Count()
            let script = try bench.script(stopped ? "echo x\nexec /bin/sleep 30" : "echo x",
                                          named: stopped ? "stopped.sh" : "alone.sh")
            // The reading thread has read the child's one line and is held before it hands it over.
            let run = try Self.counted(script, timing: Self.unhurried, beforeHanding: {
                reached.add()
                gate.wait()
                passed.add()
            })
            defer {
                gate.open()
                run.finish()
            }
            #expect(run.child.resume())
            #expect(Self.waitUntil { reached.value == 1 }, "stopped: \(stopped)")
            if stopped {
                #expect(run.child.stop())
                run.tally.noteStopReturned()
            }
            // The pipe is given up after the drain time, and the end is reported without that line.
            let end = StreamedEnd(how: stopped ? .signaled(SIGTERM) : .exited(0), groupGone: true)
            #expect(run.ends.first() == end, "stopped: \(stopped)")
            #expect(run.tally.counts.pieces == 0, "stopped: \(stopped)")
            // Now the reading thread goes on with the line it has. It is too late for it.
            gate.open()
            #expect(Self.waitUntil { passed.value == 1 }, "stopped: \(stopped)")
            usleep(200_000)
            #expect(run.tally.counts == Tally.Counts(), "stopped: \(stopped)")
            #expect(run.ends.all == [end], "stopped: \(stopped)")
        }
    }

    @Test func theEndIsNotReportedWhileAPieceIsBeingHandedOver() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let gate = Gate(), inside = Count()
        let script = try bench.script("echo x")
        // The receiver takes the child's one line and does not come back until the test lets it.
        let run = try Self.counted(script, timing: Self.unhurried, inReceiver: {
            inside.add()
            gate.wait()
        })
        defer {
            gate.open()
            run.finish()
        }
        #expect(run.child.resume())
        #expect(Self.waitUntil { inside.value == 1 })
        // A resume is refused from the moment the child's end is known, and it waits for nothing. So once it
        // is refused, the end would be reported at once if it did not wait for the receiver.
        #expect(Self.waitUntil { !run.child.resume() })
        usleep(300_000)
        #expect(run.ends.all.isEmpty)
        gate.open()
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        usleep(100_000)
        #expect(run.tally.counts == Tally.Counts(pieces: 1, afterStop: 0, afterEnd: 0))
        #expect(run.ends.all.count == 1)
    }

    @Test func aStopDoesNotReturnWhileAPieceIsBeingHandedOver() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let gate = Gate(), inside = Count()
        let script = try bench.script("echo x\nexec /bin/sleep 30")
        let run = try Self.counted(script, timing: Self.unhurried, inReceiver: {
            inside.add()
            gate.wait()
        })
        defer {
            gate.open()
            run.finish()
        }
        #expect(run.child.resume())
        #expect(Self.waitUntil { inside.value == 1 })
        // The stop is asked for on a thread of its own while the receiver still has the piece.
        let stop = Pending { run.child.stop() }
        // The child ends on the gentle signal and is collected. From then on the stop has its answer and
        // waits for the receiver alone.
        #expect(Self.waitUntil { Self.gone(run.child.pid) })
        #expect(stop.answer(within: 0.5) == nil)
        #expect(run.ends.all.isEmpty)
        gate.open()
        #expect(stop.answer() == true)
        run.tally.noteStopReturned()
        #expect(run.ends.first() == StreamedEnd(how: .signaled(SIGTERM), groupGone: true))
        usleep(100_000)
        #expect(run.tally.counts == Tally.Counts(pieces: 1, afterStop: 0, afterEnd: 0))
        #expect(run.ends.all.count == 1)
    }

    @Test func aReceiverMayStopTheChildItself() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let box = ChildBox(), answers = Pieces()
        let script = try bench.script("echo x\nexec /bin/sleep 30")
        // The receiver stops the child from inside its own delivery, as code does that has read what it was
        // reading for. That stop waits for no delivery, or it would wait for itself.
        let run = try Self.counted(script, timing: Self.unhurried, inReceiver: {
            guard let child = box.value else { return }
            answers.add(Data([child.stop() ? 1 : 0]))
        })
        defer { run.finish() }
        box.set(run.child)
        #expect(run.child.resume())
        #expect(run.ends.first(within: 2 * Self.limit) == StreamedEnd(how: .signaled(SIGTERM), groupGone: true))
        #expect(answers.joined == Data([1]))
        usleep(100_000)
        #expect(run.tally.counts == Tally.Counts(pieces: 1, afterStop: 0, afterEnd: 0))
        #expect(run.ends.all.count == 1)
    }

    // MARK: A wait that is lost

    @Test func aChildCollectedBySomethingElseIsReportedLostAndNothingIsSignalledAfter() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let gate = Gate()
        let script = try bench.script("""
            /bin/sleep 30 &
            echo $! > "$1"
            exit 0
            """)
        let run = try bench.start(script, [bench.path("member")], beforeWaiting: { gate.wait() })
        #expect(run.child.resume())
        let member = try #require(bench.number("member"))
        defer { Self.endStray(member, inGroup: run.child.group) }
        // The test collects its own child, as other code in a process might, before the wait for it began.
        // A member of the group still runs: a cleanup that went on regardless would signal it.
        #expect(Self.waitUntil { Self.leaderWaits(run.child.pid) })
        run.signals.stopForwarding()
        var status: Int32 = 0
        #expect(waitpid(run.child.pid, &status, 0) == run.child.pid)
        let before = run.signals.all
        gate.open()
        let end = try #require(run.ends.first())
        #expect(end == StreamedEnd(how: .lost, groupGone: false))
        #expect(!end.confirmed)
        #expect(!run.child.stop())
        #expect(!run.child.resume())
        usleep(200_000)
        // Not even the question whether the group has members was asked.
        #expect(run.signals.all == before)
        #expect(run.signals.sent == [SIGCONT])
        #expect(run.ends.all.count == 1)
    }

    @Test func aChildCollectedBySomethingElseDuringTheCleanupIsReportedLost() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let pid = PidBox(), signals = PidBox()
        let script = try bench.script("exit 4")
        // The child has ended and was seen to; the test collects it just before the collecting here.
        let run = try bench.start(script, beforeCollecting: {
            guard let child = pid.value else { return }
            var status: Int32 = 0
            signals.set(waitpid(child, &status, 0))
        })
        pid.set(run.child.pid)
        #expect(run.child.resume())
        let end = try #require(run.ends.first())
        #expect(signals.value == run.child.pid)
        #expect(end == StreamedEnd(how: .lost, groupGone: false))
        #expect(!end.confirmed)
        let before = run.signals.all
        #expect(!run.child.stop())
        #expect(!run.child.resume())
        #expect(run.signals.all == before)
        #expect(run.signals.sent == [SIGCONT])
    }

    @Test func aStopWhileThePipesOfALostChildAreStillReadSendsNothingMore() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let gate = Gate()
        // The member keeps the output pipe open, so the reading after the lost wait takes the whole drain time.
        let script = try bench.script("""
            /bin/sleep 30 &
            echo $! > "$1"
            exit 0
            """)
        let run = try bench.start(script, [bench.path("member")], output: .pieces,
                                  timing: StreamTiming(grace: 0.8, confirm: 1, drain: 1.8),
                                  beforeWaiting: { gate.wait() })
        #expect(run.child.resume())
        let member = try #require(bench.number("member"))
        defer { Self.endStray(member, inGroup: run.child.group) }
        #expect(Self.waitUntil { Self.leaderWaits(run.child.pid) })
        run.signals.stopForwarding()
        var status: Int32 = 0
        #expect(waitpid(run.child.pid, &status, 0) == run.child.pid)
        // A stop is asked for while nothing here knows yet that the child is gone, so its gentle signal is
        // tried. Then the wait is found lost, well inside the grace: the hard signal falls due while the pipe
        // is still being read, and must not go out.
        let answer = Answer<Bool>(), done = DispatchSemaphore(value: 0)
        Thread {
            answer.value = run.child.stop()
            done.signal()
        }.start()
        #expect(Self.waitUntil { run.signals.sent.contains(SIGTERM) })
        gate.open()
        guard done.wait(timeout: .now() + 2 * Self.limit) == .success else {
            Issue.record("the stop has not come back")
            return
        }
        #expect(answer.value == false)
        #expect(run.ends.first() == StreamedEnd(how: .lost, groupGone: false))
        #expect(run.signals.sent == [SIGCONT, SIGTERM])
        #expect(run.ends.all.count == 1)
    }

    @Test func aStopAfterTheChildWasCollectedSendsNothing() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let gate = Gate()
        let script = try bench.script("""
            /bin/sleep 30 &
            echo $! > "$1"
            exit 0
            """)
        let run = try bench.start(script, [bench.path("member")], timing: StreamTiming(grace: 0.3, confirm: 1.5),
                                  beforeWaiting: { gate.wait() })
        #expect(run.child.resume())
        let member = try #require(bench.number("member"))
        defer { Self.endStray(member, inGroup: run.child.group) }
        #expect(Self.waitUntil { Self.leaderWaits(run.child.pid) })
        // Held back, the question finds no member, so the cleanup sends nothing. The member really stays:
        // once the child is collected, its group is looked at for the whole time allowed for that.
        run.signals.stopForwarding()
        gate.open()
        #expect(Self.waitUntil { Self.gone(run.child.pid) })
        let before = run.signals.all
        #expect(!run.child.stop())
        #expect(run.signals.all == before)
        #expect(run.signals.sent == [SIGCONT])
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: false))
        #expect(run.ends.all.count == 1)
    }

    // MARK: What the child is given

    @Test func theChildGetsExactlyTheEnvironmentGiven() throws {
        // This process has variables a child could inherit.
        #expect(ProcessInfo.processInfo.environment["PATH"] != nil)
        #expect(ProcessInfo.processInfo.environment["HOME"] != nil)
        let given = ["B=two words", "A=1", "EMPTY=", "QUOTE=it's \"x\" $HOME", "PD_STREAM_TEST=only this"]
        let ends = Ends(), output = Pieces()
        // The tool that lists its environment, run as the child itself: no shell in between adds anything.
        let child = try Subprocess.stream("/usr/bin/env", [], environment: given, workingFolder: "/",
                                          output: .pieces { output.add($0) }, errors: .nullDevice) { ends.add($0) }.get()
        defer { _ = child.stop() }
        #expect(child.resume())
        #expect(ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(output.text.split(separator: "\n").map(String.init).sorted() == given.sorted())

        let nothing = Pieces(), secondEnds = Ends()
        let bare = try Subprocess.stream("/usr/bin/env", [], environment: [], workingFolder: "/",
                                         output: .pieces { nothing.add($0) }, errors: .nullDevice) { secondEnds.add($0) }.get()
        defer { _ = bare.stop() }
        #expect(bare.resume())
        #expect(secondEnds.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(nothing.all.isEmpty)
    }

    @Test func aScriptSeesNoVariableOfThisProcess() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("/usr/bin/env")
        let run = try bench.start(script, environment: ["ONLY=this"], output: .pieces, recording: false)
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        let lines = run.output.text.split(separator: "\n").map(String.init)
        #expect(lines.contains("ONLY=this"))
        // The shell adds a few of its own; nothing else is there, and nothing of this process's.
        let names = Set(lines.map { String($0.prefix(while: { $0 != "=" })) })
        #expect(names.isSubset(of: ["ONLY", "PWD", "OLDPWD", "SHLVL", "_"]))
    }

    @Test func theChildStartsInTheFolderGiven() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let folder = bench.path("a folder")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let script = try bench.script("/bin/pwd -P")
        let run = try bench.start(script, folder: folder, output: .pieces, recording: false)
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(run.output.text == folder + "\n")

        let atRoot = try bench.start(script, output: .pieces, recording: false)
        #expect(atRoot.child.resume())
        #expect(atRoot.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(atRoot.output.text == "/\n")
    }

    @Test func argumentsArriveUnchanged() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script(#"""
            out="$1"
            shift
            printf '%s\0' "$0" "$#" "$@" > "$out"
            """#)
        let arguments = ["a b", "it's", "\"q\"", "$HOME", "`id`", "line\nbreak", "", "-n", "a;b|c&d", "*", "ü ñ"]
        let run = try bench.start(script, [bench.path("got")] + arguments, recording: false)
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        let got = try Data(contentsOf: URL(fileURLWithPath: bench.path("got")))
        let parts = got.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        #expect(parts == [script, "\(arguments.count)"] + arguments)
    }

    @Test func noDescriptorOfThisProcessReachesTheChild() throws {
        let bench = try Bench()
        defer { bench.finish() }
        // A descriptor of this process that a started program would inherit: it has no close-on-exec mark.
        let opened = open("/dev/null", O_RDONLY)
        try #require(opened >= 0)
        let extra = fcntl(opened, F_DUPFD, 100)
        close(opened)
        try #require(extra >= 100 && extra < 200)
        defer { close(extra) }
        #expect(fcntl(extra, F_GETFD) == 0)
        let script = try bench.script("""
            n=3
            while [ $n -le 200 ]; do
              [ -e /dev/fd/$n ] && echo "open $n"
              n=$((n+1))
            done
            echo checked
            """)
        // Started the plain way, the script sees the descriptor it was left with: the check can see one.
        #expect(Self.plainRun(script, outputTo: bench.path("seen")) == 0)
        let seen = try #require(bench.text("seen"))
        #expect(seen.contains("open \(extra)\n"))
        #expect(seen.hasSuffix("checked\n"))
        // Started by `stream`, it has its own three and nothing else.
        let run = try bench.start(script, output: .pieces, errors: .pieces, recording: false)
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(run.output.text == "checked\n")
        #expect(run.errors.all.isEmpty)
    }

    @Test func theChildLeadsAGroupOfItsOwn() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("/bin/ps -o pid=,pgid= -p $$")
        let run = try bench.start(script, output: .pieces, recording: false)
        // Seen from outside, while it is still paused.
        #expect(run.child.pid > 1)
        #expect(run.child.group == run.child.pid)
        #expect(getpgid(run.child.pid) == run.child.pid)
        #expect(run.child.group != getpgrp())
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        // And as the child itself sees it.
        let numbers = run.output.text.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { pid_t($0) }
        #expect(numbers == [run.child.pid, run.child.pid])
    }

    @Test func noSignalIsBlockedInTheChild() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            kill -USR2 $$
            echo survived
            """)
        // Started the plain way from a thread that blocks the signal, a child inherits the block and lives on:
        // the check can tell a blocked signal from a free one.
        let seen = bench.path("seen")
        let plain = Self.onAThreadBlocking(SIGUSR2) { Self.plainRun(script, outputTo: seen) }
        #expect(plain == .some(.some(0)))
        #expect(bench.text("seen") == "survived\n")
        // Started by `stream` from such a thread, the child has nothing blocked, and the signal ends it.
        let started = Self.onAThreadBlocking(SIGUSR2) { bench.begin(script, output: .pieces) }
        let run = try #require(started).get()
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .signaled(SIGUSR2), groupGone: true))
        #expect(run.output.all.isEmpty)
    }

    // MARK: Starts that fail

    /// Every way a start is refused or fails, with what it must answer. `ran` is the file a script would leave
    /// if it ran after all.
    static func failingStarts(_ bench: Bench) throws -> [(program: String, arguments: [String], environment: [String], folder: String, expected: StreamFailure)] {
        let ran = bench.path("ran")
        let runnable = try bench.script(": > \"$1\"", named: "runnable.sh")
        let noRunBit = try bench.script(": > \"$1\"", named: "no-run-bit.sh", mode: 0o644)
        let noFirstLine = try bench.file("no-first-line", ": > \"$1\"\n", mode: 0o755)
        let plain = ["PATH=/usr/bin:/bin"]
        return [
            ("bin/sh", ["-c", ": > \"$0\"", ran], plain, "/", .badInput),
            // A bare name is not looked for along any path.
            ("sh", ["-c", ": > \"$0\"", ran], plain, "/", .badInput),
            ("", [ran], plain, "/", .badInput),
            (bench.path("missing"), [ran], plain, "/", .start(ENOENT)),
            (noRunBit, [ran], plain, "/", .start(EACCES)),
            // A text file without a first line naming its interpreter is not handed to a shell.
            (noFirstLine, [ran], plain, "/", .start(ENOEXEC)),
            (bench.root.path, [ran], plain, "/", .start(EACCES)),
            (runnable, [ran], plain, bench.path("no such folder"), .start(ENOENT)),
            (runnable, [ran], plain, "relative/folder", .badInput),
            (runnable, [ran], plain, "", .badInput),
            (runnable, [ran, "zero\0byte"], plain, "/", .badInput),
            (runnable, [ran], ["=value"], "/", .badInput),
            (runnable, [ran], ["NOVALUE"], "/", .badInput),
            (runnable, [ran], ["A=1\0B=2"], "/", .badInput),
        ]
    }

    @Test func aStartThatCannotHappenFailsCleanlyAndRunsNothing() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let ends = Ends()
        for start in try Self.failingStarts(bench) {
            let result = Subprocess.stream(start.program, start.arguments, environment: start.environment,
                                           workingFolder: start.folder, output: .pieces { _ in }, errors: .discarded) { ends.add($0) }
            switch result {
            case .success(let child):
                _ = child.stop()
                Issue.record("started \(start.program) in \(start.folder)")
            case .failure(let failure):
                #expect(failure == start.expected, "\(start.program) in \(start.folder)")
            }
        }
        // The script that could run does run when nothing is wrong with the start: the cases above are real.
        let runnable = bench.path("runnable.sh")
        let run = try bench.start(runnable, [bench.path("ran-for-real")], recording: false)
        #expect(run.child.resume())
        #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
        #expect(bench.exists("ran-for-real"))
        usleep(200_000)
        #expect(!bench.exists("ran"))
        #expect(ends.all.isEmpty)
    }

    @Test func failedStartsLeaveNoDescriptorOpen() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let starts = try Self.failingStarts(bench)
        // Other tests open and close descriptors meanwhile, so one quiet round is enough: a leak would show in
        // every round, with at least one descriptor for each of the twenty-five runs.
        var growth: [Int] = []
        for _ in 0..<6 {
            let before = Self.openDescriptors()
            for _ in 0..<25 {
                for start in starts {
                    let result = Subprocess.stream(start.program, start.arguments, environment: start.environment,
                                                   workingFolder: start.folder, output: .pieces { _ in }, errors: .discarded) { _ in }
                    if case .success(let child) = result { _ = child.stop() }
                }
            }
            growth.append(Self.openDescriptors() - before)
            if growth.last.map({ $0 < 25 }) == true { break }
        }
        #expect(growth.contains { $0 < 25 }, "open descriptors grew by \(growth)")
    }

    @Test func childrenThatEndedLeaveNoDescriptorOpen() throws {
        let bench = try Bench()
        defer { bench.finish() }
        let script = try bench.script("""
            echo to-output
            echo to-errors >&2
            """)
        var growth: [Int] = []
        for _ in 0..<6 {
            let before = Self.openDescriptors()
            for _ in 0..<20 {
                let run = try bench.start(script, output: .pieces, errors: .discarded, recording: false)
                #expect(run.child.resume())
                #expect(run.ends.first() == StreamedEnd(how: .exited(0), groupGone: true))
            }
            growth.append(Self.openDescriptors() - before)
            if growth.last.map({ $0 < 20 }) == true { break }
        }
        #expect(growth.contains { $0 < 20 }, "open descriptors grew by \(growth)")
    }

    // MARK: The small rules

    @Test func anEndIsConfirmedOnlyWhenTheChildWasCollectedHereAndItsGroupSeenEmpty() {
        #expect(StreamedEnd(how: .exited(0), groupGone: true).confirmed)
        #expect(StreamedEnd(how: .exited(9), groupGone: true).confirmed)
        #expect(StreamedEnd(how: .signaled(SIGKILL), groupGone: true).confirmed)
        #expect(!StreamedEnd(how: .exited(0), groupGone: false).confirmed)
        #expect(!StreamedEnd(how: .signaled(SIGTERM), groupGone: false).confirmed)
        #expect(!StreamedEnd(how: .lost, groupGone: false).confirmed)
        // A lost child is never confirmed, whatever is said of its group.
        #expect(!StreamedEnd(how: .lost, groupGone: true).confirmed)
    }

    @Test func aSignalNeverGoesToTheSystemsGroupsOrToTheCallersOwn() {
        #expect(!Subprocess.maySignal(group: 0, ownGroup: 500))
        #expect(!Subprocess.maySignal(group: 1, ownGroup: 500))
        #expect(!Subprocess.maySignal(group: -7, ownGroup: 500))
        #expect(!Subprocess.maySignal(group: 500, ownGroup: 500))
        #expect(Subprocess.maySignal(group: 501, ownGroup: 500))
        #expect(Subprocess.maySignal(group: 2, ownGroup: 500))
    }

    @Test func aPipeEndIsKeptClearOfAChildsOwnNumbers() throws {
        let opened = open("/dev/null", O_RDONLY)
        try #require(opened >= 3)
        #expect(fcntl(opened, F_GETFD) & FD_CLOEXEC == 0)
        // At or above the floor it stays where it is, and is marked to be closed in any started program.
        let same = try Subprocess.keptApart(opened).get()
        #expect(same == opened)
        #expect(fcntl(same, F_GETFD) & FD_CLOEXEC != 0)
        // Below the floor it is moved to a copy at or above it, marked the same way.
        let lifted = try Subprocess.keptApart(same, floor: same + 50).get()
        defer { close(lifted) }
        #expect(lifted >= same + 50)
        #expect(fcntl(lifted, F_GETFD) & FD_CLOEXEC != 0)
        #expect(Subprocess.keptApart(-1) == .failure(.setup(EBADF)))
    }
}
