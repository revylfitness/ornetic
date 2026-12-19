import AppKit
import Darwin
import Dispatch
import Foundation
import ProfileKit
import DeckPresenter

/// Reads what the in-app login is bound to on this Mac: the macOS version and the default browser.
///
/// The default browser is the app macOS would open a web address with. Its identifier and its version are read
/// from the app's own information file each time, so a browser that was updated while Ornetic runs is seen.
/// Whatever cannot be read, or does not agree, leaves both browser fields empty: half a browser is never
/// reported. The two addresses below are only asked about; nothing is ever fetched from them.
public enum AccountLoginMachine {
    /// The address whose handler counts as the default browser.
    static let secureAddress = "https://example.com/"
    /// The same address without encryption. Its handler must be the same app.
    static let plainAddress = "http://example.com/"

    /// The questions a reading asks. The app uses `live`; tests put their own in its place.
    struct Lookups: Sendable {
        /// The major version of macOS.
        var macOSMajor: @Sendable () -> Int
        /// The app macOS would open an address with, or nil when there is none.
        var handler: @Sendable (URL) -> URL?
        /// An app's bundle identifier, or nil when it cannot be read.
        var identifier: @Sendable (_ app: URL) -> String?
        /// An app's version as it shows it, or nil when it cannot be read.
        var version: @Sendable (_ app: URL) -> String?

        /// The real questions. None of them needs the main thread.
        static let live = Lookups(
            macOSMajor: { ProcessInfo.processInfo.operatingSystemVersion.majorVersion },
            handler: { NSWorkspace.shared.urlForApplication(toOpen: $0) },
            identifier: { AccountLoginMachine.info(of: $0, "CFBundleIdentifier") },
            version: { AccountLoginMachine.info(of: $0, "CFBundleShortVersionString") })
    }

    /// This Mac's facts, read now. It may be called on any thread.
    public static func read() -> AccountLoginCapabilities.Machine {
        read(.live)
    }

    static func read(_ lookups: Lookups) -> AccountLoginCapabilities.Machine {
        let major = lookups.macOSMajor()
        let browser = browser(lookups)
        return AccountLoginCapabilities.Machine(macOSMajor: major > 0 ? major : nil,
                                                browser: browser?.identifier, browserMajor: browser?.major)
    }

    /// The default browser, or nil unless all of it is known: one and the same app opens both addresses, and
    /// that app names its identifier and a version that starts with a number.
    private static func browser(_ lookups: Lookups) -> (identifier: String, major: Int)? {
        guard let secure = URL(string: secureAddress), let plain = URL(string: plainAddress),
              let app = lookups.handler(secure), let other = lookups.handler(plain),
              app.isFileURL, other.isFileURL, app.standardizedFileURL.path == other.standardizedFileURL.path,
              let identifier = lookups.identifier(app), !identifier.isEmpty,
              let version = lookups.version(app), let major = major(of: version)
        else { return nil }
        return (identifier, major)
    }

    /// The first number of a version: everything before the first dot, when that is digits only and a number
    /// small enough to hold. `27.2` gives 27; `v27`, ` 27`, `27a.1` and an empty text give nothing.
    static func major(of version: String) -> Int? {
        guard let first = version.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first,
              !first.isEmpty, first.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") })
        else { return nil }
        return Int(first)
    }

    /// One text value from an app's information file, read from the disk now and not from anything remembered.
    static func info(of app: URL, _ key: String) -> String? {
        let file = app.appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        guard let data = try? Data(contentsOf: file),
              let list = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let values = list as? [String: Any]
        else { return nil }
        return values[key] as? String
    }
}

