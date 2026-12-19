import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// A window that says so when it is told to close, before it closes.
private final class SayingWindow: NSWindow {
    var whenClosing: (@MainActor () -> Void)?

    override func close() {
        whenClosing?()
        super.close()
    }
}

/// Holds a host for the closures that are handed to that host when it is made.
@MainActor private final class LoginHostBox {
    var host: AccountLoginWindowHost?
}

/// The login window: the host that puts it up and takes it away, what the window shows for each state of a
/// login, and what each of its buttons asks the coordinator to do.
///
/// No window here reaches the screen. Each one is made and closed without ever being shown.
@Suite @MainActor struct AccountLoginWindowTests {
    typealias Drawn = AccountLoginWindowView
    typealias Button = AccountLoginWindow.Button

    /// Does what the red button does to a window. A window that was never shown is told the same way.
    static func personCloses(_ window: NSWindow) throws {
        // A window that frees itself on closing would be freed twice here, so that is ruled out first.
        try #require(!window.isReleasedWhenClosed)
        window.close()
    }

    static func window(lines: [String] = [], hint: String? = nil, end: AccountLoginWindow.End? = nil,
                       buttons: [Button] = []) -> AccountLoginWindow {
        AccountLoginWindow(title: AccountLoginText.title("Work"), reference: CoordParts.ref(.claude), name: "Work",
                           lines: lines, code: nil, hint: hint, end: end, buttons: buttons)
    }

    /// A login that was cancelled and has come to rest on its end screen.
    static func cancelled(_ tool: Identity.Tool = .claude) throws -> CoordRig {
        let r = CoordRig(tool)
        r.toBrowser()
        r.c.cancel()
        r.toolEnds()
        r.parts.settle()
        try #require(r.c.state == .ended)
        try #require(r.buttons == [.close, .openTerminal, .tryAgain])
        return r
    }

    // MARK: The host

    @Test func showingPutsUpOneWindowThatIsNotRestored() throws {
        let placed = WiringCount()
        let closed = WiringCount()
        let host = offScreenLoginHost(placed)
        #expect(host.window == nil)
        host.show(title: AccountLoginText.title("Work")) { closed.n += 1 }
        let window = try #require(host.window)
        #expect(window.title == AccountLoginText.title("Work"))
        #expect(window.title == "Log In — Work")
        #expect(!window.isRestorable)
        #expect(!window.isReleasedWhenClosed)
        #expect(!window.isVisible)
        #expect(window.delegate != nil)
        #expect(placed.n == 1)
        #expect(closed.n == 0)
        host.close()
    }

    @Test func theTitleAskedForWinsOverTheInsidesOwn() throws {
        let host = offScreenLoginHost()
        host.content = {
            let inside = NSViewController()
            inside.view = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
            inside.title = "The inside's title"
            return inside
        }
        host.show(title: AccountLoginText.title("Work")) {}
        let window = try #require(host.window)
        #expect(window.contentViewController != nil)
        #expect(window.title == "Log In — Work")
        host.close()
    }

    @Test func theWindowTheHostMakesItselfIsAnOrdinaryOne() throws {
        let plain = AccountLoginWindowHost.plainWindow()
        #expect(plain.styleMask.contains(.titled))
        #expect(plain.styleMask.contains(.closable))
        #expect(!plain.styleMask.contains(.resizable))
        #expect(!plain.isVisible)

        let placed = WiringCount()
        let host = AccountLoginWindowHost(place: { _ in placed.n += 1 })
        host.show(title: "Shown") {}
        let window = try #require(host.window)
        #expect(window.styleMask.contains(.titled))
        #expect(window.styleMask.contains(.closable))
        #expect(!window.isRestorable)
        #expect(!window.isReleasedWhenClosed)
        #expect(!window.isVisible)
        #expect(placed.n == 1)
        host.close()
        #expect(host.window == nil)
    }

    @Test func thePersonClosingTheWindowIsToldOnce() throws {
        let closed = WiringCount()
        let host = offScreenLoginHost()
        host.show(title: "Shown") { closed.n += 1 }
        let window = try #require(host.window)
        try Self.personCloses(window)
        #expect(closed.n == 1)
        #expect(host.window == nil)
        #expect(window.delegate == nil)
        // Nothing more is told, whoever closes what is left.
        try Self.personCloses(window)
        host.close()
        #expect(closed.n == 1)
        #expect(host.window == nil)
    }

    @Test func theProgramClosingTheWindowTellsNobody() throws {
        let closed = WiringCount()
        let host = offScreenLoginHost()
        host.show(title: "Shown") { closed.n += 1 }
        let window = try #require(host.window)
        host.close()
        #expect(host.window == nil)
        #expect(window.delegate == nil)
        #expect(closed.n == 0)
        try Self.personCloses(window)
        host.close()
        #expect(closed.n == 0)
    }

