import Foundation
import ProfileKit
import DeckPresenter

/// Starts the command-line tool of a first login inside Ornetic, and stops it.
///
/// Nothing else starts such a tool. The file that is run is the one that passed the identity check, the
/// arguments are one fixed list for each tool, and the environment is the one built for a login: no path,
/// argument or variable comes from an account's settings or from the caller. The tool starts paused. Its
/// record is saved first and only then is it let run, so a tool that runs is always one that a later start of
/// Ornetic can find and stop.
public enum AccountLoginRunner {
    /// A login's tool that is running.
    public struct Started: Sendable {
        public let pid: pid_t
        /// The tool's process group. The tool leads it, so the number is the same.
        public let group: pid_t
        /// When the tool's process started, exactly as the saved record of the tool has it: microseconds since
        /// 1970, from the process table. It is that record's value, not a second reading.
        public let started: UInt64
        /// Stops the tool and everything in its group, and waits until that is done. True when the tool has
        /// ended and its group is confirmed empty. It may be called again, and after the tool ended by itself.
        /// The record of the tool stays where it is: whoever stops the tool decides what becomes of it.
        public let stop: @Sendable () -> Bool

        public init(pid: pid_t, group: pid_t, started: UInt64, stop: @escaping @Sendable () -> Bool) {
            self.pid = pid
            self.group = group
            self.started = started
            self.stop = stop
        }
    }

    /// The step at which a start failed.
    public enum Step: Sendable, Equatable, CaseIterable {
        /// The account's tool has no login inside Ornetic.
        case tool
        /// The lock is not held, or is held for something other than a login.
        case lock
        /// A record of an earlier login is still there, or what is there cannot be read.
        case earlierRecord
        /// The tool's file is no longer the file that was identified.
        case toolChanged
        /// No environment could be built, or the folders and paths given do not fit the tool.
        case environment
        /// The system could not start the file.
        case launch
        /// The record could not be made or saved.
        case record
        /// The caller no longer wanted the tool to run.
        case calledOff
        /// The paused tool could not be let run.
        case resume
    }

    /// What became of the tool that a failed start had begun.
    public enum Ending: Sendable, Equatable {
        /// No tool was started.
        case nothingStarted
        /// The tool was started paused, ran nothing, and is confirmed gone with its group.
        case confirmedGone
        /// The tool was started paused and told to end, but that it is gone could not be confirmed.
        case notConfirmed
    }

    public struct Failure: Error, Sendable, Equatable {
        public let step: Step
        public let ending: Ending
        /// Whether anything stands under the record's name after the failed start. The place is looked at
        /// once the start has failed and everything it does about that is done, and this says what was found
        /// there then; it is never worked out from what the start believes it saved or removed. Something
        /// that cannot be looked at counts as there.
        ///
        /// A record that this start saved is removed again only when the tool is confirmed gone. When the tool
        /// could not be confirmed gone and its record had not been saved, saving it is tried a second time, so
        /// that a later start can still find the tool. False together with `ending == .notConfirmed` therefore
        /// means that a tool may still be there of which nothing on disk speaks: only the lock that is still
        /// held keeps another login from starting beside it.
        public let recordRemains: Bool

        public init(step: Step, ending: Ending, recordRemains: Bool) {
            self.step = step
            self.ending = ending
            self.recordRemains = recordRemains
        }

        /// The failure to show for this, or nil when the start was called off and the tool is gone.
        public var shown: AccountLoginFailure? {
            if ending == .notConfirmed { return .stopUnconfirmed }
            switch step {
            case .tool, .lock, .earlierRecord, .toolChanged, .environment: return .notSafe
            case .launch, .record, .resume: return .couldNotStart
            case .calledOff: return nil
            }
        }
    }

    /// Starts the tool for this account's first login.
    ///
    /// - `identity` is the tool's file as it was identified; it is looked at once more here, and it is the
    ///   file that is run.
    /// - Claude Code takes the link relay's two paths and the attempt's own folder, which it starts in.
    ///   Codex takes neither and starts in the top folder.
    /// - `held` must be this login's hold of the lock, and `deps` the lock's own surroundings; the times a
    ///   stop may take come from there.
    /// - `env` and `parent` are what the tool's environment is built from.
    /// - `mayResume` is asked once, after the record is saved and immediately before the tool is let run.
    ///   On false the tool is killed as it is, having run nothing.
    /// - `output` gets what Codex says, piece by piece, from a thread of its own. What Codex says on its
    ///   second stream is read and thrown away. Claude Code is connected to nothing, so it delivers nothing.
    ///   Once the tool's end has arrived, and once a start has failed, nothing more is handed to `output`.
    ///   The tool's end and a stop of the tool both wait for a piece that `output` is being handed at that
    ///   moment, so `output` must not wait for either of them.
    /// - `ended` gets the tool's end, once, from a background thread, and only for a tool that was started.
    ///   It may arrive before this function returns, but it never runs on the thread that is inside this
    ///   function: an end that came while the start was still being decided is handed on from a thread that
    ///   is started for it.
    ///
    /// The call waits while a tool that may not run is being stopped, so it does not belong on the main
    /// thread.
    public static func start(
        _ ref: AccountRef, cli identity: CLIIdentity, relay: AccountLoginEnvironment.Relay?, attemptFolder: URL?,
        holding held: AccountLoginLock.Held, lock deps: AccountLoginLock.Dependencies, env: PDEnvironment,
        parent: [String: String] = ProcessInfo.processInfo.environment,
        mayResume: @Sendable () -> Bool,
        output: @escaping @Sendable (Data) -> Void,
        ended: @escaping @Sendable (StreamedEnd) -> Void
    ) -> Result<Started, Failure> {
        start(ref, cli: identity, relay: relay, attemptFolder: attemptFolder, holding: held, lock: deps, env: env,
              parent: parent, mayResume: mayResume, output: output, ended: ended, launch: live)
    }

