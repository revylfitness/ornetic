import AppKit
import Darwin
import Dispatch
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The real parts of a login inside Ornetic: what this Mac is read as, and how the lock, the account check, the
/// tool start, the link relay and the app's own windows are put together for the coordinator.
///
/// No real tool is run: the file that stands for one is the system's shell running a small script, or a start
/// that starts nothing. No stored login is read and the Keychain is never asked: the account check gets a
/// stand-in, and where the real one is used only the question that reads no store is asked. No browser window is
/// opened: the one test that reaches the system's login session gives it no window to belong to. Every folder is
/// temporary and removed afterwards, and only children a test started are ever ended.
@Suite struct AccountLoginLiveTests {
    typealias Machine = AccountLoginMachine
    typealias Facts = AccountLoginCapabilities.Machine
    typealias Deps = AccountLoginDeps
    typealias Lock = AccountLoginLock
    typealias Runner = AccountLoginRunner
    typealias Probe = AccountLoginProbe
    typealias Server = AccountLoginRelayServer
    typealias Kept = AccountLoginRunnerTests.Kept
    typealias Stage = AccountLoginRunnerTests.Stage
    typealias Fake = AccountLoginRunnerTests.Fake

    // MARK: Stand-ins

    /// Two apps that exist nowhere. Nothing is read from them: the questions about them are answered by the test.
    static let first = URL(fileURLWithPath: "/nowhere/First.app", isDirectory: true)
    static let second = URL(fileURLWithPath: "/nowhere/Second.app", isDirectory: true)

    static let safari = Facts(macOSMajor: 27, browser: "com.apple.Safari", browserMajor: 27)
    static let noBrowser = Facts(macOSMajor: 27, browser: nil, browserMajor: nil)

    struct Unreadable: Error {}

    /// The questions a reading asks, answered as given, with a note of each question.
    static func lookups(macOS: Int = 27, secure: URL? = first, plain: URL? = first,
                        identifier: String? = "com.apple.Safari", version: String? = "27.2",
                        asked: Kept<[String]> = Kept([])) -> Machine.Lookups {
        Machine.Lookups(
            macOSMajor: { macOS },
            handler: { address in
                asked.change { $0.append("handler \(address.absoluteString)") }
                return address.scheme == "https" ? secure : plain
            },
            identifier: { app in
                asked.change { $0.append("identifier \(app.path)") }
                return identifier
            },
            version: { app in
                asked.change { $0.append("version \(app.path)") }
                return version
            })
    }

    static func name(_ take: AccountLoginTake) -> String {
        switch take {
        case .taken: "taken"
        case .heldHere(let purpose): "heldHere(\(purpose.rawValue))"
        case .anotherCopy: "anotherCopy"
        case .leftoverProcess: "leftoverProcess"
        case .damagedRecord: "damagedRecord"
        case .failed: "failed"
        }
    }

    static func name(_ outcome: Lock.Outcome) -> String {
        switch outcome {
        case .taken: "taken"
        case .heldHere(let purpose): "heldHere(\(purpose.rawValue))"
        case .anotherCopy: "anotherCopy"
        case .leftoverProcess: "leftoverProcess"
        case .damagedRecord: "damagedRecord"
        case .failed: "failed"
        }
    }

    static func hold(of take: AccountLoginTake) -> AccountLoginHold? {
        if case .taken(let hold) = take { hold } else { nil }
    }

    static func running(_ result: Result<AccountLoginRunning, Runner.Failure>) -> AccountLoginRunning? {
        if case .success(let running) = result { running } else { nil }
    }

    static func failure(_ result: Result<AccountLoginRunning, Runner.Failure>) -> Runner.Failure? {
        if case .failure(let failure) = result { failure } else { nil }
    }

    /// The app's own parts, none of which does anything.
    static func quiet() -> Deps.Surface {
        Deps.Surface(switchOn: { false }, showWindow: { _, _ in }, closeWindow: {}, anchor: { nil },
                     openTerminal: { _ in }, showRefusal: { _ in })
    }

    /// The parts put together for one test's folders. What is not given is a stand-in that starts nothing, reads
    /// no account and opens nothing.
    static func parts(_ stage: Stage,
                      parent: (@Sendable () -> [String: String])? = nil,
                      probe: Probe.Dependencies? = nil,
                      lock: Lock.Dependencies? = nil,
                      launch: Runner.Launch? = nil,
                      capabilities: AccountLoginCapabilities = .none,
                      machine: @escaping @Sendable () -> Facts = { noBrowser },
                      openRelay: @escaping AccountLoginRelay.Opener = { _, _ in nil },
                      openBrowser: @escaping @MainActor (URL, @escaping @MainActor () -> Void) -> AccountLoginBrowser?
                          = { _, _ in nil },
                      surface: Deps.Surface? = nil) -> Deps {
        let own = stage.parent
        let data = stage.data
        return Deps.assemble(
            env: stage.env,
            parent: parent ?? { own },
            probe: probe ?? Probe.Dependencies(registry: { throw Unreadable() }, keychain: { _, _ in .notFound },
                                               owner: getuid(), defaultFolders: [:], dataFolder: data),
            lock: lock ?? stage.deps(),
            launch: launch ?? Fake().launch,
            capabilities: capabilities,
            machine: machine,
            openRelay: openRelay,
            openBrowser: openBrowser,
            surface: surface ?? quiet())
    }

    /// What a start is asked with: the account in the test's folder, and the shell standing for the tool's file.
    static func order(_ stage: Stage, _ tool: Identity.Tool = .claude,
                      ended: @escaping @Sendable (StreamedEnd) -> Void = { _ in }) throws -> AccountLoginLaunch {
        AccountLoginLaunch(
            ref: try stage.ref(tool),
            cli: try AccountLoginRunnerTests.identity(of: AccountLoginRunnerTests.shell),
            relay: tool == .claude ? stage.relay : nil, attemptFolder: tool == .claude ? stage.attempt : nil,
            mayResume: { true }, output: { _ in }, ended: ended)
    }

