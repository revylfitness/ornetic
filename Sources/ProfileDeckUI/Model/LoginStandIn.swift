import Foundation
import ProfileKit
import DeckPresenter

/// The login's parts for demo data and the UI test program.
///
/// Nothing here starts a process, opens a browser, asks the Keychain, makes a lock file or reads the app's data
/// folder. Every answer comes from the values below and from what the model's last load found; the switch in
/// Settings alone is, unless a value below says otherwise, the one the model has saved. `set` changes the
/// values, and each answer is looked up at the moment it is asked for. The one exception is the list of what works
/// inside Ornetic, which the parts take once, when they are built.
public final class LoginStandIn: @unchecked Sendable {   // every stored value is touched only while holding `guardian`
    /// The answers the parts give.
    public struct Answers: Sendable {
        /// What the login check finds, per account. An account that is not named here is answered from the last
        /// load: one whose row offers Log In has no login, and every other one has a login.
        public var evidence: [String: AccountLoginProbe.Evidence] = [:]
        /// The switch in Settings. Nil gives what the model's saved settings say, so demo data follows the switch
        /// the person sees. A test that needs one answer whatever is saved gives it here.
        public var switchOn: Bool?
        /// What works inside Ornetic. The parts take this once, when they are built.
        public var capabilities: AccountLoginCapabilities = .none
        /// What this Mac is like.
        public var machine = AccountLoginCapabilities.Machine(macOSMajor: nil, browser: nil, browserMajor: nil)
        /// The login lock's answer to a press. Nil gives the lock, with a hold that starts nothing.
        public var lock: AccountLoginTake?
        /// The login lock's answer to Remove Account. Nil gives the lock, unless a press was given the lock and
        /// has not given it back: then the answer is that the lock is in use here, for a decision or for an attempt.
        public var removalLock: AccountLoginTake?
        /// The account check's answer. Nil compares the reference a press carries with the one from the last load.
        public var target: AccountLoginProbe.Target?
        /// The tool that is found, whichever tool is asked for. Nil finds none.
        public var cli: CLIIdentity? = LoginStandIn.tool
        /// Whether the tool is still the file that was found.
        public var cliUnchanged = true
        /// Opens the link relay. Nil opens none.
        public var openRelay: AccountLoginRelay.Opener?
        /// Opens the browser window. Nil opens none.
        public var openBrowser: (@MainActor (URL, @escaping @MainActor () -> Void) -> AccountLoginBrowser?)?
        /// Takes the work that would wait elsewhere, to run it when it chooses. Nil runs each piece at once, where
        /// it is asked for.
        public var offMain: (@Sendable (@escaping @Sendable () -> Void) -> Void)?

        public init() {}
    }

    /// The tool the stand-in finds. No file is behind it.
    public static let tool = CLIIdentity(realPath: "/stand-in/tool", device: 0, inode: 0, size: 0, modifiedSeconds: 0,
                                         modifiedNanoseconds: 0, sha256: String(repeating: "0", count: 64))

    private let guardian = NSLock()
    private var held = Answers()
    private var references: [String: AccountRef] = [:]
    private var noLogin: Set<String> = []
    /// Each lock that a press was given and has not given back, with what it is held for now.
    private var out: [UInt64: AccountLoginLock.Purpose] = [:]
    private var given: UInt64 = 0

    public init() {}

    /// The answers as they are now.
    public var answers: Answers { guardian.withLock { held } }

    /// Changes the answers. The next question is answered from the changed values.
    public func set(_ change: (inout Answers) -> Void) {
        guardian.withLock { change(&held) }
    }

    /// What the model's newest load found: each account's reference, and the accounts whose row offers Log In.
    func loaded(references: [String: AccountRef], noLogin: Set<String>) {
        guardian.withLock {
            self.references = references
            self.noLogin = noLogin
        }
    }

    /// A lock that was given, and under which nothing can be started.
    static var idleHold: AccountLoginHold {
        AccountLoginHold(
            turnIntoAttempt: { true },
            start: { _ in .failure(AccountLoginRunner.Failure(step: .launch, ending: .nothingStarted, recordRemains: false)) },
            removeRecord: { true },
            release: {})
    }

