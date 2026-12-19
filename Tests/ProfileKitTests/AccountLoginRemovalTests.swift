import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

/// A login lock whose giving back waits until it is let go, so a test can look around while the lock is still out.
final class WaitingRelease: @unchecked Sendable {   // `waiting` is read and written only while holding `guardian`
    private let guardian = NSLock()
    private var waiting = false
    private let gate = DispatchSemaphore(value: 0)

    /// Whether the giving back was reached and is waiting.
    var isWaiting: Bool { guardian.withLock { waiting } }

    /// Lets the giving back go on. Asking twice does no harm.
    func letGo() { gate.signal() }

    var hold: AccountLoginHold {
        var hold = LoginStandIn.idleHold
        hold.release = {
            self.guardian.withLock { self.waiting = true }
            self.gate.wait()
            self.guardian.withLock { self.waiting = false }
        }
        return hold
    }
}

/// Remove Account and the login lock: the removal runs only while the lock is held, the lock is given back
/// whatever the removal said, and without the lock nothing is removed and the person is told why.
///
/// Every removal here is aimed at a default account. A removal refuses a default account before it moves
/// anything, so no folder can leave its place, whatever these tests or the code under them get wrong.
@Suite @MainActor struct AccountLoginRemovalTests {
    static let slug = "codex"

    /// The account the removals are aimed at, after making sure a removal refuses it before moving anything.
    static func target(_ m: AppModel) throws -> Identity {
        let input = try #require(m.input)
        let i = try #require(m.identity(slug))
        try #require(i.isDefault)
        try #require(i.tool == .codex)
        try #require(!LinkInspector.isSource(folder: i.dir, source: input.shared.folder))
        return i
    }

    /// What a removal says when it refuses a default account.
    static var refusedDefault: String {
        Copy.scrub(PDError.refused("The default profile can't be removed").localizedDescription)
    }

    static func text(_ failure: AccountLoginFailure, _ account: String) -> String {
        AccountLoginText.failure(failure, tool: .codex, account: account)
    }

    /// Makes the model ask `parts` for the lock, which notes the asking and gives a lock that notes its release.
    static func countLock(_ m: AppModel, _ parts: CoordParts) {
        m.loginWiring.removalLock = {
            parts.note("ask")
            return .taken(parts.hold())
        }
    }

    // MARK: The lock is given

    @Test func theRemovalRunsUnderTheLockAndTheLockIsGivenBack() async throws {
        let rig = try WiringRig(.codex)
        defer { rig.cleanUp() }
        let i = try Self.target(rig.m)
        let parts = CoordParts()
        Self.countLock(rig.m, parts)
        let said = await rig.m.underRemovalLock(i) {
            parts.note("removal")
            return "It said this."
        }
        #expect(said == "It said this.")
        #expect(parts[\.trace] == ["ask", "removal", "lock.release"])

        let quiet = await rig.m.underRemovalLock(i) {
            parts.note("removal")
            return nil
        }
        #expect(quiet == nil)
        #expect(parts[\.trace] == ["ask", "removal", "lock.release", "ask", "removal", "lock.release"])
    }

    @Test func aRemovalThatFailsStillGivesTheLockBack() async throws {
        let rig = try WiringRig(.codex)
        defer { rig.cleanUp() }
        let i = try Self.target(rig.m)
        let parts = CoordParts()
        Self.countLock(rig.m, parts)
        let said = await rig.m.removeAccount(Self.slug, deleteLogin: false)
        #expect(said == Self.refusedDefault)
        #expect(parts[\.trace] == ["ask", "lock.release"])
        #expect(rig.m.identity(Self.slug) != nil)
        #expect(FileManager.default.fileExists(atPath: i.dir.path))
        #expect(!rig.m.busy)
    }

    @Test func theStandInGivesTheLockUnlessToldOtherwise() async throws {
        let rig = try WiringRig(.codex)
        defer { rig.cleanUp() }
        let i = try Self.target(rig.m)
        let ran = WiringCount()
        let said = await rig.m.underRemovalLock(i) {
            ran.n += 1
            return nil
        }
        #expect(said == nil)
        #expect(ran.n == 1)

        // A lock the stand-in was told to give is the one that is used, and it is given back.
        let parts = CoordParts()
        rig.standIn.set { $0.removalLock = .taken(parts.hold()) }
        #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.refusedDefault)
        #expect(parts[\.trace] == ["lock.release"])
        // The lock a Log In press asks for is another answer of the stand-in.
        rig.standIn.set { $0.lock = .anotherCopy }
        #expect(await rig.m.underRemovalLock(i) { nil } == nil)
        #expect(parts[\.trace] == ["lock.release", "lock.release"])
    }

