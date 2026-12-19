import AppKit
import AuthenticationServices
import Dispatch
import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// The system's private browser window as the login sees it: when nothing is opened, what a window that did
/// open reports and how often, what closing it does, and how long its session is kept.
///
/// No browser is opened and no session of the system's is ever started. A stand-in makes the sessions: it shows
/// nothing, notes everything asked of it, and lets a test say that a session is over. One test builds the
/// system's own session object to see how it is set up, and neither starts nor cancels it. The tests of what a
/// session of the system's kind is given and asked use a kind of their own, whose start and cancel never reach
/// the system, and a window that is never put on screen.
@Suite @MainActor struct SystemAuthSessionTests {
    typealias Session = SystemAuthSession

    static let address = URL(string: "https://example.invalid/login?state=one")!
    static let otherAddress = URL(string: "https://example.invalid/login?state=two")!

    /// Stands for a window of the app's.
    struct Window: Equatable, Sendable {
        var number: Int
    }

    /// Stands for the system's session object: it lives exactly as long as something holds its handle.
    final class Token: Sendable {}

    /// Stands in for the system. Its sessions show nothing; a test decides what they answer and when they end.
    @MainActor final class Fake {
        /// What a session says about being private.
        var isPrivate = true
        /// What a start answers.
        var starts = true
        /// Whether a session reports its end from inside its own start.
        var endsWhileStarting = false
        /// Whether a session reports its end from inside its own cancel.
        var endsWhenCancelled = false

        private(set) var events: [String] = []
        private(set) var addresses: [URL] = []
        private(set) var shownIn: [Window] = []
        private(set) var cancels = 0
        /// What each session was given to call when it is over, in the order the sessions were made.
        private(set) var ends: [@Sendable () -> Void] = []
        /// The session made last, for as long as anything still holds its handle.
        private(set) weak var token: Token?

        var system: Session.System<Window> {
            Session.System(make: { [self] address, ended in
                events.append("make")
                addresses.append(address)
                ends.append(ended)
                let token = Token()
                self.token = token
                return Session.Handle(
                    isPrivate: { [self] in
                        events.append("private?")
                        return withExtendedLifetime(token) { isPrivate }
                    },
                    start: { [self] window in
                        events.append("start")
                        shownIn.append(window)
                        if endsWhileStarting { ended() }
                        return withExtendedLifetime(token) { starts }
                    },
                    cancel: { [self] in
                        events.append("cancel")
                        cancels += 1
                        if endsWhenCancelled { ended() }
                        withExtendedLifetime(token) {}
                    })
            })
        }
    }

    /// A session of the system's kind that never reaches the system: starting it shows nothing and cancelling
    /// it closes nothing. It notes what it was made with and what was asked of it.
    class Quiet: ASWebAuthenticationSession {
        /// Keeps the sessions of this kind that no test has taken yet, in the order they were made.
        private final class Made: @unchecked Sendable {   // `sessions` is touched only while holding `lock`
            private let lock = NSLock()
            private var sessions: [Quiet] = []

            func add(_ session: Quiet) { lock.withLock { sessions.append(session) } }

            func take() -> [Quiet] {
                lock.withLock {
                    defer { sessions = [] }
                    return sessions
                }
            }
        }

        private static let made = Made()

        /// The one session made since the last call. Nil when there was none, or more than one.
        static func taken() -> Quiet? {
            let sessions = made.take()
            return sessions.count == 1 ? sessions[0] : nil
        }

        let address: URL
        let callback: ASWebAuthenticationSession.Callback
        /// What the session was given to call when it is over.
        let report: ASWebAuthenticationSession.CompletionHandler
        /// What a start answers.
        var answer = true
        private(set) var events: [String] = []
        /// Whether the session was private, and whether it knew its window, at the moment it was started.
        private(set) var wasPrivateAtStart: Bool?
        private(set) var knewItsWindowAtStart: Bool?

        override init(url: URL, callback: ASWebAuthenticationSession.Callback,
                      completionHandler: @escaping ASWebAuthenticationSession.CompletionHandler) {
            address = url
            self.callback = callback
            report = completionHandler
            super.init(url: url, callback: callback, completionHandler: completionHandler)
            Quiet.made.add(self)
        }

