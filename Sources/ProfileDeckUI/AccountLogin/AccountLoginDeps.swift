import Darwin
import Dispatch
import Foundation
import ProfileKit
import DeckPresenter

/// A timer that has been set. Calling `cancel` keeps it from firing; calling it again, or after it fired, does nothing.
public struct AccountLoginTimer: Sendable {
    public var cancel: @MainActor () -> Void

    public init(cancel: @escaping @MainActor () -> Void) {
        self.cancel = cancel
    }
}

/// The browser window of one login, once macOS has shown it.
public struct AccountLoginBrowser: Sendable {
    /// Closes the window. Stands for cancelling the system's login session.
    public var close: @MainActor () -> Void

    public init(close: @escaping @MainActor () -> Void) {
        self.close = close
    }
}

/// What the Terminal part is asked to open.
public enum AccountLoginTerminal: Sendable, Equatable {
    /// A login through the login script and its gate: the account as it was checked, its name for the Terminal
    /// title, the tool that was identified, and the state the decision saw. The part that opens Terminal adds the
    /// tool's own words; this value carries none. A build whose tool Ornetic has not checked takes this road too,
    /// because the decision table gives the same answer for it.
    case login(ref: AccountRef, name: String, cli: CLIIdentity, agreed: AccountLoginState)
    /// The plain launch Antigravity gets, exactly as before in-app logins existed.
    case plain(ref: AccountRef, name: String)
}

/// What a tool start needs besides the lock it is started under.
public struct AccountLoginLaunch: Sendable {
    public var ref: AccountRef
    public var cli: CLIIdentity
    /// Where the tool finds the link helper; nil for the tool that shows a code instead.
    public var relay: AccountLoginEnvironment.Relay?
    /// The folder this attempt made for the helper, if it made one.
    public var attemptFolder: URL?
    /// Asked once, immediately before the paused tool is let go. False ends it having run nothing.
    public var mayResume: @Sendable () -> Bool
    /// Pieces of what the tool says, from a thread of the runner's.
    public var output: @Sendable (Data) -> Void
    /// The tool's end, once, from a thread of the runner's.
    public var ended: @Sendable (StreamedEnd) -> Void

    public init(ref: AccountRef, cli: CLIIdentity, relay: AccountLoginEnvironment.Relay?, attemptFolder: URL?,
                mayResume: @escaping @Sendable () -> Bool, output: @escaping @Sendable (Data) -> Void,
                ended: @escaping @Sendable (StreamedEnd) -> Void) {
        self.ref = ref
        self.cli = cli
        self.relay = relay
        self.attemptFolder = attemptFolder
        self.mayResume = mayResume
        self.output = output
        self.ended = ended
    }
}

/// A tool that was started.
public struct AccountLoginRunning: Sendable {
    /// The process, its group and its start time, as the record holds them. The link relay is told this.
    public var tool: AccountLoginRelayServer.Tool
    /// Ends the tool and waits for its group to be empty. True when that is confirmed. Stands for
    /// `AccountLoginRunner.Started.stop`; it waits, so it is called off the main thread.
    public var stop: @Sendable () -> Bool

    public init(tool: AccountLoginRelayServer.Tool, stop: @escaping @Sendable () -> Bool) {
        self.tool = tool
        self.stop = stop
    }
}

/// The login lock while this app holds it. The real one wraps `AccountLoginLock.Held`, which a stand-in never needs.
public struct AccountLoginHold: Sendable {
    /// Turns the decision's lock into the attempt's. Stands for `AccountLoginLock.Held.turnIntoAttempt()`.
    public var turnIntoAttempt: @Sendable () -> Bool
    /// Starts the tool under this lock. Stands for `AccountLoginRunner.start(_:cli:relay:attemptFolder:holding:…)`.
    /// It waits, so it is called off the main thread.
    public var start: @Sendable (AccountLoginLaunch) -> Result<AccountLoginRunning, AccountLoginRunner.Failure>
    /// Deletes the record of the started tool. Stands for `AccountLoginLock.removeRecord(holding:_:)`.
    public var removeRecord: @Sendable () -> Bool
    /// Gives the lock back. Stands for `AccountLoginLock.Held.release()`.
    public var release: @Sendable () -> Void