    // MARK: The lock is not given

    @Test func withoutTheLockNothingIsRemoved() async throws {
        let answers: [(AccountLoginTake, AccountLoginFailure)] = [
            (.anotherCopy, .anotherRunning), (.leftoverProcess, .stopUnconfirmed), (.damagedRecord, .damagedRecord),
            (.failed, .notSafe), (.heldHere(.decision), .notSafe), (.heldHere(.removal), .notSafe),
            (.heldHere(.gate), .notSafe), (.heldHere(.attempt), .finishFirst),
        ]
        for (answer, failure) in answers {
            let rig = try WiringRig(.codex)
            defer { rig.cleanUp() }
            let i = try Self.target(rig.m)
            rig.standIn.set { $0.removalLock = answer }
            let ran = WiringCount()
            let said = await rig.m.underRemovalLock(i) {
                ran.n += 1
                return nil
            }
            #expect(said == Self.text(failure, Copy.name(i)), "\(failure)")
            #expect(ran.n == 0, "\(failure)")
            #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.text(failure, Copy.name(i)), "\(failure)")
            #expect(rig.m.identity(Self.slug) != nil)
            #expect(FileManager.default.fileExists(atPath: i.dir.path))
            #expect(!rig.m.busy)
        }
    }

    @Test func aModelWithoutPartsRemovesNothing() async throws {
        for attach in [false, true] {
            let rig = try WiringRig(.codex, attach: false)
            defer { rig.cleanUp() }
            let i = try Self.target(rig.m)
            if attach { try #require(rig.m.attachLogin(.refusing) == .refusing) }
            let ran = WiringCount()
            let said = await rig.m.underRemovalLock(i) {
                ran.n += 1
                return nil
            }
            #expect(said == Self.text(.notSafe, Copy.name(i)))
            #expect(ran.n == 0)
            #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.text(.notSafe, Copy.name(i)))
            #expect(rig.m.identity(Self.slug) != nil)
        }
    }

    // MARK: A login is running

    @Test func aRunningLoginComesFirst() async throws {
        for state in CoordRig.active {
            let rig = try WiringRig(.codex, attach: false)
            defer { rig.cleanUp() }
            let i = try Self.target(rig.m)
            let asked = CoordParts()
            Self.countLock(rig.m, asked)
            let r = CoordRig()
            rig.m.login = r.c
            r.to(state)
            try #require(r.c.state == state)
            let ran = WiringCount()
            let said = await rig.m.underRemovalLock(i) {
                ran.n += 1
                return nil
            }
            // The sentence names the account whose login is running, not the one that was to be removed.
            #expect(said == Self.text(.finishFirst, r.name), "\(state)")
            #expect(ran.n == 0, "\(state)")
            #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.text(.finishFirst, r.name), "\(state)")
            #expect(asked[\.trace].isEmpty, "\(state)")
            #expect(rig.m.identity(Self.slug) != nil)
            #expect(r.c.state == state, "\(state)")
        }
    }

    @Test func aLoginThatIsStoppingComesFirst() async throws {
        let rig = try WiringRig(.codex, attach: false)
        defer { rig.cleanUp() }
        _ = try Self.target(rig.m)
        let asked = CoordParts()
        Self.countLock(rig.m, asked)
        let r = CoordRig()
        rig.m.login = r.c
        r.toBrowser()
        r.c.cancel()
        try #require(r.c.state == .stopping)
        #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.text(.finishFirst, r.name))
        #expect(asked[\.trace].isEmpty)

        // Once the login has ended, the lock is what decides again.
        r.toolEnds()
        r.parts.settle()
        try #require(r.c.state == .ended)
        #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.refusedDefault)
        #expect(asked[\.trace] == ["ask", "lock.release"])
    }

    @Test func theSentenceNamesTheLoginEvenWhenItsWindowIsGone() async throws {
        let rig = try WiringRig(.codex, attach: false)
        defer { rig.cleanUp() }
        let i = try Self.target(rig.m)
        let r = CoordRig()
        rig.m.login = r.c
        r.to(.browserOpen)
        r.parts.closeWindow()
        try #require(r.c.state == .stopping)
        try #require(r.c.window == nil)
        // Nothing was noted when the window went up, so the account that was to be removed is named.
        #expect(await rig.m.underRemovalLock(i) { nil } == Self.text(.finishFirst, Copy.name(i)))
        rig.m.loginWiring.attemptName = "Noted"
        #expect(await rig.m.underRemovalLock(i) { nil } == Self.text(.finishFirst, "Noted"))
        #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.text(.finishFirst, "Noted"))
    }

    @Test func aDecisionInFlightIsAnsweredByTheLock() async throws {
        let rig = try WiringRig(.codex, attach: false)
        defer { rig.cleanUp() }
        let i = try Self.target(rig.m)
        let asked = CoordParts()
        rig.m.loginWiring.removalLock = {
            asked.note("ask")
            return .heldHere(.decision)
        }
        let r = CoordRig()
        rig.m.login = r.c
        r.press()
        try #require(r.c.state == .deciding)
        #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.text(.notSafe, Copy.name(i)))
        #expect(asked[\.trace] == ["ask"])
        #expect(rig.m.identity(Self.slug) != nil)
    }

    // MARK: The stand-in's lock while a press has it

    @Test func theStandInRemembersALockItGave() throws {
        let standIn = LoginStandIn()
        func free() -> Bool { if case .taken = standIn.removalTake() { true } else { false } }
        func inUse() -> AccountLoginLock.Purpose? { if case .heldHere(let purpose) = standIn.removalTake() { purpose } else { nil } }
        #expect(free())

        guard case .taken(let first) = standIn.take() else {
            Issue.record("the lock was not given")
            return
        }
        #expect(inUse() == .decision)
        #expect(first.turnIntoAttempt())
        #expect(inUse() == .attempt)
        // An answer that was told wins over what the stand-in remembers.
        standIn.set { $0.removalLock = .anotherCopy }
        if case .anotherCopy = standIn.removalTake() {} else { Issue.record("the answer that was told was not given") }
        standIn.set { $0.removalLock = nil }
        #expect(inUse() == .attempt)
        first.release()
        #expect(free())

        // A lock that would not turn into an attempt's stays a decision's, and what it was given with is still called.
        let parts = CoordParts()
        var stubborn = parts.hold()
        stubborn.turnIntoAttempt = { false }
        standIn.set { $0.lock = .taken(stubborn) }
        guard case .taken(let second) = standIn.take() else {
            Issue.record("the lock was not given")
            return
        }
        #expect(!second.turnIntoAttempt())
        #expect(inUse() == .decision)
        // A second lock out at the same time is counted by itself.
        standIn.set { $0.lock = nil }
        guard case .taken(let third) = standIn.take() else {
            Issue.record("the lock was not given")
            return
        }
        #expect(third.turnIntoAttempt())
        #expect(inUse() == .attempt)
        third.release()
        #expect(inUse() == .decision)
        #expect(parts[\.trace].isEmpty)
        second.release()
        #expect(parts[\.trace] == ["lock.release"])
        #expect(free())

        // A press that was not given the lock leaves nothing out.
        standIn.set { $0.lock = .failed }
        if case .failed = standIn.take() {} else { Issue.record("the answer that was told was not given") }
        #expect(free())
    }

    @Test func aDecisionThatHasTheLockKeepsARemovalOut() async throws {
        let rig = try WiringRig(.codex)
        defer { rig.cleanUp() }
        let i = try Self.target(rig.m)
        let reference = try rig.reference(Self.slug)
        // The decision's work runs on another thread and stops where it gives the lock back. Work that is only
        // kept has not asked for the lock yet, so this is the one way to have the lock out during a decision.
        let waiting = WaitingRelease()
        defer { waiting.letGo() }
        rig.standIn.set {
            $0.evidence[Self.slug] = CoordParts.nothing
            $0.switchOn = false
            $0.lock = .taken(waiting.hold)
            $0.offMain = { job in DispatchQueue.global().async(execute: job) }
        }
        rig.m.logIn(Self.slug, reference: reference)
        #expect(rig.m.login.state == .deciding)
        await waitUntil("the decision to reach giving the lock back") { waiting.isWaiting }
        try #require(waiting.isWaiting)
        try #require(rig.m.login.state == .deciding)

        let ran = WiringCount()
        let said = await rig.m.underRemovalLock(i) {
            ran.n += 1
            return nil
        }
        #expect(said == Self.text(.notSafe, Copy.name(i)))
        #expect(ran.n == 0)
        #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.text(.notSafe, Copy.name(i)))
        #expect(rig.m.identity(Self.slug) != nil)
        #expect(FileManager.default.fileExists(atPath: i.dir.path))
        #expect(!rig.m.busy)
        // The decision is still where it was, and nothing came of the press yet.
        #expect(waiting.isWaiting)
        #expect(rig.m.login.state == .deciding)
        #expect(rig.log.isEmpty)

        // Once the decision has given the lock back and returned, a removal is let in again. It then stops where
        // a default account is refused.
        waiting.letGo()
        await waitUntil("the decision to return") { rig.m.login.state == .idle }
        #expect(rig.log == ["login \(Self.slug)"])
        let after = await rig.m.underRemovalLock(i) {
            ran.n += 1
            return nil
        }
        #expect(after == nil)
        #expect(ran.n == 1)
        #expect(await rig.m.removeAccount(Self.slug, deleteLogin: false) == Self.refusedDefault)
        #expect(rig.m.identity(Self.slug) != nil)
        #expect(FileManager.default.fileExists(atPath: i.dir.path))
    }

    // MARK: The real lock, in a temporary folder

    @Test func theRealLockIsHeldOnceAndGivenBack() throws {
        let rig = try WiringRig(.codex, attach: false)
        defer { rig.cleanUp() }
        let env = rig.m.env
        try #require(env.appSupport.standardizedFileURL.path.hasPrefix(env.home.standardizedFileURL.path + "/"))
        let ask = AppModel.realRemovalLock(env)
        guard case .taken(let hold) = ask() else {
            Issue.record("the lock was not given")
            return
        }
        // Nothing can be started under a lock that was taken for a removal.
        #expect(!hold.turnIntoAttempt())
        #expect(!hold.removeRecord())
        if case .heldHere(.removal) = ask() {} else { Issue.record("a second asking was not told the lock is held here") }
        hold.release()
        guard case .taken(let again) = ask() else {
            Issue.record("the lock was not given back")
            return
        }
        again.release()
    }

    @Test func realDataIsGuardedByTheRealLock() async throws {
        for asked in LoginPartsRule.Parts.allCases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-removal-" + UUID().uuidString)
            var deps = try Deps.demo(.codex, root: root)
            defer { try? FileManager.default.removeItem(at: root) }
            deps.isDemo = false
            let m = AppModel(deps: deps, actions: RecordedActions(chosenFolder: nil))
            m.loadNow()
            let env = m.env
            try #require(env.appSupport.standardizedFileURL.path.hasPrefix(env.home.standardizedFileURL.path + "/"))
            let i = try Self.target(m)
            // Nothing is pressed here: only the lock is asked, and it lives in the temporary folder.
            // That is what makes live parts on data that is not demo data safe in this test: the app's own
            // folder was just shown to lie under the temporary home, and the part that looks for a stored login
            // in the Keychain is only asked by a press, and no press is made.
            try #require(m.attachLogin(asked) == (asked == .live ? .live : .refusing))
            let ask = AppModel.realRemovalLock(env)
            let seen = WiringCount()
            let said = await m.underRemovalLock(i) {
                if case .heldHere(.removal) = ask() { seen.n += 1 }
                return "It ran."
            }
            #expect(said == "It ran.", "\(asked)")
            #expect(seen.n == 1, "\(asked)")
            guard case .taken(let hold) = ask() else {
                Issue.record("the lock was not given back")
                continue
            }
            // While someone else holds the lock, nothing is removed.
            let ran = WiringCount()
            let refused = await m.underRemovalLock(i) {
                ran.n += 1
                return nil
            }
            #expect(refused == Self.text(.notSafe, Copy.name(i)), "\(asked)")
            #expect(ran.n == 0, "\(asked)")
            hold.release()
        }
    }
}
