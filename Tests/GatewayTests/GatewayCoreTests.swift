import XCTest
import Foundation
import AsyncHTTPClient
import NIOHTTP1
import NIOCore
import GatewayCore
import GatewayControl
import ProfileKit
@testable import GatewayRuntime

final class GatewayCoreTests: XCTestCase {
    func testScopedKeysAndRedemption() throws {
        let key = KeyVerifier("client-example")
        XCTAssertTrue(key.accepts("client-example")); XCTAssertFalse(key.accepts("management-example"))
        let a = GatewayAccount(id:"example.json",index:"abc",name:"Example",provider:.codex,models:["model"])
        func call(_ url: String) throws -> HubProxyCall { let d = try JSONSerialization.data(withJSONObject:["auth_index":"abc","method":"GET","url":url]); return try JSONDecoder().decode(HubProxyCall.self,from:d) }
        XCTAssertEqual(try HubOperation.validate(call("https://chatgpt.com/backend-api/wham/usage"),for:a),.usage)
        XCTAssertThrowsError(try HubOperation.validate(call("https://elsewhere.example/usage"),for:a))
    }
    func testVaultFreshnessAndIsolation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let v = try GatewayVault.rehearsal(root); let s = try v.bootstrap(port:0)
        let before = try Data(contentsOf:root.appendingPathComponent("state.sealed"))
        XCTAssertNil(before.range(of:Data(s.displayManagementKey!.utf8)))
        _ = try v.change(s.revision) { $0.policy = .weighted }
        XCTAssertThrowsError(try v.change(s.revision) { $0.port = 0 }); XCTAssertEqual(try v.read().policy,.weighted)
        XCTAssertThrowsError(try GatewayVault.rehearsal(GatewayDisk.liveRoot))
    }
}

