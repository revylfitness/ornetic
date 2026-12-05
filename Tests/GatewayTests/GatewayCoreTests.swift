import XCTest
import Foundation
import GatewayCore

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
}