    @Test func closingWithNothingUpDoesNothing() {
        let placed = WiringCount()
        let host = offScreenLoginHost(placed)
        host.close()
        host.close()
        #expect(host.window == nil)
        #expect(placed.n == 0)
    }

    @Test func aSecondWindowTakesThePlaceOfTheFirstWithoutAWord() throws {
        let placed = WiringCount()
        let first = WiringCount()
        let second = WiringCount()
        let host = offScreenLoginHost(placed)
        host.show(title: "First") { first.n += 1 }
        let old = try #require(host.window)
        host.show(title: "Second") { second.n += 1 }
        let new = try #require(host.window)
        #expect(old !== new)
        #expect(new.title == "Second")
        #expect(old.delegate == nil)
        #expect(placed.n == 2)
        #expect(first.n == 0)
        #expect(second.n == 0)
        // The window that was replaced has nothing left to say.
        try Self.personCloses(old)
        #expect(first.n == 0)
        #expect(second.n == 0)
        #expect(host.window === new)
        try Self.personCloses(new)
        #expect(first.n == 0)
        #expect(second.n == 1)
        #expect(host.window == nil)
    }

    @Test func aNewWindowIsInItsPlaceBeforeTheOldOneGoes() throws {
        let log = WiringCount()
        let first = WiringCount()
        let second = WiringCount()
        let box = LoginHostBox()
        /// The title of the window the host says is up, at the moment of asking.
        func up() -> String { box.host?.window?.title ?? "none" }
        let host = AccountLoginWindowHost(
            makeWindow: {
                log.n += 1
                let number = log.n
                log.notes.append("make \(number), up: \(up())")
                let made = SayingWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                                        styleMask: [.titled, .closable], backing: .buffered, defer: true)
                made.whenClosing = { log.notes.append("close \(number), up: \(up())") }
                return made
            },
            place: { log.notes.append("place \($0.title), up: \(up())") })
        box.host = host
        host.content = {
            log.notes.append("inside, up: \(up())")
            return nil
        }

