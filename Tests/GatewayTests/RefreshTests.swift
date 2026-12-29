import XCTest
import AsyncHTTPClient
import GatewayCore
import GatewayControl
@testable import GatewayRuntime

final class RefreshTests: XCTestCase {
    private func makeVault() throws -> GatewayVault {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-" + UUID().uuidString)
        let vault = try GatewayVault.rehearsal(dir)
        _ = try vault.bootstrap(port: 0)
        try vault.change { state in
            for id in ["one", "two", "other"] {
                let provider: GatewayProvider = id == "other" ? .codex : .claude
                state.accounts.append(.init(id: id, index: id, name: id, provider: provider, models: nil))
                var grant = GatewayGrant(.oauth, token: "private-access-" + id, refreshToken: "private-refresh-" + id)
                grant.oauthClientID = "client"
                state.grants[id] = grant
            }
        }
        return vault
    }

    func testOnlyConnectionSetupFailuresAreSafeToRetry() {
        XCTAssertTrue(ProviderOAuth.failedBeforeSending(HTTPClientError.connectTimeout))
        XCTAssertTrue(ProviderOAuth.failedBeforeSending(HTTPClientError.tlsHandshakeTimeout))
        XCTAssertFalse(ProviderOAuth.failedBeforeSending(HTTPClientError.readTimeout))
        XCTAssertFalse(ProviderOAuth.failedBeforeSending(HTTPClientError.deadlineExceeded))
        XCTAssertFalse(ProviderOAuth.failedBeforeSending(CancellationError()))
    }

    func testBackoffIsDurableAndNeverOverridesLongerProviderDelay() throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let rotation = GatewayRotation(vault)
        var now = Date()
        for delay in [30, 60, 120, 240, 480, 900, 900, 1200] {
            let claim = try rotation.claim("one", expected: 0, now: now)
            try rotation.fail(claim, reason: .rateLimited, status: 429, retryAfter: delay == 1200 ? 1200 : 1, now: now)
            let image = try vault.read()
            let until = try XCTUnwrap(image.refreshFailures?["one"]?.retryAt)
            XCTAssertEqual(until.timeIntervalSince(now), Double(delay), accuracy: 0.001)
            let snapshot = ControlSnapshot(image: image)
            XCTAssertFalse(snapshot.needsSignIn.contains("one"))
            XCTAssertTrue(snapshot.refreshNotice(for: "one", now: now)?.contains("429") == true)
            XCTAssertThrowsError(try rotation.claim("one", expected: 0, now: until.addingTimeInterval(-1)))
            XCTAssertThrowsError(try rotation.fail(claim, reason: .connection))
            now = until
        }
        let rows = try GatewayRecords(vault).list()
        XCTAssertEqual(rows.count, 8)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(rows), as: UTF8.self).contains("private-"))
        XCTAssertEqual(GatewayUsageSummary.build(from: rows, accounts: [], window: .all).total.requests, 0)
    }

    func testSharedProviderPauseAndUncertainExchangeNeverReplays() throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let rotation = GatewayRotation(vault), now = Date()
        let first = try rotation.claim("one", expected: 0, now: now)
        let pending = ControlSnapshot(image: try vault.read())
        XCTAssertTrue(pending.refreshing.contains("one"))
        XCTAssertFalse(pending.needsSignIn.contains("one"))
        XCTAssertThrowsError(try GatewayRotation(vault).claim("two", expected: 0, now: now))
        _ = try rotation.claim("other", expected: 0, now: now)
        try rotation.fail(first, reason: .uncertain, now: now)
        XCTAssertThrowsError(try rotation.fail(first, reason: .connection))
        XCTAssertThrowsError(try rotation.claim("one", expected: 0, now: now.addingTimeInterval(86400)))
        XCTAssertThrowsError(try rotation.claim("two", expected: 0, now: now.addingTimeInterval(5)))
        _ = try rotation.claim("two", expected: 0, now: now.addingTimeInterval(31))
        let failed = ControlSnapshot(image: try vault.read())
        XCTAssertTrue(failed.needsSignIn.contains("one"))
        XCTAssertTrue(failed.refreshNotice(for: "one")?.contains("confirm") == true)
    }

    func testStaleClaimsCannotChangeANewSignInAtTheSameGeneration() throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let old = try XCTUnwrap(vault.read().grants["one"])
        let rotation = GatewayRotation(vault)
        let claim = try rotation.claim("one", expected: 0, matching: old)
        try vault.change { state in
            state.rotations?["one"] = nil
            state.grants["one"] = .init(.oauth, token: "new", refreshToken: "new-refresh")
        }
        XCTAssertThrowsError(try rotation.fail(claim, reason: .connection))
        XCTAssertThrowsError(try rotation.claim("one", expected: 0, matching: old))
        XCTAssertEqual(try vault.read().grants["one"]?.token, "new")
    }

    func testBackoffHonorsPinningAndKeepsValidAccessUsable() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let pool = GatewayPool(), now = Date()
        var image = try vault.read()
        image.policy = .firstAvailable
        image.retryAccountLimit = 1
        image.grants["one"]?.expires = now.addingTimeInterval(5)
        image.refreshFailures = ["one": RefreshFailure(reason: .connection, at: now)]
        var client = GatewayClient(name: "local", consumers: [], key: "fixture", pinnedAccount: "one")
        let valid = await pool.next(image, operation: .messages, model: "opus", client: client, excluding: [], now: now)
        XCTAssertEqual(valid?.id, "one")
        let later = now.addingTimeInterval(10)
        let pinned = await pool.next(image, operation: .messages, model: "opus", client: client, excluding: [], now: later)
        XCTAssertNil(pinned)
        client.pinnedAccount = nil
        let healthy = await pool.next(image, operation: .messages, model: "opus", client: client, excluding: [], now: later)
        XCTAssertEqual(healthy?.id, "two")
        let capped = await pool.next(image, operation: .messages, model: "opus", client: client, excluding: ["two"], now: later)
        XCTAssertNil(capped)
    }

    func testConcurrentClaimsAllowOneExchangePerProvider() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let claims = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for i in 0..<12 {
                group.addTask {
                    let id = i.isMultiple(of: 2) ? "one" : "two"
                    return (try? GatewayRotation(vault).claim(id, expected: 0)) != nil
                }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        XCTAssertEqual(claims, 1)
        XCTAssertEqual(try vault.read().rotations?.count, 1)
    }

    func testConfirmedUnchangedTokenCanBeRenewedAgain() throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault.root) }
        let rotation = GatewayRotation(vault)
        var next = try XCTUnwrap(vault.read().grants["one"])
        let claim = try rotation.claim("one", expected: 0)
        next.token = "new"
        next.generation = 1
        next.expires = Date().addingTimeInterval(3600)
        try rotation.receive(claim, grant: next)
        XCTAssertThrowsError(try rotation.fail(claim, reason: .connection))
        XCTAssertEqual(try rotation.recover("one"), next)
        _ = try rotation.claim("one", expected: 1)
    }
}