    // MARK: The start, step by step

    /// Everything one start hands over to be run.
    struct Order: Sendable {
        let program: String
        let arguments: [String]
        let environment: [String]
        let folder: String
        let output: StreamedOutput
        let errors: StreamedOutput
        let timing: StreamTiming
    }

    /// A tool that exists and has not run anything yet.
    struct Paused: Sendable {
        let pid: pid_t
        let group: pid_t
        /// Lets the tool run. False when that could not be done.
        let resume: @Sendable () -> Bool
        /// Ends the tool and its group. True when both are confirmed gone.
        let stop: @Sendable () -> Bool
    }

    /// Starts what an order names, paused. Only tests put something else in its place.
    typealias Launch = @Sendable (Order, @escaping @Sendable (StreamedEnd) -> Void) -> Result<Paused, StreamFailure>

    static let live: Launch = { order, ended in
        Subprocess.stream(order.program, order.arguments, environment: order.environment,
                          workingFolder: order.folder, output: order.output, errors: order.errors,
                          timing: order.timing, ended: ended)
            .map { child in
                Paused(pid: child.pid, group: child.group, resume: { child.resume() }, stop: { child.stop() })
            }
    }

    static func start(
        _ ref: AccountRef, cli identity: CLIIdentity, relay: AccountLoginEnvironment.Relay?, attemptFolder: URL?,
        holding held: AccountLoginLock.Held, lock deps: AccountLoginLock.Dependencies, env: PDEnvironment,
        parent: [String: String],
        mayResume: @Sendable () -> Bool,
        output: @escaping @Sendable (Data) -> Void,
        ended: @escaping @Sendable (StreamedEnd) -> Void,
        launch: Launch
    ) -> Result<Started, Failure> {
        // Only Claude Code and Codex have a login inside Ornetic.
        guard let arguments = arguments(for: ref.tool) else { return refused(.tool, deps) }
        // The lock must be held, and held for a login: the record below belongs to that hold.
        guard held.isHeld, held.purpose == .attempt else { return refused(.lock, deps) }
        // A record that is already there speaks of another tool. Saving over it would lose that tool.
        guard AccountLoginLock.readRecord(deps) == .absent else { return refused(.earlierRecord, deps) }
        // The file must still be the one that was identified. It is the file that is run below.
        let program = identity.realPath
        guard program.hasPrefix("/"),
              AccountLoginProbe.cliUnchanged(identity, at: URL(fileURLWithPath: program, isDirectory: false))
        else { return refused(.toolChanged, deps) }
        guard let folder = folder(for: ref.tool, attemptFolder),
              let built = AccountLoginEnvironment.build(for: ref, relay: relay, env, parent: parent)
        else { return refused(.environment, deps) }

        let gate = Gate(output: output, ended: ended)
        // Codex shows its code where it prints, so that stream is read; its second stream is read and thrown
        // away. Claude Code hands its link to the relay, so it is connected to nothing at all.
        let reads = ref.tool == .codex
        let order = Order(program: program, arguments: arguments, environment: built.list, folder: folder,
                          output: reads ? .pieces { gate.piece($0) } : .nullDevice,
                          errors: reads ? .discarded : .nullDevice,
                          timing: StreamTiming(grace: deps.grace, confirm: deps.confirmLimit))
        guard case .success(let paused) = launch(order, { gate.end($0) }) else {
            gate.settle(started: false)
            return refused(.launch, deps)
        }

        // The tool exists and is paused. Its record is saved before it runs anything.
        let record = AccountLoginLock.record(tool: ref.tool, pid: paused.pid, group: paused.group, deps)
        guard let record, AccountLoginLock.save(record, holding: held, deps) else {
            return .failure(undone(.record, paused, gate, holding: held, deps, whenNotConfirmed: {
                // The tool may still be there and nothing on disk speaks of it. The record is made, unless it
                // already was, and saving it is tried once more.
                guard let again = record
                    ?? AccountLoginLock.record(tool: ref.tool, pid: paused.pid, group: paused.group, deps)
                else { return }
                _ = AccountLoginLock.save(again, holding: held, deps)
            }))
        }
        // The last moment at which the tool can still be kept from running.
        guard mayResume() else { return .failure(undone(.calledOff, paused, gate, holding: held, deps)) }
        guard paused.resume() else { return .failure(undone(.resume, paused, gate, holding: held, deps)) }
        gate.settle(started: true)
        return .success(Started(pid: paused.pid, group: paused.group, started: record.startTime, stop: paused.stop))
    }