        host.show(title: "First") { first.n += 1 }
        let old = try #require(host.window)
        #expect(log.notes == ["make 1, up: none", "inside, up: none", "place First, up: First"])
        log.notes = []
        host.show(title: "Second") { second.n += 1 }
        let new = try #require(host.window)
        #expect(old !== new)
        // The first window is up until the second is in its place, and it is closed only after that: at no point
        // is there no login window.
        #expect(log.notes == ["make 2, up: First", "inside, up: First", "place Second, up: Second",
                              "close 1, up: Second"])
        // The window that went was not closed by the person, so nobody is told.
        #expect(first.n == 0)
        #expect(second.n == 0)
        #expect(old.delegate == nil)
        #expect(new.delegate != nil)
        #expect(host.window === new)

        log.notes = []
        host.close()
        #expect(log.notes == ["close 2, up: none"])
        #expect(first.n == 0)
        #expect(second.n == 0)
        #expect(host.window == nil)
    }

    @Test func aWindowCanBeShownAgainAfterItWasClosed() throws {
        let closed = WiringCount()
        let host = offScreenLoginHost()
        host.show(title: "First") { closed.n += 1 }
        try Self.personCloses(try #require(host.window))
        host.show(title: "Second") { closed.n += 10 }
        let window = try #require(host.window)
        #expect(window.title == "Second")
        try Self.personCloses(window)
        #expect(closed.n == 11)
    }

    @Test func theInsideGoesInAndTheTitleStays() throws {
        let asked = WiringCount()
        let host = offScreenLoginHost()
        // Nothing to give: the window goes up empty.
        host.content = {
            asked.n += 1
            return nil
        }
        host.show(title: "Empty") {}
        #expect(try #require(host.window).contentViewController == nil)
        #expect(asked.n == 1)

        let inside = NSViewController()
        inside.view = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        inside.title = "Inside"
        host.content = {
            asked.n += 1
            return inside
        }
        host.show(title: AccountLoginText.title("Work")) {}
        let window = try #require(host.window)
        #expect(window.contentViewController === inside)
        #expect(window.title == AccountLoginText.title("Work"))
        #expect(asked.n == 2)
        host.close()
    }

    @Test func theInsideIsTheLoginsView() {
        let r = CoordRig()
        let made = AccountLoginWindowHost.controller(for: r.c)
        #expect(made is NSHostingController<AccountLoginWindowView>)
    }

    // MARK: What the window shows

    @Test func duringAnAttemptTheSentencesComeFirstAndTheHintLast() {
        let shown = Self.window(lines: ["One.", "Two."], hint: "A hint.", buttons: [.cancel, .openTerminal])
        #expect(Drawn.rows(shown) == [
            Drawn.Row(id: "login.window.line.0", text: "One.", kind: .line),
            Drawn.Row(id: "login.window.line.1", text: "Two.", kind: .line),
            Drawn.Row(id: "login.window.hint", text: "A hint.", kind: .hint),
        ])
        let plain = Self.window(lines: ["One."])
        #expect(Drawn.rows(plain) == [Drawn.Row(id: "login.window.line.0", text: "One.", kind: .line)])
        #expect(Drawn.rows(Self.window()).isEmpty)
    }

    @Test func theEndScreenShowsItsResultAndStateAndNothingElse() {
        let end = AccountLoginWindow.End(result: "It ended.", stateLine: "This is the state.")
        let shown = Self.window(lines: ["One.", "Two."], hint: "A hint.", end: end, buttons: [.close])
        #expect(Drawn.rows(shown) == [
            Drawn.Row(id: "login.window.result", text: "It ended.", kind: .result),
            Drawn.Row(id: "login.window.state", text: "This is the state.", kind: .state),
        ])
    }

    @Test func theRowsOfARealAttemptAreItsSentences() throws {
        let r = CoordRig()
        r.toBrowser()
        let shown = try #require(r.c.window)
        try #require(shown.code == nil)
        let rows = Drawn.rows(shown)
        #expect(rows.filter { $0.kind == .line }.map(\.text) == shown.lines)
        #expect(rows.filter { $0.kind == .hint }.map(\.text) == [shown.hint].compactMap { $0 })
        #expect(rows.count == shown.lines.count + (shown.hint == nil ? 0 : 1))
        #expect(Set(rows.map(\.id)).count == rows.count)

        let ended = try Self.cancelled()
        let end = try #require(ended.c.window)
        #expect(Drawn.rows(end).map(\.id) == ["login.window.result", "login.window.state"])
        #expect(Drawn.rows(end).map(\.text) == [AccountLoginText.cancelled, try #require(ended.stateLine)])
    }

    @Test func theCodeSitsBetweenItsTwoSentences() throws {
        let r = CoordRig(.codex)
        r.toBrowser()
        let shown = try #require(r.c.window)
        let code = try #require(shown.code)
        try #require(code.shown() == AccountLoginPromptTests.code)
        let rows = Drawn.rows(shown)
        var ids = shown.lines.indices.map { "login.window.line.\($0)" }
        ids += ["login.window.code.before", "login.window.code", "login.window.code.after"]
        if shown.hint != nil { ids.append("login.window.hint") }
        #expect(rows.map(\.id) == ids)
        let at = try #require(rows.firstIndex { $0.id == "login.window.code" })
        #expect(rows[at].kind == .code(code))
        #expect(rows[at].text.isEmpty)
        #expect(rows[at - 1] == Drawn.Row(id: "login.window.code.before", text: AccountLoginText.enterCode, kind: .line))
        #expect(rows[at + 1] == Drawn.Row(id: "login.window.code.after", text: AccountLoginText.onlyIfYouStarted, kind: .line))
        // The code's characters are in no row's text: they are asked for only where the code is drawn.
        #expect(!rows.contains { $0.text.contains(AccountLoginPromptTests.code) })
        #expect(rows.filter { if case .code = $0.kind { true } else { false } }.count == 1)

        // The moment the attempt stops, the code is gone from the window.
        r.c.cancel()
        let stopping = try #require(r.c.window)
        #expect(!Drawn.rows(stopping).contains { $0.id.hasPrefix("login.window.code") })
    }

    @Test func everyButtonHasItsOwnIdentifier() {
        #expect(Drawn.identifier(.cancel) == "login.window.button.cancel")
        #expect(Drawn.identifier(.openTerminal) == "login.window.button.terminal")
        #expect(Drawn.identifier(.close) == "login.window.button.close")
        #expect(Drawn.identifier(.tryAgain) == "login.window.button.tryAgain")
    }

    // MARK: What the buttons do

    @Test func cancelStopsTheAttempt() throws {
        let r = CoordRig()
        r.toBrowser()
        let shown = try #require(r.c.window)
        try #require(shown.buttons.contains(.cancel))
        Drawn.press(.cancel, in: shown, r.c)
        #expect(r.c.state == .stopping)
        r.toolEnds()
        r.parts.settle()
        #expect(r.c.state == .ended)
        #expect(r.result == AccountLoginText.cancelled)
        #expect(r.terminals.isEmpty)
    }

    @Test func closeTakesTheEndScreenAway() throws {
        let r = try Self.cancelled()
        let shown = try #require(r.c.window)
        Drawn.press(.close, in: shown, r.c)
        #expect(r.c.state == .idle)
        #expect(r.c.window == nil)
        #expect(r.trace.last == "window.close")
        r.parts.settle()
        #expect(r.terminals.isEmpty)
        #expect(r.count("window.show") == 1)
    }

    @Test func openTerminalOnTheEndScreenOpensTerminalForTheSameAccount() throws {
        let r = try Self.cancelled()
        let shown = try #require(r.c.window)
        Drawn.press(.openTerminal, in: shown, r.c)
        // The end screen stays up until Terminal has opened.
        #expect(r.c.window != nil)
        r.parts.settle()
        #expect(r.c.window == nil)
        #expect(r.terminals == [r.checked(.noLogin)])
        #expect(r.count("window.show") == 1)
        #expect(r.refusals.isEmpty)
    }

    @Test func openTerminalDuringAnAttemptStopsItFirst() throws {
        let r = CoordRig()
        r.toBrowser()
        let shown = try #require(r.c.window)
        try #require(shown.buttons.contains(.openTerminal))
        Drawn.press(.openTerminal, in: shown, r.c)
        #expect(r.c.state == .stopping)
        #expect(r.terminals.isEmpty)
        r.toolEnds()
        r.parts.settle()
        #expect(r.terminals == [r.checked(.noLogin)])
        #expect(r.count("window.show") == 1)
    }

    @Test func tryAgainStartsAnotherAttemptForTheSameAccount() throws {
        let r = try Self.cancelled()
        let shown = try #require(r.c.window)
        Drawn.press(.tryAgain, in: shown, r.c)
        r.parts.settle()
        #expect(r.count("window.show") == 2)
        #expect(r.terminals.isEmpty)
        #expect(r.c.window?.reference == r.ref)
        #expect(r.c.window?.name == r.name)
    }

    @Test func theButtonsHandBackTheAccountTheWindowWasDrawnFor() throws {
        // An end screen drawn for another folder starts nothing.
        for button in [Button.openTerminal, .tryAgain] {
            let r = try Self.cancelled()
            var shown = try #require(r.c.window)
            shown.reference = staleCopy(shown.reference)
            let before = r.trace
            Drawn.press(button, in: shown, r.c)
            r.parts.settle()
            #expect(r.trace == before)
            #expect(r.c.state == .ended)
            #expect(r.terminals.isEmpty)
        }
        // During an attempt, such a press is refused and the attempt goes on.
        let r = CoordRig()
        r.toBrowser()
        var shown = try #require(r.c.window)
        shown.reference = staleCopy(shown.reference)
        shown.name = "Other"
        Drawn.press(.openTerminal, in: shown, r.c)
        #expect(r.c.state == .browserOpen)
        #expect(r.refusals == [AccountLoginText.failure(.accountChanged, tool: .claude, account: "Other")])
        #expect(r.terminals.isEmpty)
        r.c.cancel()
        r.toolEnds()
        r.parts.settle()
    }

    @Test func theButtonsUseTheNameTheWindowCarries() throws {
        // The coordinator keeps the name it started with, whatever name a press brings.
        let r = try Self.cancelled()
        var shown = try #require(r.c.window)
        shown.name = "Renamed"
        Drawn.press(.openTerminal, in: shown, r.c)
        r.parts.settle()
        #expect(r.terminals == [r.checked(.noLogin)])
    }

    @Test func eachButtonAsksForItsOwnThing() throws {
        // On one end screen, each of the three buttons leads somewhere else.
        var seen: [Button: [String]] = [:]
        for button in [Button.close, .openTerminal, .tryAgain] {
            let r = try Self.cancelled()
            let shown = try #require(r.c.window)
            let before = r.trace.count
            Drawn.press(button, in: shown, r.c)
            r.parts.settle()
            seen[button] = Array(r.trace[before...]).filter { ["window.show", "window.close", "terminal"].contains($0) }
        }
        #expect(seen[.close] == ["window.close"])
        // Terminal opens before the end screen goes, and a new attempt's window takes its place without a close.
        #expect(seen[.openTerminal] == ["terminal", "window.close"])
        #expect(seen[.tryAgain] == ["window.show"])
        // Cancel on an end screen does nothing at all.
        let r = try Self.cancelled()
        let before = r.trace
        Drawn.press(.cancel, in: try #require(r.c.window), r.c)
        r.parts.settle()
        #expect(r.trace == before)
        #expect(r.c.state == .ended)
    }
}