extension AccountLoginDeps {
    /// What only the app itself can supply: its Settings switch, its login window, the window the browser
    /// window belongs to, its Terminal launch and its alert.
    public struct Surface: Sendable {
        /// The Settings switch "Log in inside Ornetic".
        public var switchOn: @MainActor () -> Bool
        /// Shows the login window with a title. The second value is called when the person closes that window
        /// themselves.
        public var showWindow: @MainActor (String, @escaping @MainActor () -> Void) -> Void
        /// Closes the login window.
        public var closeWindow: @MainActor () -> Void
        /// The window the browser window belongs to, asked at the moment the browser window is opened. Nil
        /// when there is none, and then no browser window is opened.
        public var anchor: @MainActor () -> NSWindow?
        /// Opens Terminal, and shows its own errors.
        public var openTerminal: @MainActor (AccountLoginTerminal) -> Void
        /// Shows one sentence saying why nothing was started.
        public var showRefusal: @MainActor (String) -> Void

        public init(switchOn: @escaping @MainActor () -> Bool,
                    showWindow: @escaping @MainActor (String, @escaping @MainActor () -> Void) -> Void,
                    closeWindow: @escaping @MainActor () -> Void,
                    anchor: @escaping @MainActor () -> NSWindow?,
                    openTerminal: @escaping @MainActor (AccountLoginTerminal) -> Void,
                    showRefusal: @escaping @MainActor (String) -> Void) {
            self.switchOn = switchOn
            self.showWindow = showWindow
            self.closeWindow = closeWindow
            self.anchor = anchor
            self.openTerminal = openTerminal
            self.showRefusal = showRefusal
        }
    }

    /// The real parts for one app: the lock, the account check and the tool start work in `env`, the relay uses
    /// the helper inside the app's own bundle, the browser window is the system's private one, and the rest is
    /// what the app supplies. Building them starts nothing.
    @MainActor
    public static func live(_ env: PDEnvironment, _ surface: Surface) -> AccountLoginDeps {
        live(env, surface, program: ownProgram)
    }

    /// The program this app is running as. The real parts look for the link helper beside it, and the check of
    /// a built app asks about the same place, so the two cannot come apart.
    static var ownProgram: URL? { Bundle.main.executableURL }

    /// The same for a program at a given place: the link helper is the one inside the app that program sits
    /// in. The app names its own program; a test names a file in a folder of its own.
    @MainActor
    static func live(_ env: PDEnvironment, _ surface: Surface, program: URL?) -> AccountLoginDeps {
        let capabilities = AccountLoginCapabilities.builtIn
        let helper = AccountLoginRelayServer.helper(for: program)
        return assemble(
            env: env,
            parent: { ProcessInfo.processInfo.environment },
            probe: .live(env),
            lock: .live(env),
            launch: AccountLoginRunner.live,
            capabilities: capabilities,
            machine: { AccountLoginMachine.read() },
            openRelay: relayOpener(capabilities, helper: helper),
            openBrowser: { address, closed in
                SystemAuthSession.open(address, anchor: surface.anchor, closed: closed)
            },
            surface: surface)
    }

    /// Puts the parts together. `live` chooses the real ones; tests hand over stand-ins of the same kinds.
    /// `parent` is asked for the app's own environment each time a tool is started.
    static func assemble(env: PDEnvironment,
                         parent: @escaping @Sendable () -> [String: String],
                         probe: AccountLoginProbe.Dependencies,
                         lock: AccountLoginLock.Dependencies,
                         launch: @escaping AccountLoginRunner.Launch,
                         capabilities: AccountLoginCapabilities,
                         machine: @escaping @Sendable () -> AccountLoginCapabilities.Machine,
                         openRelay: @escaping AccountLoginRelay.Opener,
                         openBrowser: @escaping @MainActor (URL, @escaping @MainActor () -> Void)
                             -> AccountLoginBrowser?,
                         surface: Surface) -> AccountLoginDeps {
        AccountLoginDeps(
            offMain: { job in DispatchQueue.global(qos: .userInitiated).async(execute: job) },
            onMain: { job in DispatchQueue.main.async { MainActor.assumeIsolated { job() } } },
            now: { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 },
            after: { seconds, job in
                let item = DispatchWorkItem { MainActor.assumeIsolated { job() } }
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
                return AccountLoginTimer(cancel: { item.cancel() })
            },
            takeLock: {
                take(AccountLoginLock.take(for: .decision, lock)) { held in
                    hold(held, env: env, parent: parent, lock: lock, launch: launch)
                }
            },
            target: { AccountLoginProbe.check($0, probe) },
            reading: { AccountLoginProbe.reading($0, probe) },
            cli: { AccountLoginProbe.cliIdentity(for: $0, probe) },
            cliUnchanged: { AccountLoginProbe.cliUnchanged($0, for: $1, probe) },
            switchOn: surface.switchOn,
            machine: machine,
            capabilities: capabilities,
            openRelay: openRelay,
            openBrowser: openBrowser,
            showWindow: surface.showWindow,
            closeWindow: surface.closeWindow,
            openTerminal: surface.openTerminal,
            showRefusal: surface.showRefusal)
    }