    /// The fixed arguments for a tool, or nil for a tool that has no login inside Ornetic.
    private static func arguments(for tool: Identity.Tool) -> [String]? {
        switch tool {
        case .claude: LoginArguments.claudeCode
        case .codex: LoginArguments.codex
        case .grok, .antigravity: nil
        }
    }

    /// The folder a tool starts in, or nil when what was given does not fit the tool: Claude Code starts in
    /// the attempt's own folder and must be given one, Codex starts in the top folder and must be given none.
    private static func folder(for tool: Identity.Tool, _ attemptFolder: URL?) -> String? {
        switch tool {
        case .claude:
            guard let attemptFolder, attemptFolder.isFileURL, attemptFolder.path.hasPrefix("/") else { return nil }
            return attemptFolder.path
        case .codex:
            return attemptFolder == nil ? "/" : nil
        case .grok, .antigravity:
            return nil
        }
    }

    /// The failure of a start that began no tool.
    private static func refused(_ step: Step, _ deps: AccountLoginLock.Dependencies) -> Result<Started, Failure> {
        .failure(Failure(step: step, ending: .nothingStarted, recordRemains: remains(deps)))
    }

    /// Whether anything stands under the record's name, found out by looking there now. Something that cannot
    /// be looked at counts as there.
    private static func remains(_ deps: AccountLoginLock.Dependencies) -> Bool {
        AccountLoginLock.readRecord(deps) != .absent
    }

    /// Ends a tool that is still paused and takes back what this start saved. The record goes only when the
    /// tool is confirmed gone with its group; otherwise it stays, so that the tool can still be found.
    /// `whenNotConfirmed` runs when the tool could not be confirmed gone, before the place of the record is
    /// looked at: what the failure says of the record is what is there after it.
    private static func undone(_ step: Step, _ paused: Paused, _ gate: Gate,
                               holding held: AccountLoginLock.Held, _ deps: AccountLoginLock.Dependencies,
                               whenNotConfirmed: () -> Void = {}) -> Failure {
        gate.settle(started: false)
        guard paused.stop() else {
            whenNotConfirmed()
            return Failure(step: step, ending: .notConfirmed, recordRemains: remains(deps))
        }
        _ = AccountLoginLock.removeRecord(holding: held, deps)
        return Failure(step: step, ending: .confirmedGone, recordRemains: remains(deps))
    }

    /// Stands between the tool and the caller. Pieces pass unless the start has failed or the tool's end has
    /// arrived: the end is remembered, and whatever comes after it is dropped. The stream that reads the tool
    /// hands over nothing after its end by itself; the gate keeps to the same rule whatever stands in that
    /// stream's place.
    ///
    /// An end that comes while the start is still being decided is kept: it is handed on for a tool that was
    /// started, and dropped for one that was not. A kept end is handed on from a thread started for it, because
    /// the thread that decides the start is still inside it and must not find itself in the caller's `ended`.
    /// It is a thread of its own and not a shared queue, so the end does not wait behind other work.
    private final class Gate: @unchecked Sendable {   // every `var` is read and written only while holding `lock`
        private let lock = NSLock()
        private var started: Bool?
        private var early: StreamedEnd?
        /// True from the moment the tool's end arrived, whether it was handed on, kept or dropped.
        private var over = false
        private let output: @Sendable (Data) -> Void
        private let ended: @Sendable (StreamedEnd) -> Void

        init(output: @escaping @Sendable (Data) -> Void, ended: @escaping @Sendable (StreamedEnd) -> Void) {
            self.output = output
            self.ended = ended
        }

        func piece(_ data: Data) {
            lock.lock()
            let pass = started != false && !over
            lock.unlock()
            if pass { output(data) }
        }

        func end(_ end: StreamedEnd) {
            lock.lock()
            // Only the first end counts; there is one tool and it ends once.
            guard !over else {
                lock.unlock()
                return
            }
            over = true
            guard let started else {
                early = end
                lock.unlock()
                return
            }
            lock.unlock()
            if started { ended(end) }
        }

        func settle(started decided: Bool) {
            lock.lock()
            started = decided
            let kept = early
            early = nil
            lock.unlock()
            guard decided, let kept else { return }
            let handOn = ended
            Thread.detachNewThread { handOn(kept) }
        }
    }
}