    /// The lock for a press. A lock that is given is remembered until it is given back, and so is its turning
    /// into an attempt's lock, so that Remove Account can be told the lock is in use, as the real lock tells it.
    func take() -> AccountLoginTake {
        guardian.withLock {
            let answer = held.lock ?? .taken(Self.idleHold)
            guard case .taken(let hold) = answer else { return answer }
            given += 1
            let number = given
            out[number] = .decision
            var noted = hold
            noted.turnIntoAttempt = {
                let turned = hold.turnIntoAttempt()
                if turned { self.guardian.withLock { if self.out[number] != nil { self.out[number] = .attempt } } }
                return turned
            }
            // The lock counts as given back only once its own giving back has returned.
            noted.release = {
                hold.release()
                self.guardian.withLock { self.out[number] = nil }
            }
            return .taken(noted)
        }
    }

    /// The lock for Remove Account. An answer that was told is the answer. Without one, a lock that a press was
    /// given and has not given back is in use here: for an attempt if any such lock was turned into one, and for
    /// a decision otherwise. Only when no such lock is out is the lock given.
    func removalTake() -> AccountLoginTake {
        guardian.withLock {
            if let told = held.removalLock { return told }
            if out.values.contains(.attempt) { return .heldHere(.attempt) }
            if !out.isEmpty { return .heldHere(.decision) }
            return .taken(Self.idleHold)
        }
    }

    func target(_ ref: AccountRef) -> AccountLoginProbe.Target { reading(ref).target }

    /// The account check and the login check in one. Only an account that is still the same has anything to say
    /// about its login.
    func reading(_ ref: AccountRef) -> AccountLoginProbe.Reading {
        guardian.withLock {
            let target = held.target ?? (references[ref.slug] == ref ? .same : .changed)
            guard target == .same else { return AccountLoginProbe.Reading(target: target, evidence: nil) }
            let found = held.evidence[ref.slug] ?? AccountLoginProbe.Evidence(
                keychain: noLogin.contains(ref.slug) ? .notThere : .there, file: .notThere, settings: .plain)
            return AccountLoginProbe.Reading(target: target, evidence: found)
        }
    }

    /// The coordinator's parts. Work that would wait elsewhere runs at once, where it is asked for, so a press has
    /// been dealt with by the time it returns; only answers that name someone to take that work change this. The
    /// four things only the app can do are handed in, and so is the saved setting of the switch, which is asked
    /// for each time the answers leave the switch open.
    func parts(savedSwitch: @escaping @MainActor () -> Bool,
               showWindow: @escaping @MainActor (String, @escaping @MainActor () -> Void) -> Void,
               closeWindow: @escaping @MainActor () -> Void,
               openTerminal: @escaping @MainActor (AccountLoginTerminal) -> Void,
               showRefusal: @escaping @MainActor (String) -> Void) -> AccountLoginDeps {
        var parts = AccountLoginDeps.refusing
        parts.offMain = { job in
            if let keep = self.answers.offMain { keep(job) } else { job() }
        }
        parts.onMain = { job in
            if Thread.isMainThread {
                MainActor.assumeIsolated { job() }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { job() } }
            }
        }
        parts.takeLock = { self.take() }
        parts.target = { self.target($0) }
        parts.reading = { self.reading($0) }
        parts.cli = { _ in self.answers.cli }
        parts.cliUnchanged = { _, _ in self.answers.cliUnchanged }
        parts.switchOn = { self.answers.switchOn ?? savedSwitch() }
        parts.machine = { self.answers.machine }
        parts.capabilities = answers.capabilities
        parts.openRelay = { current, result in self.answers.openRelay?(current, result) }
        parts.openBrowser = { address, closed in self.answers.openBrowser?(address, closed) }
        parts.showWindow = showWindow
        parts.closeWindow = closeWindow
        parts.openTerminal = openTerminal
        parts.showRefusal = showRefusal
        return parts
    }
}