extension GatewayCoreTests {
    func testPrivateUsageArchiveDeduplicatesAndMigratesThePreviousWindow() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let vault=try GatewayVault.rehearsal(root);_=try vault.bootstrap(port:0)
        let old=GatewayReceipt(operation:"/v1/messages",account:"fictional-account",model:"private-model",status:200,outcome:"completed",generation:"fixture")
        try GatewayDisk.write(vault.seal(JSONEncoder().encode([old]),purpose:"gateway-activity-v1"),to:vault.root.appendingPathComponent("activity.sealed"))
        let store=GatewayRecords(vault);try store.append(old)
        XCTAssertEqual(try store.list().map(\.id),[old.id]);XCTAssertTrue(FileManager.default.fileExists(atPath:vault.root.appendingPathComponent("activity-v1.sealed").path))
        let raw=try Data(contentsOf:vault.root.appendingPathComponent("activity.sqlite"));XCTAssertNil(raw.range(of:Data("private-model".utf8)));XCTAssertNil(raw.range(of:Data("fictional-account".utf8)))
        var s=EventStreamEvidence(operation:.messages)
        s.feed(Data("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":2,\"cache_read_input_tokens\":3}}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":4}}\n\n".utf8))
        XCTAssertEqual(s.meter.input,2);XCTAssertEqual(s.meter.output,4);XCTAssertEqual(s.meter.cacheRead,3);XCTAssertNil(s.meter.reasoning)
    }

    func testDirectEasyImportIgnoresStockDefaultsAndImportsClaudeAndCodex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try GatewayVault.rehearsal(root)
        _ = try vault.bootstrap(port: 0)
        let easy = root.appendingPathComponent("easy")
        let core = easy.appendingPathComponent("cpa-core")
        let oauth = easy.appendingPathComponent("oauth")
        for dir in [core, oauth] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let yaml = """
        config-version: 8
        server:
          host: 127.0.0.1
          port: 8317
          max-request-body-bytes: 0
          response-compression: { enabled: true, min-bytes: 1024 }
          server-id: 0cbc152e-d6a8-4015-a5b3-132d5caa2eba
        management:
          allow-remote: false
          secret-key: test-mgmt-key
          disable-control-panel: false
        access:
          api-keys:
            - test-client-key
        routing:
          strategy: round-robin
          retry: { request-retry: 3, max-retry-credentials: 0, max-retry-interval: 30 }
          cooldown: { disable-cooling: true }
        upstream:
          codex: { websocket-compression: true, disable-codex-cloaking: false }
          claude: { session-date-pin-days: 7, disable-claude-cloak-mode: false, disable-cloaking-model-list: false }
        oauth:
          auth-dir: ../oauth
          providers:
            aistudio: { ws-auth: true }
            codex: { signin-with-chatgpt-identifier: "CLIProxyAPI" }
            antigravity: { antigravity-credits: true }
        multimedia:
          disable-image-generation: false
          video-result-auth-cache-ttl: "3h"
        observability:
          usage: { usage-statistics-enabled: true, redis-usage-queue-retention-seconds: 60 }
        """
        try Data(yaml.utf8).write(to: core.appendingPathComponent("config.yaml"))
        try Data(#"{"type":"claude","email":"c1@example.test","access_token":"tok-c1","refresh_token":"ref-c1"}"#.utf8).write(to: oauth.appendingPathComponent("claude-1.json"))
        try Data(#"{"type":"codex","email":"o1@example.test","account_id":"ws-123","access_token":"tok-o1","refresh_token":"ref-o1"}"#.utf8).write(to: oauth.appendingPathComponent("codex-1.json"))

        let source = EasySource(easy)
        let preview = try source.preview(key: Data(UUID().uuidString.utf8))
        XCTAssertEqual(preview.blockers, [])
        XCTAssertEqual(preview.settingsToReview, [])

        let imported = try source.importDirect(into: vault)
        XCTAssertEqual(imported.port, 8317)
        XCTAssertEqual(imported.instance, "0cbc152e-d6a8-4015-a5b3-132d5caa2eba")
        XCTAssertEqual(imported.retryRounds, 3)
        XCTAssertEqual(imported.disableCooling, true)
        XCTAssertEqual(imported.responsesSocketCompression, true)
        XCTAssertEqual(imported.accounts.count, 2)
        XCTAssertEqual(imported.clients.count, 1)
        XCTAssertTrue(imported.clients[0].verifier.accepts("test-client-key"))
        XCTAssertTrue(imported.management[0].accepts("test-mgmt-key"))
        let codex = try XCTUnwrap(imported.accounts.first { $0.provider == .codex })
        XCTAssertEqual(codex.workspace, "ws-123")
        XCTAssertEqual(imported.grants[codex.id]?.oauthClientID, "app_EMoamEEZ73f0CkXaXp7hrann")
        let claude = try XCTUnwrap(imported.accounts.first { $0.provider == .claude })
        XCTAssertEqual(imported.grants[claude.id]?.oauthClientID, "9d1c250a-e61b-44d9-88ed-5944d1962f5e")
    }

    func testReportedModelsFallBackToProviderDefaults() {
        let claudeDefault = GatewayAccount(id: "c.json", index: "c", name: "c", provider: .claude, models: nil)
        XCTAssertEqual(GatewayApplication.reportedModels(for: claudeDefault), GatewayApplication.defaultClaudeModels)

        let codexDefault = GatewayAccount(id: "o.json", index: "o", name: "o", provider: .codex, models: nil)
        XCTAssertEqual(GatewayApplication.reportedModels(for: codexDefault), GatewayApplication.defaultCodexModels)

        let explicit = GatewayAccount(id: "e.json", index: "e", name: "e", provider: .claude, models: ["claude-opus-5-5"])
        XCTAssertEqual(GatewayApplication.reportedModels(for: explicit), ["claude-opus-5-5"])

        let unreported = GatewayAccount(id: "g.json", index: "g", name: "g", provider: .xai, models: nil)
        XCTAssertNil(GatewayApplication.reportedModels(for: unreported))
    }

    func testAccountQuotaParsesClaudeAndCodexPayloads() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let claudeJSON = Data(#"""
        {
          "five_hour": {"utilization": 28.5, "resets_at": "2026-12-15T04:30:00.123456+00:00"},
          "seven_day": {"utilization": 64, "resets_at": "2026-12-20T00:00:00Z"},
          "seven_day_sonnet": {"utilization": 0, "resets_at": null},
          "seven_day_opus": {"utilization": 12.2, "resets_at": "2026-12-20T00:00:00Z"}
        }
        """#.utf8)
        let cq = AccountQuota.parse(accountID: "c1", provider: .claude, data: claudeJSON, fetchedAt: now)
        XCTAssertNil(cq.error)
        XCTAssertEqual(cq.windows.map(\.id), ["5h", "7d", "7d_opus"])
        XCTAssertEqual(cq.windows[0].usedPercent, 28.5, accuracy: 0.01)
        XCTAssertNotNil(cq.windows[0].resetsAt)
        XCTAssertEqual(cq.windows[1].usedPercent, 64, accuracy: 0.01)

        let codexJSON = Data(#"""
        {
          "plan_type": "pro",
          "rate_limit": {
            "primary_window": {"used_percent": 15, "limit_window_seconds": 18000, "reset_at": 1800010000},
            "secondary_window": {"used_percent": 42.5, "limit_window_seconds": 604800, "reset_after_seconds": 86400}
          }
        }
        """#.utf8)
        let oq = AccountQuota.parse(accountID: "o1", provider: .codex, data: codexJSON, fetchedAt: now)
        XCTAssertNil(oq.error)
        XCTAssertEqual(oq.plan, "pro")
        XCTAssertEqual(oq.windows.map(\.label), ["5-hour", "7-day"])
        XCTAssertEqual(oq.windows[0].usedPercent, 15, accuracy: 0.01)
        XCTAssertEqual(oq.windows[0].resetsAt, Date(timeIntervalSince1970: 1_800_010_000))
        XCTAssertEqual(oq.windows[1].resetsAt, now.addingTimeInterval(86_400))

        let agyCLIJSON = Data(#"""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.77, "reset_time": "2026-12-16T00:36:46Z"},
                    {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.99, "reset_time": "2026-12-15T06:54:38Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 1},
                    {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 1}
                  ]
                }
              ]
            }
          }
        }
        """#.utf8)
        let aq = AccountQuota.parse(accountID: AccountQuota.localAntigravityID, provider: .antigravity, data: agyCLIJSON, fetchedAt: now)
        XCTAssertNil(aq.error)
        XCTAssertEqual(aq.windows.map(\.label), ["Gemini 5h", "Gemini 7d", "Claude/GPT 7d"])
        XCTAssertEqual(aq.windows[0].usedPercent, 1.0, accuracy: 0.05)
        XCTAssertEqual(aq.windows[1].usedPercent, 23.0, accuracy: 0.05)
        XCTAssertEqual(aq.windows[2].usedPercent, 0.0, accuracy: 0.05)
        XCTAssertNotNil(aq.windows[0].resetsAt)

        let agyDirectJSON = Data(#"""
        {"buckets":[{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.75,"resetTime":"2099-01-01T00:00:00Z"}]}
        """#.utf8)
        let adq = AccountQuota.parse(accountID: "a1", provider: .antigravity, data: agyDirectJSON, fetchedAt: now)
        XCTAssertNil(adq.error)
        XCTAssertEqual(adq.windows.map(\.label), ["Gemini 7d"])
        XCTAssertEqual(adq.windows[0].usedPercent, 25.0, accuracy: 0.05)

        XCTAssertEqual(
            AccountQuota.parseAntigravityLoginEmail(from: "Signed in as seanfrasure02@gmail.com (Google OAuth).\n"),
            "seanfrasure02@gmail.com"
        )
    }

    func testUsageSummaryAggregatesByWindowAccountAndModel() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let a1 = GatewayAccount(id: "a1", index: "i1", name: "sean@revyl.net", provider: .claude, models: nil)
        let a2 = GatewayAccount(id: "a2", index: "i2", name: "codex@duck.com", provider: .codex, models: nil)

        var m1 = GatewayMeter(); m1.input = 1000; m1.output = 500; m1.cacheRead = 3000
        var m2 = GatewayMeter(); m2.input = 200; m2.output = 100; m2.reasoning = 50

        var r1 = GatewayReceipt(operation: "/v1/messages", account: "a1", model: "claude-sonnet-5-5", status: 200, outcome: "completed", generation: "g")
        r1.at = now.addingTimeInterval(-60); r1.meter = m1

        var r2 = GatewayReceipt(operation: "/v1/responses", account: "a2", model: "gpt-6.1-sol", status: 429, outcome: "refused", generation: "g")
        r2.at = now.addingTimeInterval(-2 * 86_400); r2.meter = m2

        var rHub = GatewayReceipt(operation: "hub.usage", account: "a1", model: nil, status: 200, outcome: "received", generation: "g")
        rHub.at = now.addingTimeInterval(-30)

        let week = GatewayUsageSummary.build(from: [r1, r2, rHub], accounts: [a1, a2], window: .week, now: now, calendar: cal)
        XCTAssertEqual(week.total.requests, 2)
        XCTAssertEqual(week.total.errors, 1)
        XCTAssertEqual(week.total.totalTokens, 4850)
        XCTAssertEqual(week.hubPolls, 1)
        XCTAssertEqual(week.byAccount.map(\.label), ["sean@revyl.net", "codex@duck.com"])
        XCTAssertEqual(week.byModel.map(\.label), ["claude-sonnet-5-5", "gpt-6.1-sol"])
        XCTAssertEqual(week.total.cacheHitRate ?? 0, 3000.0 / 4200.0, accuracy: 0.001)

        let today = GatewayUsageSummary.build(from: [r1, r2, rHub], accounts: [a1, a2], window: .today, now: now, calendar: cal)
        XCTAssertEqual(today.total.requests, 1)
        XCTAssertEqual(today.total.errors, 0)
        XCTAssertEqual(GatewayUsageSummary.formatTokens(1_250_000), "1.2M")
        XCTAssertEqual(GatewayUsageSummary.formatTokens(45_300), "45.3K")

        let dup1 = GatewayAccount(id: "d1", index: "di1", name: "same@duck.com", provider: .claude, models: nil)
        let dup2 = GatewayAccount(id: "d2", index: "di2", name: "same@duck.com", provider: .codex, models: nil)
        XCTAssertEqual(GatewayUsageSummary.accountDisplayNames([dup1, dup2]), ["d1": "same@duck.com (Claude)", "d2": "same@duck.com (Codex)"])
    }

    func testResetCooldownAndOAuthDefaultsAndCallbackListener() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try GatewayVault.rehearsal(root)
        _ = try vault.bootstrap(port: 0)
        let saved = try vault.change { s in
            let a = GatewayAccount(id: "c1", index: "i1", name: "Claude 1", provider: .claude, models: nil)
            s.accounts.append(a)
            s.grants[a.id] = .init(.oauth, token: "tok")
            s.cooldowns[a.id] = Date().addingTimeInterval(120)
        }
        XCTAssertEqual(ControlSnapshot(image: saved).cooldowns.count, 1)
        _ = try GatewayEditor.edit(.init(.resetCooldown, revision: saved.revision, fields: ["id": "c1"]), vault: vault)
        XCTAssertTrue(try vault.read().cooldowns.isEmpty)

        XCTAssertEqual(OAuthChallenge.defaultClientID(for: .claude), "9d1c250a-e61b-44d9-88ed-5944d1962f5e")
        XCTAssertEqual(OAuthChallenge.defaultClientID(for: .codex), "app_EMoamEEZ73f0CkXaXp7hrann")
        XCTAssertEqual(OAuthChallenge.defaultRedirect(for: .claude), "http://localhost:54545/callback")
        XCTAssertEqual(OAuthChallenge.defaultRedirect(for: .codex), "http://localhost:1455/auth/callback")

        // Verify JWT ID token decoding
        let payload = Data(#"{"email":"user@example.test","https://api.openai.com/auth":{"chatgpt_account_id":"ws-42","chatgpt_plan_type":"pro"}}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let decoded = ProviderOAuth.decodeIDToken("hdr.\(payload).sig")
        XCTAssertEqual(decoded, .init(email: "user@example.test", workspace: "ws-42", plan: "pro"))

        // Verify automatic localhost OAuth callback listener on a random free port
        let probePort = Int.random(in: 41000...49000)
        let challenge = try OAuthChallenge(provider: .claude, clientID: "test-client", redirect: "http://localhost:\(probePort)/callback")
        let exp = expectation(description: "callback received")
        let box = LockedBox()
        let listener = try OAuthCallbackListener(challenge: challenge) { fullURL in
            box.set(fullURL)
            exp.fulfill()
        }
        defer { listener.stop() }

        let badURL = URL(string: "http://127.0.0.1:\(listener.boundPort)/callback?code=abc&state=wrong")!
        let (_, badResp) = try await URLSession.shared.data(from: badURL)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 400)
        XCTAssertNil(box.get())

        let goodURL = URL(string: "http://127.0.0.1:\(listener.boundPort)/callback?code=abc123&state=\(challenge.state)")!
        let (goodBody, goodResp) = try await URLSession.shared.data(from: goodURL)
        XCTAssertEqual((goodResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: goodBody, as: UTF8.self).contains("Sign-in complete"))
        await fulfillment(of: [exp], timeout: 3)
        XCTAssertEqual(try challenge.code(in: XCTUnwrap(box.get())), "abc123")
    }

    func testSessionAffinityAndLeastUsedRoutingAndQuotaCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try GatewayVault.rehearsal(root)
        _ = try vault.bootstrap(port: 0)

        // Session key extraction across Claude and Codex formats
        let k1 = GatewayOperation.sessionKey(headers: ["X-Claude-Code-Session-Id": "sess-1"], body: [:], clientID: "c", operation: .messages)
        let k2 = GatewayOperation.sessionKey(headers: [:], body: ["metadata": ["user_id": "user_abc_account_123_session_sess-1"]], clientID: "c", operation: .countTokens)
        let k3 = GatewayOperation.sessionKey(headers: [:], body: ["metadata": ["user_id": #"{"device_id":"d","session_id":"sess-1"}"#]], clientID: "c", operation: .messages)
        XCTAssertNotNil(k1)
        XCTAssertEqual(k1, k2)
        XCTAssertEqual(k1, k3)
        let kCodex = GatewayOperation.sessionKey(headers: ["conversation_id": "sess-1"], body: [:], clientID: "c", operation: .responses)
        XCTAssertNotNil(kCodex)
        XCTAssertNotEqual(k1, kCodex)
        XCTAssertNil(GatewayOperation.sessionKey(headers: [:], body: [:], clientID: "c", operation: .messages))

        var img = try vault.read()
        img.policy = .roundRobin
        img.sessionAffinity = true
        img.sessionAffinityTTL = 300
        let client = GatewayClient(name: "app", consumers: ["app"], key: "k")
        for id in ["a", "b", "c"] {
            img.accounts.append(GatewayAccount(id: id, index: id, name: id, provider: .claude, models: nil))
            img.grants[id] = .init(.oauth, token: "tok-\(id)")
        }
        let pool = GatewayPool()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // Sticky within TTL
        let first = await pool.next(img, operation: .messages, model: "claude-opus-5-5", client: client, excluding: [], sessionKey: k1, now: t0)
        let second = await pool.next(img, operation: .messages, model: "claude-opus-5-5", client: client, excluding: [], sessionKey: k1, now: t0.addingTimeInterval(60))
        XCTAssertEqual(first?.id, "a")
        XCTAssertEqual(second?.id, "a")

        // Rebinds when excluded (failover)
        let failedOver = await pool.next(img, operation: .messages, model: "claude-opus-5-5", client: client, excluding: ["a"], sessionKey: k1, now: t0.addingTimeInterval(61))
        XCTAssertEqual(failedOver?.id, "b")
        let afterFailover = await pool.next(img, operation: .messages, model: "claude-opus-5-5", client: client, excluding: [], sessionKey: k1, now: t0.addingTimeInterval(62))
        XCTAssertEqual(afterFailover?.id, "b")

        // Model-level cooldown blocks only the cooled model and rebinds the session for that model
        img.modelLevelCooling = true
        img.modelCooldowns = ["b": ["claude-opus-5-5": t0.addingTimeInterval(600)]]
        XCTAssertTrue(img.isCoolingDown(img.accounts[1], model: "claude-opus-5-5", now: t0))
        XCTAssertFalse(img.isCoolingDown(img.accounts[1], model: "claude-sonnet-5-5", now: t0))
        let sonnet = await pool.next(img, operation: .messages, model: "claude-sonnet-5-5", client: client, excluding: [], sessionKey: k1, now: t0.addingTimeInterval(63))
        XCTAssertEqual(sonnet?.id, "b")
        let opus = await pool.next(img, operation: .messages, model: "claude-opus-5-5", client: client, excluding: [], sessionKey: k1, now: t0.addingTimeInterval(64))
        XCTAssertNotEqual(opus?.id, "b")

        // Disabling session affinity returns to round-robin
        img.sessionAffinity = false
        img.modelCooldowns = nil
        let r1 = await pool.next(img, operation: .messages, model: "m", client: client, excluding: [], sessionKey: k1, now: t0)
        let r2 = await pool.next(img, operation: .messages, model: "m", client: client, excluding: [], sessionKey: k1, now: t0)
        XCTAssertNotEqual(r1?.id, r2?.id)

        // Least-used routing picks the lowest utilization and ignores stale entries
        let quotas = [
            AccountQuota(id: "a", provider: .claude, windows: [QuotaWindow(id: "5h", label: "5-hour", usedPercent: 80)], fetchedAt: t0),
            AccountQuota(id: "b", provider: .claude, windows: [QuotaWindow(id: "5h", label: "5-hour", usedPercent: 12)], fetchedAt: t0),
            AccountQuota(id: "c", provider: .claude, windows: [QuotaWindow(id: "5h", label: "5-hour", usedPercent: 5)], fetchedAt: t0.addingTimeInterval(-3600)),
        ]
        vault.saveQuotas(quotas)
        let loaded = vault.loadQuotas()
        XCTAssertEqual(loaded.count, 3)
        let scores = AccountQuota.utilizationMap(from: loaded, maxAge: 1800, now: t0)
        XCTAssertEqual(scores, ["a": 80, "b": 12])
        img.policy = .leastUsed
        let lu = await pool.next(img, operation: .messages, model: "m", client: client, excluding: [], utilization: ["a": 80, "b": 12, "c": 50], now: t0)
        XCTAssertEqual(lu?.id, "b")

        // Expired session rebinds cleanly
        img.sessionAffinity = true
        img.sessionAffinityTTL = 60
        let kExp = GatewayOperation.sessionKey(headers: ["x-session-id": "exp"], body: [:], clientID: "c", operation: .messages)
        let e1 = await pool.next(img, operation: .messages, model: "m", client: client, excluding: [], sessionKey: kExp, utilization: ["a": 5, "b": 90, "c": 90], now: t0)
        XCTAssertEqual(e1?.id, "a")
        let e2 = await pool.next(img, operation: .messages, model: "m", client: client, excluding: [], sessionKey: kExp, utilization: ["a": 95, "b": 5, "c": 90], now: t0.addingTimeInterval(120))
        XCTAssertEqual(e2?.id, "b")
    }

    func testModelRefusalFailsOverOnTransientServerErrorsAnd529() async {
        func makeResponse(status: HTTPResponseStatus, body: String, headers: HTTPHeaders = [:]) -> HTTPClientResponse {
            HTTPClientResponse(status: status, headers: headers, body: .bytes(ByteBuffer(string: body)))
        }
        let overloaded = await ModelRefusal(
            response: makeResponse(status: .custom(code: 529, reasonPhrase: "Overloaded"), body: #"{"error":{"message":"busy"}}"#, headers: ["retry-after": "12"]),
            provider: .claude,
            immediateFailover: false
        )
        XCTAssertTrue(overloaded.retryable)
        XCTAssertEqual(overloaded.statusCode, 529)
        XCTAssertEqual(overloaded.retryAfterSeconds, 12)
        XCTAssertTrue(String(decoding: overloaded.reply.body, as: UTF8.self).contains("overloaded_error"))

        let server503 = await ModelRefusal(
            response: makeResponse(status: .serviceUnavailable, body: #"{"error":{"type":"api_error"}}"#),
            provider: .claude,
            immediateFailover: false
        )
        XCTAssertTrue(server503.retryable)

        let bad400 = await ModelRefusal(
            response: makeResponse(status: .badRequest, body: #"{"error":{"type":"invalid_request_error"}}"#),
            provider: .claude,
            immediateFailover: true
        )
        XCTAssertFalse(bad400.retryable)

        let entitlement = await ModelRefusal(
            response: makeResponse(status: .tooManyRequests, body: #"{"error":{"message":"Fast request rejected: usage credits are required"}}"#),
            provider: .claude,
            immediateFailover: true
        )
        XCTAssertFalse(entitlement.retryable)
    }

    func testModelCatalogParsingSyncAndFallback() throws {
        let claudeRaw = Data(#"{"data":[{"id":"claude-opus-5-5"},{"id":"claude-sonnet-5-5"},{"id":"claude-opus-5-5"}]}"#.utf8)
        XCTAssertEqual(ModelCatalogFetcher.parseClaudeModels(from: claudeRaw), ["claude-opus-5-5", "claude-sonnet-5-5"])

        let codexRaw = Data(#"{"models":[{"slug":"gpt-6.4-new","display_name":"gpt-6.4-new"},{"slug":"gpt-6.3-astra","display_name":"gpt-6.3-astra-updated"}]}"#.utf8)
        XCTAssertEqual(ModelCatalogFetcher.parseCodexModelIDs(from: codexRaw), ["gpt-6.4-new", "gpt-6.3-astra"])

        let defaultAccount = GatewayAccount(id: "o", index: "o", name: "o", provider: .codex, models: nil)
        XCTAssertEqual(GatewayApplication.reportedModels(for: defaultAccount, catalog: ["codex": ["gpt-6.4-new"]]), ["gpt-6.4-new"])
        XCTAssertTrue(GatewayApplication.defaultCodexModels.contains("gpt-6.3-astra"))

        let explicitAccount = GatewayAccount(id: "o2", index: "o2", name: "o2", provider: .codex, models: ["gpt-6.1-sol"])
        XCTAssertEqual(GatewayApplication.reportedModels(for: explicitAccount, catalog: ["codex": ["gpt-6.4-new"]]), ["gpt-6.1-sol"])

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-codex-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("model_catalog_json = \"cpa-gui-model-catalog.json\"\n".utf8).write(to: home.appendingPathComponent("config.toml"))
        let existing = Data(#"{"models":[{"slug":"gpt-6.3-astra","display_name":"old"},{"slug":"claude-opus-5-5","display_name":"claude"}]}"#.utf8)
        let catalogURL = home.appendingPathComponent("cpa-gui-model-catalog.json")
        try existing.write(to: catalogURL)

        let outcome = ModelCatalogFetcher.syncCodexCatalog(rawCodexData: codexRaw, codexHome: home)
        XCTAssertEqual(outcome, .synced(path: catalogURL.path, added: 1, total: 3))
        XCTAssertTrue(FileManager.default.fileExists(atPath: catalogURL.path + ".bak"))
        let merged = try Data(contentsOf: catalogURL)
        XCTAssertEqual(ModelCatalogFetcher.parseCodexModelIDs(from: merged), ["gpt-6.4-new", "gpt-6.3-astra", "claude-opus-5-5"])

        // Rejects paths escaping codexHome
        try Data("model_catalog_json = \"../escape.json\"\n".utf8).write(to: home.appendingPathComponent("config.toml"))
        XCTAssertNil(ModelCatalogFetcher.resolveCodexCatalogURL(codexHome: home))
    }

    func testEditorUpdatesAccountRoutingClientPinAndCooldowns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try GatewayVault.rehearsal(root)
        var s = try vault.bootstrap(port: 0)
        s = try vault.change(s.revision) { img in
            img.disableCooling = true
            img.retryRounds = 3
            let a = GatewayAccount(id: "codex-1", index: "i1", name: "Codex", provider: .codex, models: nil)
            img.accounts.append(a)
            img.grants[a.id] = .init(.oauth, token: "tok")
            img.modelCooldowns = [a.id: ["gpt-6.3-astra": Date().addingTimeInterval(300)]]
        }

        // Snapshot exposes active model cooldowns and clears them via resetCooldown
        XCTAssertEqual(ControlSnapshot(image: s).modelCooldowns["codex-1"]?.count, 1)
        _ = try GatewayEditor.edit(.init(.resetCooldown, revision: s.revision, fields: ["id": "codex-1"]), vault: vault)
        s = try vault.read()
        XCTAssertNil(s.modelCooldowns)

        // Update per-account routing controls
        _ = try GatewayEditor.edit(.init(.updateAccount, revision: s.revision, fields: [
            "id": "codex-1", "tier": "10", "weight": "4", "websockets": "true", "models": "gpt-6.3-astra, gpt-6.1-sol"
        ]), vault: vault)
        s = try vault.read()
        XCTAssertEqual(s.accounts[0].tier, 10)
        XCTAssertEqual(s.accounts[0].weight, 4)
        XCTAssertEqual(s.accounts[0].websockets, true)
        XCTAssertEqual(s.accounts[0].models, ["gpt-6.3-astra", "gpt-6.1-sol"])

        // Turning cooldown back on automatically resets retryRounds so validation succeeds
        _ = try GatewayEditor.edit(.init(.configure, revision: s.revision, fields: [
            "disableCooling": "false", "modelLevelCooling": "true", "sessionAffinity": "false", "sessionAffinityTTL": "1800", "retryAccountLimit": "2", "policy": "leastUsed"
        ]), vault: vault)
        s = try vault.read()
        XCTAssertEqual(s.disableCooling, false)
        XCTAssertEqual(s.retryRounds, 0)
        XCTAssertEqual(s.sessionAffinity, false)
        XCTAssertEqual(s.sessionAffinityTTL, 1800)
        XCTAssertEqual(s.retryAccountLimit, 2)
        XCTAssertEqual(s.policy, .leastUsed)

        // Issue key with pin and update/clear pin
        _ = try GatewayEditor.edit(.init(.issueKey, revision: s.revision, fields: ["name": "Codex CLI", "pin": "codex-1"]), vault: vault)
        s = try vault.read()
        let keyID = try XCTUnwrap(s.clients.first?.id)
        XCTAssertEqual(ControlSnapshot(image: s).clients.first?.pinnedAccount, "codex-1")
        _ = try GatewayEditor.edit(.init(.updateClient, revision: s.revision, fields: ["id": keyID, "pin": ""]), vault: vault)
        XCTAssertNil(try vault.read().clients.first?.pinnedAccount)
    }

    func testAuthRefusalCodesJWTExpiryAndQuotaAuthErrors() async throws {
        func makeResponse(status: HTTPResponseStatus, body: String) -> HTTPClientResponse {
            HTTPClientResponse(status: status, headers: [:], body: .bytes(ByteBuffer(string: body)))
        }
        // Standard error.code + refreshable
        let expired = await ModelRefusal(
            response: makeResponse(status: .unauthorized, body: #"{"error":{"type":"invalid_request_error","code":"token_expired","message":"raw secret prose"}}"#),
            provider: .codex
        )
        XCTAssertTrue(expired.retryable)
        XCTAssertTrue(expired.shouldAttemptRefresh)
        XCTAssertFalse(expired.isPermanentAuthFailure)
        XCTAssertEqual(expired.errorCode, "token_expired")
        let expiredText = String(decoding: expired.reply.body, as: UTF8.self)
        XCTAssertTrue(expiredText.contains("token_expired"))
        XCTAssertFalse(expiredText.contains("raw secret prose"))

        // ChatGPT detail.code schema + permanent auth code (no refresh attempt)
        let deactivated = await ModelRefusal(
            response: makeResponse(status: .unauthorized, body: #"{"detail":{"code":"deactivated_workspace","message":"workspace gone"}}"#),
            provider: .codex
        )
        XCTAssertFalse(deactivated.shouldAttemptRefresh)
        XCTAssertTrue(deactivated.isPermanentAuthFailure)
        XCTAssertEqual(deactivated.errorCode, "deactivated_workspace")

        // Unknown short snake_case code is surfaced; unsafe secret-like code is dropped
        let custom = await ModelRefusal(
            response: makeResponse(status: .unauthorized, body: #"{"error":{"code":"codex_reauth_required"}}"#),
            provider: .codex
        )
        XCTAssertEqual(custom.errorCode, "codex_reauth_required")
        XCTAssertTrue(custom.shouldAttemptRefresh)

        let unsafe = await ModelRefusal(
            response: makeResponse(status: .unauthorized, body: #"{"error":{"code":"sk-live-NOT_SAFE_123"}}"#),
            provider: .codex
        )
        XCTAssertNil(unsafe.errorCode)

        // JWT exp decoding fallback
        let payload = Data(#"{"exp":1800001234}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(ProviderOAuth.decodeTokenExpiry("hdr.\(payload).sig"), Date(timeIntervalSince1970: 1_800_001_234))
        XCTAssertNil(ProviderOAuth.decodeTokenExpiry("not-a-jwt"))

        // AccountQuota.isAuthError
        XCTAssertTrue(AccountQuota(id: "a", provider: .codex, error: "Sign-in expired (HTTP 401)", statusCode: 401).isAuthError)
        XCTAssertTrue(AccountQuota(id: "a", provider: .codex, error: "Sign-in expired (HTTP 403)").isAuthError)
        XCTAssertFalse(AccountQuota(id: "a", provider: .claude, error: "Rate limited (HTTP 429)", statusCode: 429).isAuthError)

        // Supervisor includeActivity=false omits activity rows
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try GatewayVault.rehearsal(root)
        _ = try vault.bootstrap(port: 0)
        try GatewayRecords(vault).append(GatewayReceipt(operation: "/v1/responses", account: "a", model: "m", status: 200, outcome: "completed", generation: "g"))
        let sup = GatewaySupervisor(vault: vault, binary: URL(fileURLWithPath: "/usr/bin/true"), session: "test")
        let full = await sup.perform(.init(.status))
        XCTAssertEqual(full.snapshot?.activity.count, 1)
        let slim = await sup.perform(.init(.status, fields: ["includeActivity": "false"]))
        XCTAssertEqual(slim.snapshot?.activity.count, 0)
    }
}

private final class LockedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ v: String) { lock.lock(); value = v; lock.unlock() }
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
}