    public init(turnIntoAttempt: @escaping @Sendable () -> Bool,
                start: @escaping @Sendable (AccountLoginLaunch) -> Result<AccountLoginRunning, AccountLoginRunner.Failure>,
                removeRecord: @escaping @Sendable () -> Bool,
                release: @escaping @Sendable () -> Void) {
        self.turnIntoAttempt = turnIntoAttempt
        self.start = start
        self.removeRecord = removeRecord
        self.release = release
    }
}

/// The answer to asking for the login lock without waiting.
public enum AccountLoginTake: Sendable {
    case taken(AccountLoginHold)
    /// This app already holds it, for the purpose named.
    case heldHere(AccountLoginLock.Purpose)
    case anotherCopy
    case leftoverProcess
    case damagedRecord
    case failed
}

/// Every outside part the login coordinator uses. The app gives the real ones; tests, the UI test mode and demo
/// data give stand-ins. Nothing here starts anything by being built.
public struct AccountLoginDeps: Sendable {
    /// Runs blocking work away from the main thread. Stands for `DispatchQueue.global(qos: .userInitiated).async`.
    public var offMain: @Sendable (@escaping @Sendable () -> Void) -> Void
    /// Brings an answer back to the main thread, later and in the order asked. Stands for `DispatchQueue.main.async`.
    public var onMain: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void
    /// Seconds on a clock that keeps running while the Mac sleeps. Stands for
    /// `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)`.
    public var now: @MainActor () -> TimeInterval
    /// Calls back on the main thread after so many seconds unless called off. Stands for
    /// `DispatchQueue.main.asyncAfter` with a work item. It may fire late after sleep; the coordinator reads `now`
    /// again whenever it fires and whenever the Mac wakes.
    public var after: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> AccountLoginTimer
    /// Asks for the lock for one decision, without waiting. Stands for `AccountLoginLock.take(for: .decision, _:)`.
    public var takeLock: @Sendable () -> AccountLoginTake
    /// Whether the account is still the one the reference names. Stands for `AccountLoginProbe.check(_:_:)`.
    public var target: @Sendable (AccountRef) -> AccountLoginProbe.Target
    /// The same check plus whether a login is there. Stands for `AccountLoginProbe.reading(_:_:)`. It only asks
    /// whether entries exist; it never reads one.
    public var reading: @Sendable (AccountRef) -> AccountLoginProbe.Reading
    /// Finds the tool's program and says exactly which file it is, without running it. Stands for
    /// `AccountLoginProbe.cliIdentity(for:_:)`.
    public var cli: @Sendable (Identity.Tool) -> CLIIdentity?
    /// Whether the tool's program is still that file. Stands for `AccountLoginProbe.cliUnchanged(_:for:_:)`.
    public var cliUnchanged: @Sendable (CLIIdentity, Identity.Tool) -> Bool
    /// The Settings switch "Log in inside Ornetic". Stands for reading `AppSettings`.
    public var switchOn: @MainActor () -> Bool
    /// The macOS version and the default browser. Stands for `ProcessInfo.processInfo.operatingSystemVersion` and
    /// `NSWorkspace.shared.urlForApplication(toOpen:)` with that app's version.
    public var machine: @Sendable () -> AccountLoginCapabilities.Machine
    /// Which tool builds and which windows the in-app login was checked with. Stands for
    /// `AccountLoginCapabilities.builtIn`.
    public var capabilities: AccountLoginCapabilities
    /// Opens the link relay for one attempt. Stands for `AccountLoginRelayServer.opener(_:)`.
    public var openRelay: AccountLoginRelay.Opener
    /// Shows the browser window on an address. Nil when macOS could not show it. The second value is called once
    /// if the person closes the window, or macOS ends it, after it appeared. Stands for creating an
    /// instance of the system login session, whose `start()` answers false when nothing was shown and whose completion
    /// means the window is gone.
    public var openBrowser: @MainActor (URL, @escaping @MainActor () -> Void) -> AccountLoginBrowser?
    /// Shows the login window with a title. The second value is called when the person closes that window
    /// themselves. Stands for the login window host, a later piece.
    public var showWindow: @MainActor (String, @escaping @MainActor () -> Void) -> Void
    /// Closes the login window. Stands for the same host.
    public var closeWindow: @MainActor () -> Void
    /// Opens Terminal. It shows its own errors, as the app does today. Stands for `Launcher.openLogin(_:env:…)`
    /// for a login and `SystemActions.logIn(_:env:terminal:)` for the plain launch.
    public var openTerminal: @MainActor (AccountLoginTerminal) -> Void
    /// Shows one sentence saying why nothing was started. Stands for the app's alert.
    public var showRefusal: @MainActor (String) -> Void