    static func folder() throws -> URL {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("pd-live-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        return made
    }

    /// Removes a test's folder for good.
    static func remove(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }

    static func onMainThread() -> Bool { pthread_main_np() != 0 }

    /// Seconds on the clock that keeps running while the Mac sleeps, read directly.
    static func raw() -> TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }

    /// Comes back once everything that was already waiting for the main thread has run.
    @MainActor static func turn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }

    /// Lets the main thread go on with other work until the condition holds. False when it never did. The limit is
    /// counted in the looks this wait itself got, one every hundredth of a second, and not read off the clock:
    /// while other tests keep the main thread, nothing waited for here can happen either, and a clock would run
    /// out before the thing waited for had its first chance.
    @MainActor static func wait(_ limit: TimeInterval = 10, _ done: @MainActor () -> Bool) async -> Bool {
        var looksLeft = Int((limit * 100).rounded(.up))
        while !done() {
            if looksLeft <= 0 { return false }
            looksLeft -= 1
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    // MARK: This Mac

    @Test func oneAppThatOpensBothAddressesIsTheBrowser() {
        let asked = Kept<[String]>([])
        #expect(Machine.read(Self.lookups(asked: asked)) == Self.safari)
        // Both addresses are asked about, and then only the app that opens the secure one.
        #expect(asked.get() == ["handler https://example.com/", "handler http://example.com/",
                                "identifier /nowhere/First.app", "version /nowhere/First.app"])
        #expect(Machine.secureAddress == "https://example.com/")
        #expect(Machine.plainAddress == "http://example.com/")
    }

    @Test func twoDifferentAppsGiveNoBrowserAtAll() {
        for (secure, plain) in [(Self.first, Self.second), (Self.second, Self.first)] {
            let asked = Kept<[String]>([])
            #expect(Machine.read(Self.lookups(secure: secure, plain: plain, asked: asked)) == Self.noBrowser)
            // Neither app is asked what it is.
            #expect(asked.get() == ["handler https://example.com/", "handler http://example.com/"])
        }
    }

    @Test func anAddressThatNothingOpensGivesNoBrowser() {
        #expect(Machine.read(Self.lookups(secure: nil)) == Self.noBrowser)
        #expect(Machine.read(Self.lookups(plain: nil)) == Self.noBrowser)
        #expect(Machine.read(Self.lookups(secure: nil, plain: nil)) == Self.noBrowser)
    }

    @Test func oneAppSpelledTwoWaysIsStillOneApp() {
        let spellings = ["/nowhere/First.app", "/nowhere/First.app/", "/nowhere/./First.app",
                         "/nowhere/other/../First.app"]
        for spelling in spellings {
            let app = URL(fileURLWithPath: spelling)
            #expect(Machine.read(Self.lookups(plain: app)) == Self.safari, "\(spelling)")
            #expect(Machine.read(Self.lookups(secure: app, plain: Self.first)) == Self.safari, "\(spelling)")
        }
        // A folder whose name only starts the same way is another app.
        let other = URL(fileURLWithPath: "/nowhere/First.app.old", isDirectory: true)
        #expect(Machine.read(Self.lookups(plain: other)) == Self.noBrowser)
    }

    @Test func aHandlerThatIsNoFileOnThisMacGivesNoBrowser() throws {
        let web = try #require(URL(string: "https://first.example/First.app"))
        #expect(Machine.read(Self.lookups(secure: web, plain: web)) == Self.noBrowser)
        #expect(Machine.read(Self.lookups(secure: web)) == Self.noBrowser)
        #expect(Machine.read(Self.lookups(plain: web)) == Self.noBrowser)
    }

    @Test func anAppThatDoesNotSayWhatItIsGivesNoBrowser() {
        #expect(Machine.read(Self.lookups(identifier: nil)) == Self.noBrowser)
        #expect(Machine.read(Self.lookups(identifier: "")) == Self.noBrowser)
        let versions: [String?] = [nil, "", "v27", "beta", ".5", " 27.1", "27 .1", "-3.0"]
        for version in versions {
            // Never half a browser: the identifier is left out too.
            #expect(Machine.read(Self.lookups(version: version)) == Self.noBrowser, "\(version ?? "nil")")
        }
    }

    @Test func theFirstNumberOfAVersionIsItsMajorVersion() {
        let good: [(String, Int)] = [("27.2", 27), ("27", 27), ("141.0.7390.55", 141), ("007.1", 7), ("0.9", 0),
                                     ("18.", 18)]
        for (text, number) in good {
            #expect(Machine.major(of: text) == number, "\(text)")
        }
        let bad = ["", ".", ".5", "v27", " 27", "27 ", "27a.1", "-1.2", "+3", "２７.1", "1e3", "27,2",
                   "99999999999999999999999.1"]
        for text in bad {
            #expect(Machine.major(of: text) == nil, "\(text)")
        }
    }

    @Test func aMacOSVersionThatIsNoneIsLeftEmptyAndTheBrowserStays() {
        for major in [0, -1, Int.min] {
            #expect(Machine.read(Self.lookups(macOS: major))
                == Facts(macOSMajor: nil, browser: "com.apple.Safari", browserMajor: 27), "\(major)")
        }
        #expect(Machine.read(Self.lookups(macOS: 26)) == Facts(macOSMajor: 26, browser: "com.apple.Safari",
                                                              browserMajor: 27))
        #expect(Machine.read(Self.lookups(macOS: 1, secure: nil)) == Facts(macOSMajor: 1, browser: nil,
                                                                           browserMajor: nil))
    }

    @Test func anAppsInformationFileIsReadFromTheDiskEachTime() throws {
        let root = try Self.folder()
        defer { Self.remove(root) }
        let app = root.appendingPathComponent("Test Browser.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let file = contents.appendingPathComponent("Info.plist")
        func write(_ values: [String: Any], _ format: PropertyListSerialization.PropertyListFormat) throws {
            try PropertyListSerialization.data(fromPropertyList: values, format: format, options: 0).write(to: file)
        }

        try write(["CFBundleIdentifier": "test.browser", "CFBundleShortVersionString": "13.4.1",
                   "CFBundleVersion": 1304, "Names": ["a", "b"]], .xml)
        #expect(Machine.info(of: app, "CFBundleIdentifier") == "test.browser")
        #expect(Machine.info(of: app, "CFBundleShortVersionString") == "13.4.1")
        // A value that is no text, and a name the file does not have.
        #expect(Machine.info(of: app, "CFBundleVersion") == nil)
        #expect(Machine.info(of: app, "Names") == nil)
        #expect(Machine.info(of: app, "CFBundleName") == nil)
        // The same app named without saying that it is a folder.
        #expect(Machine.info(of: URL(fileURLWithPath: app.path), "CFBundleIdentifier") == "test.browser")

        // The real questions about an app, with the app itself given by the test.
        let live = Machine.Lookups.live
        let lookups = Machine.Lookups(macOSMajor: { 27 }, handler: { _ in app }, identifier: live.identifier,
                                      version: live.version)
        #expect(Machine.read(lookups) == Facts(macOSMajor: 27, browser: "test.browser", browserMajor: 13))

        // An update while Ornetic runs is seen: nothing is remembered. The other file format reads the same.
        try write(["CFBundleIdentifier": "test.browser", "CFBundleShortVersionString": "14.0"], .binary)
        #expect(Machine.info(of: app, "CFBundleShortVersionString") == "14.0")
        #expect(Machine.read(lookups) == Facts(macOSMajor: 27, browser: "test.browser", browserMajor: 14))

        // A version that starts with no number, or no identifier: no browser at all.
        try write(["CFBundleIdentifier": "test.browser", "CFBundleShortVersionString": "beta 3"], .xml)
        #expect(Machine.read(lookups) == Self.noBrowser)
        try write(["CFBundleShortVersionString": "14.0"], .xml)
        #expect(Machine.read(lookups) == Self.noBrowser)

        // A file that is no list of names, a damaged one, and none.
        try PropertyListSerialization.data(fromPropertyList: ["test.browser", "14.0"], format: .xml, options: 0)
            .write(to: file)
        #expect(Machine.info(of: app, "CFBundleIdentifier") == nil)
        try Data([0x00, 0xFF, 0x13, 0x37]).write(to: file)
        #expect(Machine.info(of: app, "CFBundleIdentifier") == nil)
        #expect(Machine.read(lookups) == Self.noBrowser)
        try FileManager.default.removeItem(at: file)
        #expect(Machine.info(of: app, "CFBundleIdentifier") == nil)
        #expect(Machine.read(lookups) == Self.noBrowser)
    }

    /// The real reading only asks macOS which app would open an address. It opens nothing and fetches nothing.
    @Test func thisMacIsReadWithoutOpeningAnything() throws {
        let facts = Machine.read()
        #expect(facts.macOSMajor == ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        #expect(Machine.Lookups.live.macOSMajor() == ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        #expect((facts.browser == nil) == (facts.browserMajor == nil))
        #expect(facts == Machine.read(.live))

        // The same answer by another road: the system's own reading of the app that opens both addresses.
        let secure = NSWorkspace.shared.urlForApplication(toOpen: try #require(URL(string: Machine.secureAddress)))
        let plain = NSWorkspace.shared.urlForApplication(toOpen: try #require(URL(string: Machine.plainAddress)))
        if let browser = facts.browser {
            let app = try #require(secure)
            #expect(!browser.isEmpty)
            #expect(app.standardizedFileURL.path == plain?.standardizedFileURL.path)
            #expect(Bundle(url: app)?.bundleIdentifier == browser)
            let version = try #require(Bundle(url: app)?.infoDictionary?["CFBundleShortVersionString"] as? String)
            #expect(Machine.major(of: version) == facts.browserMajor)
        }
        if let secure, let plain, secure.standardizedFileURL.path == plain.standardizedFileURL.path,
           FileManager.default.fileExists(atPath: secure.appendingPathComponent("Contents/Info.plist").path),
           let identifier = Bundle(url: secure)?.bundleIdentifier, !identifier.isEmpty,
           let version = Bundle(url: secure)?.infoDictionary?["CFBundleShortVersionString"] as? String,
           let major = Machine.major(of: version) {
            #expect(facts == Facts(macOSMajor: facts.macOSMajor, browser: identifier, browserMajor: major))
        }
    }

    // MARK: The lock's answers

    @Test func everyAnswerOfTheLockStaysWhatItIs() {
        let made = Kept<Int>(0)
        let never: (Lock.Held) -> AccountLoginHold = { _ in
            made.change { $0 += 1 }
            return AccountLoginHold(turnIntoAttempt: { false },
                                    start: { _ in .failure(Runner.Failure(step: .lock, ending: .nothingStarted,
                                                                          recordRemains: false)) },
                                    removeRecord: { false }, release: {})
        }
        #expect(Lock.Purpose.allCases.count == 4)
        for purpose in Lock.Purpose.allCases {
            #expect(Self.name(Deps.take(.heldHere(purpose), hold: never)) == "heldHere(\(purpose.rawValue))")
        }
        #expect(Self.name(Deps.take(.anotherCopy, hold: never)) == "anotherCopy")
        #expect(Self.name(Deps.take(.leftoverProcess, hold: never)) == "leftoverProcess")
        #expect(Self.name(Deps.take(.damagedRecord, hold: never)) == "damagedRecord")
        #expect(Self.name(Deps.take(.failed, hold: never)) == "failed")
        // Only a lock that was given is made into a hold.
        #expect(made.get() == 0)
    }

    @Test func aLockThatWasGivenIsHandedToTheMakerOfTheHoldOnce() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let held = try stage.take(.decision)
        defer { held.release() }
        let given = Kept<[ObjectIdentifier]>([])
        let marks = Kept<Int>(0)
        let answer = Deps.take(.taken(held)) { lock in
            given.change { $0.append(ObjectIdentifier(lock)) }
            return AccountLoginHold(turnIntoAttempt: {
                                        marks.change { $0 += 1 }
                                        return false
                                    },
                                    start: { _ in .failure(Runner.Failure(step: .lock, ending: .nothingStarted,
                                                                          recordRemains: false)) },
                                    removeRecord: { false }, release: {})
        }
        #expect(given.get() == [ObjectIdentifier(held)])
        // What comes back is the hold that was made, and nothing was done with it yet.
        let hold = try #require(Self.hold(of: answer))
        #expect(marks.get() == 0)
        #expect(!hold.turnIntoAttempt())
        #expect(marks.get() == 1)
    }

    @Test func theLockIsTakenForTheDecisionAndTheHoldWorksOnThatVeryLock() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let lock = stage.deps()
        let deps = Self.parts(stage, lock: lock)
        let decision = "heldHere(\(Lock.Purpose.decision.rawValue))"
        let attempt = "heldHere(\(Lock.Purpose.attempt.rawValue))"

        let hold = try #require(Self.hold(of: deps.takeLock()))
        #expect(Self.name(deps.takeLock()) == decision)
        #expect(Self.name(Lock.take(for: .attempt, lock)) == decision)
        #expect(hold.turnIntoAttempt())
        #expect(!hold.turnIntoAttempt())
        #expect(Self.name(deps.takeLock()) == attempt)
        #expect(Self.name(Lock.take(for: .attempt, lock)) == attempt)
        // Nothing was started, so there is no record, and removing none is fine.
        #expect(hold.removeRecord())

        hold.release()
        let again = try #require(Self.hold(of: deps.takeLock()))
        // A hold that was given back does nothing any more.
        #expect(!hold.turnIntoAttempt())
        #expect(!hold.removeRecord())
        #expect(Self.name(deps.takeLock()) == decision)
        again.release()
        #expect(Self.name(Lock.take(for: .decision, lock)) == "taken")
    }

    // MARK: Starting the tool

    @Test func aStartedToolIsReportedWithTheStartTimeItsSavedRecordHolds() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        // A process table that answers a later time each time it is asked.
        let asked = Kept<UInt64>(0)
        let lock = stage.deps(processStart: { pid in
            guard pid == Fake.pid else { return .noProcess }
            asked.change { $0 += 1 }
            return .at(Fake.start + asked.get())
        })
        let deps = Self.parts(stage, lock: lock, launch: fake.launch)
        let hold = try #require(Self.hold(of: deps.takeLock()))
        defer { hold.release() }
        #expect(hold.turnIntoAttempt())

        let running = try #require(Self.running(hold.start(try Self.order(stage))))
        let record = try #require(AccountLoginRunnerTests.recorded(Lock.readRecord(lock)))
        #expect(running.tool == Server.Tool(pid: Fake.pid, group: Fake.pid, started: record.startTime))
        #expect(record.pid == Fake.pid)
        #expect(record.startTime > Fake.start)
        // Asking the table again gives another time, so the one reported can only be the record's.
        #expect(lock.processStart(Fake.pid) != .at(running.tool.started))
        #expect(fake.events == ["launch", "resume"])

        // Stopping is the started tool's own stop, with its answer.
        #expect(running.stop())
        fake.stops = false
        #expect(!running.stop())
        #expect(fake.events == ["launch", "resume", "stop", "stop"])

        // The record stays until it is removed under the lock.
        #expect(Lock.readRecord(lock) != .absent)
        #expect(hold.removeRecord())
        #expect(Lock.readRecord(lock) == .absent)
    }

    @Test func theAppsOwnEnvironmentIsAskedForAtEachStartAndNotBefore() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let lock = stage.deps(processStart: Fake.known)
        let own = Kept<[String: String]>(stage.parent)
        let asks = Kept<Int>(0)
        let deps = Self.parts(stage, parent: {
            asks.change { $0 += 1 }
            return own.get()
        }, lock: lock, launch: fake.launch)

        let hold = try #require(Self.hold(of: deps.takeLock()))
        #expect(hold.turnIntoAttempt())
        #expect(asks.get() == 0)
        let running = try #require(Self.running(hold.start(try Self.order(stage))))
        #expect(asks.get() == 1)
        let order = try #require(fake.order)
        #expect(order.program == "/bin/sh")
        #expect(order.arguments == ["auth", "login"])
        #expect(Set(order.environment) == stage.expectedEnvironment(.claude))
        #expect(order.folder == stage.attempt.path)
        _ = running.stop()
        #expect(hold.removeRecord())
        hold.release()

        // A later login gets the environment as it is then.
        own.change { $0["USER"] = "someone-else" }
        let again = try #require(Self.hold(of: deps.takeLock()))
        defer { again.release() }
        #expect(again.turnIntoAttempt())
        #expect(asks.get() == 1)
        #expect(Self.failure(again.start(try Self.order(stage))) == nil)
        #expect(asks.get() == 2)
        #expect(fake.launches == 2)
        #expect(fake.order?.environment.contains("USER=someone-else") == true)
        #expect(fake.order?.environment.contains("USER=tester") == false)
        #expect(again.removeRecord())
    }

    @Test func theOtherToolGetsItsOwnEnvironmentAndNoRelay() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let deps = Self.parts(stage, lock: stage.deps(processStart: Fake.known), launch: fake.launch)
        let hold = try #require(Self.hold(of: deps.takeLock()))
        defer { hold.release() }
        #expect(hold.turnIntoAttempt())
        #expect(Self.failure(hold.start(try Self.order(stage, .codex))) == nil)
        let order = try #require(fake.order)
        #expect(order.arguments == ["login", "--device-auth"])
        #expect(Set(order.environment) == stage.expectedEnvironment(.codex))
        #expect(hold.removeRecord())
    }

    @Test func aStartUnderALockThatWasNotTurnedIntoAnAttemptStartsNothing() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        let lock = stage.deps(processStart: Fake.known)
        let deps = Self.parts(stage, lock: lock, launch: fake.launch)
        let hold = try #require(Self.hold(of: deps.takeLock()))
        defer { hold.release() }
        #expect(Self.failure(hold.start(try Self.order(stage)))
            == Runner.Failure(step: .lock, ending: .nothingStarted, recordRemains: false))
        #expect(fake.launches == 0)
        #expect(Lock.readRecord(lock) == .absent)
    }

    @Test func aStartThatFailsIsHandedOnAsItIs() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let fake = Fake()
        fake.fails = true
        let lock = stage.deps(processStart: Fake.known)
        let deps = Self.parts(stage, lock: lock, launch: fake.launch)
        let hold = try #require(Self.hold(of: deps.takeLock()))
        defer { hold.release() }
        #expect(hold.turnIntoAttempt())
        #expect(Self.failure(hold.start(try Self.order(stage)))
            == Runner.Failure(step: .launch, ending: .nothingStarted, recordRemains: false))
        #expect(fake.launches == 1)
        #expect(Lock.readRecord(lock) == .absent)
    }

    @Test func aRealChildIsReportedWithTheTimeTheProcessTableHasForIt() throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("auth", "while [ ! -e '\(stage.path("go"))' ]; do /bin/sleep 0.05; done\nexit 0")
        let lock = stage.deps()
        let deps = Self.parts(stage, lock: lock, launch: stage.watched)
        let hold = try #require(Self.hold(of: deps.takeLock()))
        defer { hold.release() }
        #expect(hold.turnIntoAttempt())

        let ends = Kept<[StreamedEnd]>([])
        let order = try Self.order(stage, ended: { end in ends.change { $0.append(end) } })
        let running = try #require(Self.running(hold.start(order)))
        let record = try #require(AccountLoginRunnerTests.recorded(Lock.readRecord(lock)))
        #expect(running.tool == Server.Tool(pid: record.pid, group: record.group, started: record.startTime))
        #expect(running.tool.pid > 1)
        // The link relay compares a sender's parent against this very time.
        #expect(Server.tableStart(running.tool.pid) == .at(running.tool.started))

        stage.touch("go")
        #expect(AccountLoginRunnerTests.waitUntil { !ends.get().isEmpty })
        #expect(ends.get() == [StreamedEnd(how: .exited(0), groupGone: true)])
        #expect(hold.removeRecord())
        #expect(Lock.readRecord(lock) == .absent)
    }

    // MARK: The account and the tool's file

    @Test func theAccountAndToolChecksAreTheProbesOwn() throws {
        let m = try AccountLoginProbeTests.Machine()
        let program = try AccountLoginProbeTests.makeProgram(m.root.appendingPathComponent("tool"))
        m.cli = [.claude: program]
        let ref = try m.account("work")
        let probe = m.deps
        let env = PDEnvironment(home: m.home, appSupport: m.data, childPATH: "")
        let deps = Deps.assemble(env: env, parent: { [:] }, probe: probe, lock: .live(env), launch: Fake().launch,
                                 capabilities: .none, machine: { Self.noBrowser }, openRelay: { _, _ in nil },
                                 openBrowser: { _, _ in nil }, surface: Self.quiet())

        #expect(deps.target(ref) == .same)
        #expect(deps.target(ref) == Probe.check(ref, probe))
        // The fuller reading asks the stand-in Keychain, and answers what the probe answers.
        let before = m.asked.count
        let reading = deps.reading(ref)
        #expect(reading.target == .same)
        #expect(m.asked.count > before)
        #expect(reading == Probe.reading(ref, probe))

        let identity = try #require(deps.cli(.claude))
        #expect(identity == Probe.cliIdentity(for: .claude, probe))
        #expect(identity.realPath == program.path)
        #expect(deps.cli(.codex) == nil)
        #expect(deps.cliUnchanged(identity, .claude))
        #expect(!deps.cliUnchanged(identity, .codex))
        try AccountLoginProbeTests.setModified(program, seconds: Int(identity.modifiedSeconds) + 1, nanoseconds: 0)
        #expect(!deps.cliUnchanged(identity, .claude))

        m.failRegistry(true)
        #expect(deps.target(ref) == .unusable(.registryUnreadable))
        #expect(deps.reading(ref) == Probe.Reading(target: .unusable(.registryUnreadable), evidence: nil))
    }

    // MARK: The link relay

    @Test func theLinkPolicyIsTheOneTheListNamesForClaudeCode() throws {
        let builtIn = AccountLoginCapabilities.builtIn
        let policy = AccountLoginLinkPolicy.claudeCode_2_1_348
        #expect(Deps.linkPolicy(in: builtIn) == policy)
        #expect(Deps.linkPolicy(in: AccountLoginCapabilities.none) == nil)

        let claude = try #require(builtIn.clis.first { $0.tool == .claude })
        let codex = try #require(builtIn.clis.first { $0.tool == .codex })
        #expect(Deps.linkPolicy(in: AccountLoginCapabilities(windows: builtIn.windows, clis: [codex])) == nil)

        // Two builds of Claude Code with one policy: that policy.
        var newer = claude
        newer.version = "9.9.9"
        newer.sha256 = String(repeating: "a", count: 64)
        #expect(Deps.linkPolicy(in: AccountLoginCapabilities(windows: [], clis: [claude, codex, newer])) == policy)

        // Two that differ: none, whichever comes first.
        var other = policy
        other.host = "other.example"
        newer.route = .claudeLink(other)
        #expect(Deps.linkPolicy(in: AccountLoginCapabilities(windows: [], clis: [claude, newer])) == nil)
        #expect(Deps.linkPolicy(in: AccountLoginCapabilities(windows: [], clis: [newer, codex, claude])) == nil)
        #expect(Deps.linkPolicy(in: AccountLoginCapabilities(windows: [], clis: [newer])) == other)
    }

    @Test func withoutOneLinkPolicyNoRelayIsEverOpened() throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let helper = try AccountLoginProbeTests.makeProgram(folder.appendingPathComponent("helper"))
        let asks = Kept<Int>(0)

        #expect(Deps.relayParts(AccountLoginCapabilities.none, helper: helper) == nil)
        let open = Deps.relayOpener(AccountLoginCapabilities.none, helper: helper)
        let relay = open({
            asks.change { $0 += 1 }
            return true
        }, { _ in asks.change { $0 += 1 } })
        defer { _ = relay?.removeFolder() }
        #expect(relay == nil)
        #expect(asks.get() == 0)

        // Two policies that differ are as good as none.
        var list = AccountLoginCapabilities.builtIn
        var second = try #require(list.clis.first { $0.tool == .claude })
        var other = AccountLoginLinkPolicy.claudeCode_2_1_348
        other.path = "/another"
        second.route = .claudeLink(other)
        list.clis.append(second)
        #expect(Deps.relayParts(list, helper: helper) == nil)
        let both = Deps.relayOpener(list, helper: helper)({ true }, { _ in })
        defer { _ = both?.removeFolder() }
        #expect(both == nil)
    }

    @Test func theRelayIsOpenedWithTheHelperAndTheListsPolicy() throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let helper = try AccountLoginProbeTests.makeProgram(folder.appendingPathComponent("helper"))
        let builtIn = AccountLoginCapabilities.builtIn

        let parts = try #require(Deps.relayParts(builtIn, helper: helper))
        #expect(parts.helper == helper)
        #expect(parts.policy == AccountLoginLinkPolicy.claudeCode_2_1_348)
        let without = try #require(Deps.relayParts(builtIn, helper: nil))
        #expect(without.helper == nil)

        // No helper, or a file that cannot be run: nothing opens.
        let none = Deps.relayOpener(builtIn, helper: nil)({ true }, { _ in })
        defer { _ = none?.removeFolder() }
        #expect(none == nil)
        let plain = try AccountLoginProbeTests.makeProgram(folder.appendingPathComponent("plain"), mode: 0o644)
        let notRun = Deps.relayOpener(builtIn, helper: plain)({ true }, { _ in })
        defer { _ = notRun?.removeFolder() }
        #expect(notRun == nil)

        // A helper that can be run: the real relay opens in a folder of its own under the system's temporary
        // folder, and is gone again when asked.
        let opened = Deps.relayOpener(builtIn, helper: helper)({ true }, { _ in })
        defer { _ = opened?.removeFolder() }
        let relay = try #require(opened)
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        #expect(FileManager.default.fileExists(atPath: relay.folder.path))
        #expect(relay.folder.resolvingSymlinksInPath().path.hasPrefix(temporary))
        #expect(relay.folder.lastPathComponent.hasPrefix("ornetic-login-"))
        #expect(relay.relay.socket.hasPrefix(relay.folder.path))
        #expect(relay.removeFolder())
        #expect(!FileManager.default.fileExists(atPath: relay.folder.path))
    }

    // MARK: What the app supplies

    @Test @MainActor func theAppsOwnPartsAreHandedOnUntouched() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let said = Kept<[String]>([])
        let terminals = Kept<[AccountLoginTerminal]>([])
        let surface = Deps.Surface(
            switchOn: {
                said.change { $0.append("switch") }
                return true
            },
            showWindow: { title, closed in
                said.change { $0.append("show \(title)") }
                closed()
            },
            closeWindow: { said.change { $0.append("close") } },
            anchor: {
                said.change { $0.append("anchor") }
                return nil
            },
            openTerminal: { what in
                said.change { $0.append("terminal") }
                terminals.change { $0.append(what) }
            },
            showRefusal: { why in said.change { $0.append("refusal \(why)") } })
        let deps = Self.parts(stage, surface: surface)

        let on = deps.switchOn()
        #expect(on)
        deps.showWindow("A title") { said.change { $0.append("closed by the person") } }
        deps.closeWindow()
        let ref = try stage.ref(.codex)
        deps.openTerminal(.plain(ref: ref, name: "Work"))
        deps.showRefusal("One sentence.")
        // Each part was reached, in the order asked. The window a browser window would belong to was not asked
        // for: putting the parts together opens nothing.
        #expect(said.get() == ["switch", "show A title", "closed by the person", "close", "terminal",
                               "refusal One sentence."])
        #expect(terminals.get() == [.plain(ref: ref, name: "Work")])
    }

    @Test @MainActor func theGivenPartsAreTheOnesUsed() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let facts = Facts(macOSMajor: 31, browser: "test.browser", browserMajor: 9)
        var list = AccountLoginCapabilities.builtIn
        list.windows = []
        let capabilities = list
        let said = Kept<[String]>([])
        let given = AccountLoginRelay(relay: stage.relay, folder: stage.attempt, tool: { _ in }, confirm: { true },
                                      close: {}, removeFolder: { true })
        let deps = Self.parts(
            stage, capabilities: capabilities, machine: { facts },
            openRelay: { current, _ in
                said.change { $0.append("relay \(current())") }
                return given
            },
            openBrowser: { address, closed in
                said.change { $0.append("browser \(address.absoluteString)") }
                closed()
                return AccountLoginBrowser(close: { said.change { $0.append("browser closed") } })
            })

        #expect(deps.machine() == facts)
        #expect(deps.capabilities == capabilities)
        let relay = deps.openRelay({ true }, { _ in })
        #expect(relay?.folder == stage.attempt)
        let address = try #require(URL(string: "https://example.com/window"))
        let browser = deps.openBrowser(address) { said.change { $0.append("window gone") } }
        browser?.close()
        #expect(said.get() == ["relay true", "browser https://example.com/window", "window gone", "browser closed"])
    }

    // MARK: Threads, the clock and timers

    @Test @MainActor func workGoesAwayFromTheMainThreadAndAnswersComeBackToItLaterInOrder() async throws {
        let stage = try Stage()
        defer { stage.finish() }
        let deps = Self.parts(stage)
        let said = Kept<[String]>([])

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            deps.offMain {
                said.change { $0.append("work on main: \(Self.onMainThread())") }
                done.resume()
            }
        }
        #expect(said.get() == ["work on main: false"])

        // Asked on the main thread, an answer still comes later, and answers come in the order asked.
        deps.onMain { said.change { $0.append("first on main: \(Self.onMainThread())") } }
        deps.onMain { said.change { $0.append("second on main: \(Self.onMainThread())") } }
        said.change { $0.append("asked") }
        await Self.turn()
        #expect(said.get() == ["work on main: false", "asked", "first on main: true", "second on main: true"])

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                deps.onMain {
                    said.change { $0.append("from elsewhere on main: \(Self.onMainThread())") }
                    done.resume()
                }
            }
        }
        #expect(said.get().last == "from elsewhere on main: true")
    }

    @Test @MainActor func theClockRunsOnAndATimerFiresOnceOnTheMainThreadUnlessCalledOff() async throws {
        let stage = try Stage()
        defer { stage.finish() }
        let deps = Self.parts(stage)

        let before = Self.raw()
        let first = deps.now()
        let second = deps.now()
        let after = Self.raw()
        #expect(before <= first)
        #expect(first <= second)
        #expect(second <= after)

        let said = Kept<[String]>([])
        let waited = Kept<[TimeInterval]>([])
        let start = Self.raw()
        let timer = deps.after(0.15) {
            said.change { $0.append("fired on main: \(Self.onMainThread())") }
            waited.change { $0.append(Self.raw() - start) }
        }
        let never = deps.after(0.05) { said.change { $0.append("called off") } }
        never.cancel()
        never.cancel()
        #expect(said.get().isEmpty)
        let fired = await Self.wait { !said.get().isEmpty }
        #expect(fired)
        try await Task.sleep(for: .milliseconds(250))
        #expect(said.get() == ["fired on main: true"])
        #expect((waited.get().first ?? 0) >= 0.14)
        // Calling a timer off after it fired changes nothing.
        timer.cancel()

        // Even a timer set for no time at all fires later, never inside the call that sets it.
        let soon = deps.after(0) { said.change { $0.append("soon") } }
        #expect(said.get() == ["fired on main: true"])
        let came = await Self.wait { said.get().count == 2 }
        #expect(came)
        soon.cancel()
        #expect(said.get() == ["fired on main: true", "soon"])
    }

    // MARK: The real parts

    @Test @MainActor func theRealPartsWorkInTheGivenFoldersAndOpenNoWindowWithoutOneToBelongTo() async throws {
        let stage = try Stage()
        defer { stage.finish() }
        let anchorAsks = Kept<Int>(0)
        var surface = Self.quiet()
        surface.switchOn = { true }
        surface.anchor = {
            anchorAsks.change { $0 += 1 }
            return nil
        }
        let deps = Deps.live(stage.env, surface)

        #expect(deps.capabilities == AccountLoginCapabilities.builtIn)
        let on = deps.switchOn()
        #expect(on)

        // The lock is the one in the given data folder.
        let hold = try #require(Self.hold(of: deps.takeLock()))
        #expect(Self.name(Lock.take(for: .decision, stage.deps())) == "heldHere(\(Lock.Purpose.decision.rawValue))")
        #expect(try !FileManager.default.contentsOfDirectory(atPath: stage.data.path).isEmpty)
        hold.release()
        #expect(Self.name(Lock.take(for: .decision, stage.deps())) == "taken")

        // The account check reads the list of accounts in the given data folder. This question reads no store.
        let ref = try stage.ref(.claude)
        #expect(deps.target(ref) == .unusable(.registryUnreadable))
        try Registry().save(stage.env)
        #expect(deps.target(ref) == .changed)
        var registry = Registry()
        registry.entries = [Registry.Entry(path: stage.account.path, slug: "work", hidden: false, tool: .claude)]
        try registry.save(stage.env)
        #expect(deps.target(ref) == .same)

        // The link helper is looked for beside the running program. A test program has none, so no relay opens.
        let relay = deps.openRelay({ true }, { _ in })
        defer { _ = relay?.removeFolder() }
        #expect((relay == nil) == (Server.helper(for: Bundle.main.executableURL) == nil))

        // Without a window to belong to, no browser window is opened and nothing is ever reported.
        let closed = Kept<Int>(0)
        let address = try #require(URL(string: "https://example.com/"))
        let browser = deps.openBrowser(address) { closed.change { $0 += 1 } }
        #expect(browser == nil)
        #expect(anchorAsks.get() == 1)
        await Self.turn()
        #expect(closed.get() == 0)

        let facts = deps.machine()
        #expect(facts == Machine.read())
        #expect(facts.macOSMajor == ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        #expect((facts.browser == nil) == (facts.browserMajor == nil))
    }

    @Test @MainActor func theRealPartsOpenTheRelayWithTheHelperInsideTheAppTheProgramSitsIn() throws {
        let stage = try Stage()
        defer { stage.finish() }
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        // An app folder with a program in it and, where the app keeps it, a helper that could be run. Neither
        // file is ever run.
        let contents = folder.appendingPathComponent("Stand.app/Contents")
        let programs = contents.appendingPathComponent("MacOS")
        let helpers = contents.appendingPathComponent("Library/Helpers")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let program = try AccountLoginProbeTests.makeProgram(programs.appendingPathComponent("Stand"))
        let helper = try AccountLoginProbeTests.makeProgram(helpers.appendingPathComponent(Server.helperName))
        #expect(Server.helper(for: program)?.path == helper.path)

        let opened = Deps.live(stage.env, Self.quiet(), program: program).openRelay({ true }, { _ in })
        defer { _ = opened?.removeFolder() }
        let relay = try #require(opened)
        #expect(FileManager.default.fileExists(atPath: relay.folder.path))
        #expect(relay.folder.lastPathComponent.hasPrefix("ornetic-login-"))
        #expect(relay.removeFolder())
        #expect(!FileManager.default.fileExists(atPath: relay.folder.path))

        // A program that sits in no app, and no program at all: there is no helper, so no relay opens.
        let loose = try AccountLoginProbeTests.makeProgram(folder.appendingPathComponent("Loose"))
        let none = Deps.live(stage.env, Self.quiet(), program: loose).openRelay({ true }, { _ in })
        defer { _ = none?.removeFolder() }
        #expect(none == nil)
        let nowhere = Deps.live(stage.env, Self.quiet(), program: nil).openRelay({ true }, { _ in })
        defer { _ = nowhere?.removeFolder() }
        #expect(nowhere == nil)
    }

    @Test @MainActor func theCheckOfABuiltAppNamesTheHelperInsideTheAppTheProgramSitsIn() throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        // The same stand-in app as above; neither file is ever run.
        let contents = folder.appendingPathComponent("Stand.app/Contents")
        let programs = contents.appendingPathComponent("MacOS")
        let helpers = contents.appendingPathComponent("Library/Helpers")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let program = try AccountLoginProbeTests.makeProgram(programs.appendingPathComponent("Stand"))
        let helper = try AccountLoginProbeTests.makeProgram(helpers.appendingPathComponent(Server.helperName))

        var said: [String] = []
        let found = UITest.linkHelper(program, say: { said.append($0) })
        #expect(found == 0)
        #expect(said == [helper.path])

        // A program that sits in no app, an app whose helper is gone, and no program at all: nothing is said.
        said = []
        let loose = try AccountLoginProbeTests.makeProgram(folder.appendingPathComponent("Loose"))
        let outside = UITest.linkHelper(loose, say: { said.append($0) })
        #expect(outside == 1)
        try FileManager.default.removeItem(at: helper)
        let gone = UITest.linkHelper(program, say: { said.append($0) })
        #expect(gone == 1)
        let nowhere = UITest.linkHelper(nil, say: { said.append($0) })
        #expect(nowhere == 1)
        #expect(said.isEmpty)

        // This test program sits in no app, so the check run on the place the real parts use finds nothing.
        let here = UITest.linkHelper(Deps.ownProgram, say: { said.append($0) })
        #expect(here == 1)
        #expect(said.isEmpty)
    }

    @Test func aToolStartedThroughTheRealPartsGetsThisProgramsEnvironmentAndItsRecordedTime() async throws {
        let stage = try Stage()
        defer { stage.finish() }
        try stage.script("auth", """
            \(stage.put("/usr/bin/env", into: "environment"))
            while [ ! -e '\(stage.path("go"))' ]; do /bin/sleep 0.05; done
            exit 0
            """)
        let env = stage.env
        let deps = await MainActor.run { Deps.live(env, Self.quiet()) }
        let hold = try #require(Self.hold(of: deps.takeLock()))
        defer { hold.release() }
        #expect(hold.turnIntoAttempt())

        let ends = Kept<[StreamedEnd]>([])
        let order = try Self.order(stage, ended: { end in ends.change { $0.append(end) } })
        let running = try #require(Self.running(hold.start(order)))
        // The real start keeps no list of its children for the test, so this one is ended here whatever happens.
        defer { _ = running.stop() }

        // The child sees the login environment built from this program's own environment, and nothing else.
        #expect(AccountLoginRunnerTests.waitUntil { stage.exists("environment") })
        let own = ProcessInfo.processInfo.environment
        let built = try #require(AccountLoginEnvironment.build(for: try stage.ref(.claude), relay: stage.relay,
                                                               stage.env, parent: own))
        let shellsOwn: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_"]
        let seen = Set(stage.lines("environment").filter { line in
            !shellsOwn.contains(String(line.prefix { $0 != "=" }))
        })
        #expect(seen == Set(built.list))
        if let user = own["USER"], !user.isEmpty, !user.contains("\0") {
            #expect(seen.contains("USER=\(user)"))
        }

        // The record is in the given data folder, and the tool is reported as the record and the table have it.
        let record = try #require(AccountLoginRunnerTests.recorded(Lock.readRecord(stage.deps())))
        #expect(running.tool == Server.Tool(pid: record.pid, group: record.group, started: record.startTime))
        #expect(Server.tableStart(running.tool.pid) == .at(running.tool.started))

        stage.touch("go")
        #expect(AccountLoginRunnerTests.waitUntil { !ends.get().isEmpty })
        #expect(ends.get() == [StreamedEnd(how: .exited(0), groupGone: true)])
        #expect(hold.removeRecord())
        #expect(Lock.readRecord(stage.deps()) == .absent)
    }
}
