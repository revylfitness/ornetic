import Foundation
import Testing
@testable import ProfileKit
@testable import DeckPresenter
@testable import ProfileDeckUI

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