    public init(offMain: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void,
                onMain: @escaping @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void,
                now: @escaping @MainActor () -> TimeInterval,
                after: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> AccountLoginTimer,
                takeLock: @escaping @Sendable () -> AccountLoginTake,
                target: @escaping @Sendable (AccountRef) -> AccountLoginProbe.Target,
                reading: @escaping @Sendable (AccountRef) -> AccountLoginProbe.Reading,
                cli: @escaping @Sendable (Identity.Tool) -> CLIIdentity?,
                cliUnchanged: @escaping @Sendable (CLIIdentity, Identity.Tool) -> Bool,
                switchOn: @escaping @MainActor () -> Bool,
                machine: @escaping @Sendable () -> AccountLoginCapabilities.Machine,
                capabilities: AccountLoginCapabilities,
                openRelay: @escaping AccountLoginRelay.Opener,
                openBrowser: @escaping @MainActor (URL, @escaping @MainActor () -> Void) -> AccountLoginBrowser?,
                showWindow: @escaping @MainActor (String, @escaping @MainActor () -> Void) -> Void,
                closeWindow: @escaping @MainActor () -> Void,
                openTerminal: @escaping @MainActor (AccountLoginTerminal) -> Void,
                showRefusal: @escaping @MainActor (String) -> Void) {
        self.offMain = offMain
        self.onMain = onMain
        self.now = now
        self.after = after
        self.takeLock = takeLock
        self.target = target
        self.reading = reading
        self.cli = cli
        self.cliUnchanged = cliUnchanged
        self.switchOn = switchOn
        self.machine = machine
        self.capabilities = capabilities
        self.openRelay = openRelay
        self.openBrowser = openBrowser
        self.showWindow = showWindow
        self.closeWindow = closeWindow
        self.openTerminal = openTerminal
        self.showRefusal = showRefusal
    }

    /// Parts with which every press is refused as "not safe" and nothing else happens: the lock is never given,
    /// no account passes its check, no tool is found, no window opens and Terminal is never asked. A Debug build
    /// that fell through to live data uses these; the app replaces `showRefusal` with its alert.
    public static var refusing: AccountLoginDeps {
        AccountLoginDeps(
            offMain: { job in DispatchQueue.global(qos: .userInitiated).async(execute: job) },
            onMain: { job in DispatchQueue.main.async { MainActor.assumeIsolated { job() } } },
            now: { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 },
            after: { seconds, job in
                let item = DispatchWorkItem { MainActor.assumeIsolated { job() } }
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
                return AccountLoginTimer(cancel: { item.cancel() })
            },
            takeLock: { .failed },
            target: { _ in .unusable(.registryUnreadable) },
            reading: { _ in AccountLoginProbe.Reading(target: .unusable(.registryUnreadable), evidence: nil) },
            cli: { _ in nil },
            cliUnchanged: { _, _ in false },
            switchOn: { false },
            machine: { AccountLoginCapabilities.Machine(macOSMajor: nil, browser: nil, browserMajor: nil) },
            capabilities: .none,
            openRelay: { _, _ in nil },
            openBrowser: { _, _ in nil },
            showWindow: { _, _ in },
            closeWindow: {},
            openTerminal: { _ in },
            showRefusal: { _ in })
    }
}