        override func start() -> Bool {
            events.append("start")
            wasPrivateAtStart = prefersEphemeralWebBrowserSession
            knewItsWindowAtStart = presentationContextProvider != nil
            return answer
        }

        override func cancel() {
            events.append("cancel")
        }
    }

    /// The same kind of session, for a start the system refuses.
    final class Refused: Quiet {
        override init(url: URL, callback: ASWebAuthenticationSession.Callback,
                      completionHandler: @escaping ASWebAuthenticationSession.CompletionHandler) {
            super.init(url: url, callback: callback, completionHandler: completionHandler)
            answer = false
        }
    }

    /// A window of the app's kind that is never put on screen.
    static func unshownWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Hears that a window is gone, and notes how often and on which thread.
    @MainActor final class Heard {
        private(set) var times = 0
        private(set) var onMainThread: [Bool] = []

        var closed: @MainActor () -> Void {
            { [self] in
                times += 1
                onMainThread.append(Thread.isMainThread)
            }
        }
    }

    /// Comes back once everything that was already waiting for the main thread has run.
    static func turn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }

    /// Calls each of these on a thread that is not the main one, and comes back when all of them were called.
    static func fromAnotherThread(_ ends: [@Sendable () -> Void]) async {
        let wasMain = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                let main = Thread.isMainThread
                for end in ends { end() }
                done.resume(returning: main)
            }
        }
        #expect(!wasMain)
    }

    func open(_ fake: Fake, _ heard: Heard, _ address: URL = address, in window: Window? = Window(number: 1))
        -> AccountLoginBrowser? {
        Session.open(address, anchor: { window }, closed: heard.closed, system: fake.system)
    }

    // MARK: Nothing is opened

    @Test func withoutAWindowToBelongToNoSessionIsMade() async {
        let fake = Fake()
        let heard = Heard()
        var asked = 0
        let browser = Session.open(Self.address, anchor: {
            asked += 1
            return nil
        }, closed: heard.closed, system: fake.system)
        #expect(browser == nil)
        #expect(asked == 1)
        #expect(fake.events.isEmpty)
        #expect(fake.ends.isEmpty)
        await Self.turn()
        #expect(heard.times == 0)
    }

    @Test func aSessionThatIsNotPrivateIsNeverShown() async {
        let fake = Fake()
        let heard = Heard()
        fake.isPrivate = false
        #expect(open(fake, heard) == nil)
        // It was asked, and that was the end of it.
        #expect(fake.events == ["make", "private?"])
        #expect(fake.shownIn.isEmpty)
        #expect(fake.token == nil)
        for end in fake.ends { end() }
        await Self.turn()
        #expect(heard.times == 0)
        #expect(fake.cancels == 0)
    }

    @Test func aStartThatShowsNothingAnswersNilAndReportsNothingEver() async {
        let fake = Fake()
        let heard = Heard()
        fake.starts = false
        // The session even says it is over, during the start and afterwards, on both kinds of thread.
        fake.endsWhileStarting = true
        #expect(open(fake, heard) == nil)
        #expect(fake.events == ["make", "private?", "start"])
        #expect(fake.token == nil)
        await Self.turn()
        for end in fake.ends { end() }
        await Self.fromAnotherThread(fake.ends)
        await Self.turn()
        #expect(heard.times == 0)
        // Nothing was shown, so there is nothing to close either.
        #expect(fake.cancels == 0)
    }

    @Test func theDoorTheAppUsesMakesNothingWithoutAWindow() async {
        let heard = Heard()
        var asked = 0
        let browser = Session.open(Self.address, anchor: {
            asked += 1
            return nil
        }, closed: heard.closed)
        #expect(browser == nil)
        #expect(asked == 1)
        await Self.turn()
        #expect(heard.times == 0)
    }

    // MARK: A window that opened

    @Test func theSessionGetsTheAddressAndTheWindowItWasGiven() throws {
        let fake = Fake()
        let heard = Heard()
        var asked = 0
        let browser = Session.open(Self.address, anchor: {
            asked += 1
            return Window(number: 7)
        }, closed: heard.closed, system: fake.system)
        #expect(browser != nil)
        #expect(asked == 1)
        #expect(fake.addresses == [Self.address])
        #expect(fake.shownIn == [Window(number: 7)])
        // Whether it is private is asked before anything is shown.
        #expect(fake.events == ["make", "private?", "start"])
        #expect(fake.ends.count == 1)
        #expect(heard.times == 0)
        #expect(fake.cancels == 0)
    }

    @Test func anEndIsReportedOnceOnTheMainThread() async throws {
        let fake = Fake()
        let heard = Heard()
        #expect(open(fake, heard) != nil)
        let end = try #require(fake.ends.first)
        await Self.fromAnotherThread([end])
        await Self.turn()
        #expect(heard.times == 1)
        #expect(heard.onMainThread == [true])
        #expect(fake.cancels == 0)
    }

    @Test func anEndReportedDuringTheStartComesAfterTheAnswerAndOnce() async {
        let fake = Fake()
        let heard = Heard()
        fake.endsWhileStarting = true
        let browser = open(fake, heard)
        // Whoever opened the window has its answer first.
        #expect(browser != nil)
        #expect(heard.times == 0)
        await Self.turn()
        #expect(heard.times == 1)
        #expect(heard.onMainThread == [true])
        await Self.turn()
        #expect(heard.times == 1)
    }

    @Test func anEndReportedManyTimesCountsOnce() async throws {
        let fake = Fake()
        let heard = Heard()
        #expect(open(fake, heard) != nil)
        let end = try #require(fake.ends.first)
        end()
        end()
        // Nothing is passed on at once, not even on the main thread.
        #expect(heard.times == 0)
        await Self.fromAnotherThread([end, end, end])
        await Self.turn()
        #expect(heard.times == 1)
        #expect(heard.onMainThread == [true])
        end()
        await Self.fromAnotherThread([end])
        await Self.turn()
        #expect(heard.times == 1)
    }

    // MARK: Closing

    @Test func closingCancelsTheSessionOnceAndNothingIsReportedAfterwards() async throws {
        let fake = Fake()
        let heard = Heard()
        let browser = try #require(open(fake, heard))
        browser.close()
        #expect(fake.cancels == 1)
        #expect(fake.events == ["make", "private?", "start", "cancel"])
        browser.close()
        browser.close()
        #expect(fake.cancels == 1)
        for end in fake.ends { end() }
        await Self.fromAnotherThread(fake.ends)
        await Self.turn()
        #expect(heard.times == 0)
        browser.close()
        #expect(fake.cancels == 1)
    }

    @Test func anEndOnItsWayWhenTheWindowIsClosedIsNotReported() async throws {
        let fake = Fake()
        let heard = Heard()
        let browser = try #require(open(fake, heard))
        let end = try #require(fake.ends.first)
        // The session is over, and the word of it is still waiting for the main thread.
        end()
        browser.close()
        #expect(fake.cancels == 1)
        await Self.turn()
        #expect(heard.times == 0)
    }

    @Test func aCancelThatReportsAnEndItselfIsNotReported() async throws {
        let fake = Fake()
        let heard = Heard()
        fake.endsWhenCancelled = true
        let browser = try #require(open(fake, heard))
        browser.close()
        #expect(heard.times == 0)
        await Self.turn()
        #expect(heard.times == 0)
        #expect(fake.cancels == 1)
    }

    @Test func afterTheEndClosingCancelsNothing() async throws {
        let fake = Fake()
        let heard = Heard()
        let browser = try #require(open(fake, heard))
        let end = try #require(fake.ends.first)
        end()
        await Self.turn()
        #expect(heard.times == 1)
        browser.close()
        browser.close()
        #expect(fake.cancels == 0)
        await Self.turn()
        #expect(heard.times == 1)
    }

    // MARK: How long the session is kept

    @Test func theSessionIsKeptUntilItEndsAndLetGoThen() async throws {
        let fake = Fake()
        let heard = Heard()
        var browser = open(fake, heard)
        #expect(browser != nil)
        #expect(fake.token != nil)
        // Whoever opened the window drops what it was given; the session stays, because its window is showing.
        browser = nil
        await Self.turn()
        #expect(fake.token != nil)
        let end = try #require(fake.ends.first)
        end()
        // Until the main thread has heard of the end, the session is still kept.
        #expect(fake.token != nil)
        await Self.turn()
        #expect(heard.times == 1)
        #expect(fake.token == nil)
    }

    @Test func theSessionIsLetGoWhenItsWindowIsClosed() throws {
        let fake = Fake()
        let heard = Heard()
        let browser = try #require(open(fake, heard))
        #expect(fake.token != nil)
        browser.close()
        #expect(fake.cancels == 1)
        #expect(fake.token == nil)
    }

    @Test func twoWindowsAreToldApart() async throws {
        let fake = Fake()
        let first = Heard()
        let second = Heard()
        let one = try #require(open(fake, first, Self.address, in: Window(number: 1)))
        let two = try #require(open(fake, second, Self.otherAddress, in: Window(number: 2)))
        #expect(fake.addresses == [Self.address, Self.otherAddress])
        #expect(fake.shownIn == [Window(number: 1), Window(number: 2)])
        #expect(fake.ends.count == 2)

        // The first is closed and the second ends by itself: only the second is reported, and only once.
        one.close()
        #expect(fake.cancels == 1)
        fake.ends[1]()
        await Self.turn()
        #expect(first.times == 0)
        #expect(second.times == 1)
        fake.ends[0]()
        await Self.turn()
        #expect(first.times == 0)
        #expect(second.times == 1)
        two.close()
        one.close()
        #expect(fake.cancels == 1)
    }

    // MARK: The system's own session

    @Test func theSystemsSessionIsSetToBePrivateBeforeAnythingShowsIt() async {
        let heard = Heard()
        let closed = heard.closed
        // The object is only built. Nothing here starts it or cancels it, so nothing is shown.
        let handle = Session.live.make(Self.address) {
            DispatchQueue.main.async { MainActor.assumeIsolated { closed() } }
        }
        #expect(handle.isPrivate())
        await Self.turn()
        // A session that was never shown has no end to report.
        #expect(heard.times == 0)
    }

    @Test func aSessionOfTheSystemsKindIsMadeForTheAddressWithTheUnusedSchemeAndPrivate() throws {
        let handle = Session.system(Quiet.self).make(Self.address) {}
        let quiet = try #require(Quiet.taken())
        #expect(quiet.address == Self.address)
        // The only address the session would take as an answer has the scheme nothing uses.
        let unused = try #require(URL(string: Session.unusedScheme + "://done"))
        #expect(quiet.callback.matchesURL(unused))
        #expect(!quiet.callback.matchesURL(Self.address))
        #expect(quiet.prefersEphemeralWebBrowserSession)
        #expect(handle.isPrivate())
        // Making it shows nothing, closes nothing and names no window yet.
        #expect(quiet.events.isEmpty)
        #expect(quiet.presentationContextProvider == nil)
        // Whether it is private is read from the session itself, each time it is asked.
        quiet.prefersEphemeralWebBrowserSession = false
        #expect(!handle.isPrivate())
    }

    @Test func startingASessionOfTheSystemsKindTellsItItsWindowAndStartsItOnce() throws {
        let window = Self.unshownWindow()
        let handle = Session.system(Quiet.self).make(Self.address) {}
        let quiet = try #require(Quiet.taken())
        #expect(handle.start(window))
        #expect(quiet.events == ["start"])
        #expect(quiet.wasPrivateAtStart == true)
        #expect(quiet.knewItsWindowAtStart == true)
        // The session holds what names its window weakly. It is still there while the handle is, and it
        // names the window the start was given.
        let front = try #require(quiet.presentationContextProvider)
        #expect(front.presentationAnchor(for: quiet) === window)
    }

    @Test func aStartTheSystemRefusesIsAnsweredAsRefused() throws {
        let handle = Session.system(Quiet.self).make(Self.address) {}
        let quiet = try #require(Quiet.taken())
        quiet.answer = false
        #expect(!handle.start(Self.unshownWindow()))
        #expect(quiet.events == ["start"])
    }

    @Test func cancellingASessionOfTheSystemsKindCancelsThatSession() throws {
        let handle = Session.system(Quiet.self).make(Self.address) {}
        let quiet = try #require(Quiet.taken())
        handle.cancel()
        #expect(quiet.events == ["cancel"])
    }

    @Test func theEndOfASessionOfTheSystemsKindIsPassedOnWithoutWhatItCarries() throws {
        let ends = AccountLoginRunnerTests.Kept<Int>(0)
        let handle = Session.system(Quiet.self).make(Self.address) { ends.change { $0 += 1 } }
        let quiet = try #require(Quiet.taken())
        #expect(ends.get() == 0)
        quiet.report(Self.otherAddress, nil)
        #expect(ends.get() == 1)
        quiet.report(nil, CocoaError(.userCancelled))
        #expect(ends.get() == 2)
        withExtendedLifetime(handle) {}
    }

    @Test func aWindowOfTheSystemsKindRunsFromItsOpeningToItsEnd() async throws {
        let window = Self.unshownWindow()
        let system = Session.system(Quiet.self)

        // One that the system ends, as when the person closes it.
        let first = Heard()
        let opened = Session.open(Self.address, anchor: { window }, closed: first.closed, system: system)
        let one = try #require(opened)
        let ended = try #require(Quiet.taken())
        #expect(ended.address == Self.address)
        #expect(ended.events == ["start"])
        ended.report(nil, CocoaError(.userCancelled))
        #expect(first.times == 0)
        await Self.turn()
        #expect(first.times == 1)
        #expect(first.onMainThread == [true])
        one.close()
        #expect(ended.events == ["start"])

        // One that the app closes; what the system says afterwards is not passed on.
        let second = Heard()
        let reopened = Session.open(Self.otherAddress, anchor: { window }, closed: second.closed, system: system)
        let two = try #require(reopened)
        let closed = try #require(Quiet.taken())
        #expect(closed.address == Self.otherAddress)
        two.close()
        two.close()
        #expect(closed.events == ["start", "cancel"])
        closed.report(nil, CocoaError(.userCancelled))
        await Self.turn()
        #expect(second.times == 0)
        #expect(first.times == 1)

        // One the system refuses to show: nothing is opened and nothing is ever reported.
        let third = Heard()
        let none = Session.open(Self.address, anchor: { window }, closed: third.closed,
                                system: Session.system(Refused.self))
        #expect(none == nil)
        let unshown = try #require(Quiet.taken())
        #expect(unshown.events == ["start"])
        unshown.report(nil, nil)
        await Self.turn()
        #expect(third.times == 0)
    }

    @Test func whatTheSystemReportsAtTheEndIsDroppedAndOnlyTheEndIsPassedOn() async {
        let ends = AccountLoginRunnerTests.Kept<Int>(0)
        // What the system is given to call takes its two values and hands nothing back.
        let report: @Sendable (URL?, (any Error)?) -> Void = Session.dropping { ends.change { $0 += 1 } }
        #expect(ends.get() == 0)
        report(nil, nil)
        #expect(ends.get() == 1)
        // Whatever it is called with, an address or an error, it says the same one thing.
        report(Self.otherAddress, nil)
        report(nil, CocoaError(.userCancelled))
        report(Self.address, CocoaError(.fileNoSuchFile))
        #expect(ends.get() == 4)
        await Self.fromAnotherThread([{ report(nil, nil) }])
        #expect(ends.get() == 5)
    }

    @Test func theCallbackSchemeIsOneNothingUses() throws {
        let scheme = Session.unusedScheme
        #expect(scheme == "ornetic-login-window-unused")
        // It is a scheme the system can take, and not one a web address has.
        let first = try #require(scheme.unicodeScalars.first)
        #expect(("a"..."z").contains(first))
        #expect(scheme.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || $0 == "-" })
        #expect(URL(string: scheme + "://done")?.scheme == scheme)
        #expect(!["http", "https", "file", "about", "data", "javascript"].contains(scheme))
    }
}
