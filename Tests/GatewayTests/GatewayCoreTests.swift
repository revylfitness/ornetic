import XCTest
import Foundation
import GatewayCore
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
}