    /// The lock's answer as the coordinator takes it: a lock that was given becomes a hold, and every other
    /// answer stays what it is.
    static func take(_ answer: AccountLoginLock.Outcome,
                     hold: (AccountLoginLock.Held) -> AccountLoginHold) -> AccountLoginTake {
        switch answer {
        case .taken(let held): .taken(hold(held))
        case .heldHere(let purpose): .heldHere(purpose)
        case .anotherCopy: .anotherCopy
        case .leftoverProcess: .leftoverProcess
        case .damagedRecord: .damagedRecord
        case .failed: .failed
        }
    }

    /// A lock that was given, with the four things the coordinator does under it. A tool started under it is
    /// reported with the start time its saved record holds, which is what the link relay compares against.
    static func hold(_ held: AccountLoginLock.Held, env: PDEnvironment,
                     parent: @escaping @Sendable () -> [String: String],
                     lock: AccountLoginLock.Dependencies,
                     launch: @escaping AccountLoginRunner.Launch) -> AccountLoginHold {
        AccountLoginHold(
            turnIntoAttempt: { held.turnIntoAttempt() },
            start: { order in
                AccountLoginRunner.start(order.ref, cli: order.cli, relay: order.relay,
                                         attemptFolder: order.attemptFolder, holding: held, lock: lock, env: env,
                                         parent: parent(), mayResume: order.mayResume, output: order.output,
                                         ended: order.ended, launch: launch)
                    .map { started in
                        AccountLoginRunning(
                            tool: AccountLoginRelayServer.Tool(pid: started.pid, group: started.group,
                                                               started: started.started),
                            stop: started.stop)
                    }
            },
            removeRecord: { AccountLoginLock.removeRecord(holding: held, lock) },
            release: { held.release() })
    }

    /// The one link policy the list names for Claude Code. Nil when the list names none, or names two that
    /// differ: one relay checks links against one policy, so there must be exactly one to choose.
    static func linkPolicy(in capabilities: AccountLoginCapabilities) -> AccountLoginLinkPolicy? {
        var found: Set<AccountLoginLinkPolicy> = []
        for cli in capabilities.clis {
            if case .claudeLink(let policy) = cli.route { found.insert(policy) }
        }
        return found.count == 1 ? found.first : nil
    }

    /// What the real relay is opened with: the helper and the list's one link policy. Nil without that policy.
    static func relayParts(_ capabilities: AccountLoginCapabilities,
                           helper: URL?) -> AccountLoginRelayServer.Dependencies? {
        linkPolicy(in: capabilities).map { .live(helper: helper, policy: $0) }
    }

    /// Opens the real relay, or nothing at all when the list gives no single link policy.
    static func relayOpener(_ capabilities: AccountLoginCapabilities, helper: URL?) -> AccountLoginRelay.Opener {
        guard let parts = relayParts(capabilities, helper: helper) else { return { _, _ in nil } }
        return AccountLoginRelayServer.opener(parts)
    }
}
