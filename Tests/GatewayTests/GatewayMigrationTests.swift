import XCTest
import Foundation
import GatewayCore
import GatewayRuntime
import GatewayControl
import ProfileKit
import SQLite3

private func temporaryVault() throws ->GatewayVault {
    let root=FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-"+UUID().uuidString)
    let vault=try GatewayVault.rehearsal(root);_=try vault.bootstrap(port:0);return vault
}
private actor Owners:GatewayRecoveryAdapter {
    var current:GatewaySocketOwner, launches=0, reconciles=0
    init(_ o:GatewaySocketOwner) {current=o}
    func owner()->GatewaySocketOwner {current}
    func fenceCandidate(_ j:GatewayHandoff.Journal){if current == .candidate {current = .vacant}}
    func reconcileData(_ j:GatewayHandoff.Journal){reconciles+=1}
    func restoreOriginalPolicy(_ j:GatewayHandoff.Journal){}
    func startOriginal(_ j:GatewayHandoff.Journal){if current == .vacant {launches+=1;current = .original}}
    func verifyOriginal(_ j:GatewayHandoff.Journal)->Bool {current == .original}
    func resumeCommitted(_ j:GatewayHandoff.Journal){if current == .vacant {current = .candidate}}
    func free(){current = .vacant}
}
final class GatewayMigrationTests:XCTestCase {
    func testRotationAfterUncertainReplyAndAfterProtectedReceipt() throws {
        let vault=try temporaryVault();defer{try? FileManager.default.removeItem(at:vault.root)}
        let a=GatewayAccount(id:"example",index:"old-public-index",name:"Test",provider:.codex,models:nil)
        try vault.change{$0.accounts=[a];$0.grants[a.id] = .init(.oauth,token:"access-0",refreshToken:"grant-0")}
        let rotation=GatewayRotation(vault),claim=try rotation.claim(a.id,expected:0)
        XCTAssertThrowsError(try rotation.claim(a.id,expected:0))
        XCTAssertThrowsError(try GatewayRotation(vault).recover(a.id)) // new process with an unknown reply
        var next=GatewayGrant(.oauth,token:"access-1",refreshToken:"grant-1",expires:Date().addingTimeInterval(3600));next.generation=1
        try rotation.receive(claim,grant:next)
        XCTAssertEqual(try GatewayRotation(vault).recover(a.id),next)
        XCTAssertThrowsError(try rotation.claim(a.id,expected:0))
        XCTAssertEqual(try vault.read().grants[a.id]?.refreshToken,"grant-1")
    }
    func testBusyOwnerRescueAndAdmissionBudget() async throws {
        let v=try temporaryVault();defer{try? FileManager.default.removeItem(at:v.root)}
        let h=GatewayHandoff(v),spec=GatewayHandoff.Trial(accounts:["index":.claude],clientID:"client",codexModel:"codex",claudeModel:"claude")
        try v.change {s in
            s.accounts=[.init(id:"fixture",index:"index",name:"fixture",provider:.claude,models:nil)];s.grants["fixture"] = .init(.apiKey,token:"fictional")
            var c=GatewayClient(name:"fixture",consumers:[],key:"fictional");c.id="client";s.clients=[c]
        }
        let j=try h.arm(original:"recorded",revision:"A",trial:spec);try h.consumeAttempt(j.id);XCTAssertThrowsError(try h.consumeAttempt(j.id))
        try h.advance(j.id,to:.fenced);try h.advance(j.id,to:.copied);try h.advance(j.id,to:.testing,candidate:"epoch")
        XCTAssertThrowsError(try v.change{$0.port=9999});XCTAssertThrowsError(try h.reserve(.codex,id:j.id,generation:"epoch"))
        try h.reserve(.limits,id:j.id,generation:"epoch");try h.admit(j.id,generation:"epoch",slot:.limits,operation:"list")
        XCTAssertThrowsError(try h.admit(j.id,generation:"epoch",slot:.limits,operation:"list"))
        XCTAssertThrowsError(try h.confirm(.limits,id:j.id,generation:"epoch"))
        let owners=Owners(.foreign),rescue=GatewayRecovery(v)
        let first=try await rescue.run(owners);XCTAssertEqual(first,.needsAttention);XCTAssertEqual(try h.read().phase,.restoring)
        await owners.free();let second=try await rescue.run(owners);XCTAssertEqual(second,.restored)
        let again=try await rescue.run(owners);XCTAssertEqual(again,.restored);let launches=await owners.launches;XCTAssertEqual(launches,1)
        XCTAssertThrowsError(try h.observed(j.id,generation:"epoch",slot:.limits,operation:"list"));XCTAssertThrowsError(try h.arm(original:"new",revision:"A",trial:spec))
    }
    func testSourceStageIsIdempotentAndIncludesUncheckpointedHistory() throws {
        let v=try temporaryVault();defer{try? FileManager.default.removeItem(at:v.root)}
        let r=v.root.appendingPathComponent("easy"),auth=r.appendingPathComponent("oauth"),core=r.appendingPathComponent("cpa-core"),hist=r.appendingPathComponent("usage-records")
        for u in [auth,core,hist]{try FileManager.default.createDirectory(at:u,withIntermediateDirectories:true)}
        let yaml="# retained\nconfig-version: 8\nserver: {host: 127.0.0.1, port: 8456}\nmanagement: {secret-key: fictional-mgmt}\naccess: {api-keys: [fictional-client]}\noauth: {auth-dir: ../oauth}\n"
        try Data(yaml.utf8).write(to:core.appendingPathComponent("config.yaml"))
        let name="fake.json",file=auth.appendingPathComponent(name)
        try Data(#"{"type":"claude","access_token":"fake-0","refresh_token":"fresh-0","extra":"preserve"}"#.utf8).write(to:file)
        var db:OpaquePointer?;XCTAssertEqual(sqlite3_open(hist.appendingPathComponent("usage.db").path,&db),SQLITE_OK);defer{sqlite3_close(db)}
        XCTAssertEqual(sqlite3_exec(db,"PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE usage(id INTEGER); INSERT INTO usage VALUES(1),(2);",nil,nil,nil),SQLITE_OK)
        let src=EasySource(r),key=try v.workerKey(),p=try src.preview(key:key)
        let b=[EasySource.Binding(file:name,id:"opaque",index:"source-index",models:["model"])]
        let s=try src.stage(in:v,expected:p,key:key,bindings:b,aliases:[:]),same=try src.stage(in:v,expected:p,key:key,bindings:b,aliases:[:])
        XCTAssertEqual(s.instance,same.instance);XCTAssertEqual(s.clients[0].id,same.clients[0].id)
        let arc=try EasySource.staged(in:v);XCTAssertEqual(arc.history?.rows["usage"],2);XCTAssertEqual(arc.originals["cpa-core/config.yaml"],Data(yaml.utf8));XCTAssertEqual(s.accounts[0].index,"source-index")
        let original=try Data(contentsOf:file);try Data(String(decoding:original,as:UTF8.self).replacingOccurrences(of:"fake-0",with:"fake-1").utf8).write(to:file)
        XCTAssertThrowsError(try src.stage(in:v,expected:p,key:key,bindings:b,aliases:[:]))
        XCTAssertTrue(try v.read().accounts.isEmpty)
    }
    func testBrowserCallbackRejectsWrongOriginStateAndExpiredResponse() throws {
        let c=try OAuthChallenge(provider:.codex,clientID:"fixture-client",redirect:"http://localhost:16555/callback")
        let good=c.redirect+"?code=fake&state="+c.state
        XCTAssertEqual(try c.code(in:good),"fake");XCTAssertThrowsError(try c.code(in:good+"&state=another"))
        XCTAssertThrowsError(try c.code(in:good.replacingOccurrences(of:"localhost",with:"elsewhere.invalid")))
        XCTAssertThrowsError(try c.code(in:good,now:c.deadline));XCTAssertFalse(c.authorization.absoluteString.contains(c.verifier))
    }
}

extension GatewayMigrationTests {
    func testRetryImportAndManagementKeepUnqualifiedPoliciesBlocked() throws {
        let vault = try temporaryVault(); defer { try? FileManager.default.removeItem(at:vault.root) }
        let root = vault.root.appendingPathComponent("easy"), core = root.appendingPathComponent("cpa-core")
        let auth = root.appendingPathComponent("oauth")
        for dir in [core,auth] { try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true) }
        let file = auth.appendingPathComponent("a.json"), source = EasySource(root), key = try vault.workerKey()
        let bindings = [EasySource.Binding(file:"a.json",id:"public-id",index:"stable-index",models:["m"])]
        func review(_ rounds:String, coolingDisabled:Bool = true) throws -> EasyPreview {
            let yaml = """
            config-version: 8
            server: {host: 127.0.0.1, port: 8445}
            management: {secret-key: fictional-management}
            access: {api-keys: [fictional-model]}
            oauth: {auth-dir: ../oauth}
            routing: {strategy: round-robin, cooldown: {disable-cooling: \(coolingDisabled)}, retry: {request-retry: \(rounds), max-retry-credentials: 2, max-retry-interval: 30}}
            """
            try Data(yaml.utf8).write(to:core.appendingPathComponent("config.yaml"))
            return try source.preview(key:key)
        }
        try Data(#"{"type":"claude","access_token":"fictional"}"#.utf8).write(to:file)
        for invalid in ["4","-1","true","'3'"] {
            XCTAssertEqual(try review(invalid).settingsToReview, ["routing.retry.request-retry"])
        }
        XCTAssertEqual(try review("3",coolingDisabled:false).settingsToReview, ["routing.retry.request-retry"])
        var staged = try source.stage(in:vault,expected:review("3"),key:key,bindings:bindings,aliases:[:])
        let doc = try V8Document(staged)
        XCTAssertEqual(doc.value["routing"]?["retry"],["request-retry":3,"max-retry-credentials":2,"max-retry-interval":30])
        let original = staged
        for patch: JSONValue in [
            ["routing":["cooldown":["disable-cooling":false]]],
            ["routing":["retry":["request-retry":4]]],
            ["routing":["retry":["max-retry-interval":-1]]],
        ] {
            var copy = original
            XCTAssertThrowsError(try V8Document.apply(V8Document.merge(doc.value,patch),yaml:nil,to:&copy))
        }
        try V8Document.apply(V8Document.merge(doc.value,["routing":["retry":["request-retry":0]]]),yaml:nil,to:&staged)
        XCTAssertEqual(staged.retryRounds,0); XCTAssertEqual(staged.retryMaxInterval,30)

        try Data(#"{"type":"claude","access_token":"fictional","disable_cooling":false}"#.utf8).write(to:file)
        let overridden = try review("3")
        XCTAssertEqual(overridden.settingsToReview, ["routing.retry.request-retry"])
        XCTAssertThrowsError(try source.stage(in:vault,expected:overridden,key:key,bindings:bindings,aliases:[:]))
        XCTAssertTrue(try review("0").blockers.isEmpty)
    }

    func testImporterKeepsSocketCompressionSeparateFromAccountTransport() throws {
        let v=try temporaryVault(); defer { try? FileManager.default.removeItem(at:v.root) }
        let root=v.root.appendingPathComponent("easy"), core=root.appendingPathComponent("cpa-core"), auth=root.appendingPathComponent("oauth")
        for dir in [core,auth] { try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true) }
        let config=core.appendingPathComponent("config.yaml"), file=auth.appendingPathComponent("fixture.json")
        try Data("""
        config-version: 8
        server: {host: 127.0.0.1, port: 18466}
        management: {secret-key: fictional-management}
        access: {api-keys: [fictional-client]}
        oauth: {auth-dir: ../oauth}
        upstream: {codex: {websocket-compression: false}}
        """.utf8).write(to:config)
        let source=EasySource(root), key=try v.workerKey()
        func write(_ flag:JSONValue?) throws {
            var row:[String:JSONValue]=["type":"codex","access_token":"fictional"]
            row["websockets"]=flag; try JSONValue.object(row).canonicalData.write(to:file)
        }
        for flag:JSONValue? in [nil,false,true,"true"] {
            try write(flag); let preview=try source.preview(key:key)
            XCTAssertTrue(preview.blockers.isEmpty)
            var s=try source.stage(in:v,expected:preview,key:key,bindings:[.init(file:"fixture.json",id:"fixture",index:"public",models:["gpt-6.1-sol"])],aliases:[:])
            XCTAssertEqual(s.responsesSocketCompression,false)
            XCTAssertEqual(s.accounts.first?.websockets,flag.map { $0 == true || $0 == "true" })
            let doc=try V8Document(s)
            try V8Document.apply(doc.value,yaml:nil,to:&s)
            XCTAssertEqual(s.responsesSocketCompression,false)
            let next=V8Document.merge(doc.value,["upstream":["codex":["websocket-compression":true]]])
            try V8Document.apply(next,yaml:nil,to:&s)
            XCTAssertEqual(s.responsesSocketCompression,true)
        }
        let withoutSwitch=try String(contentsOf:config,encoding:.utf8).components(separatedBy:"\n").filter { !$0.hasPrefix("upstream:") }.joined(separator:"\n")
        try Data(withoutSwitch.utf8).write(to:config);try write(nil)
        let defaultImage=try source.stage(in:v,expected:source.preview(key:key),key:key,bindings:[.init(file:"fixture.json",id:"fixture",index:"public",models:nil)],aliases:[:])
        XCTAssertEqual(defaultImage.responsesSocketCompression,true)
        XCTAssertNil(defaultImage.accounts.first?.websockets)
        try write("sometimes")
        XCTAssertFalse(try source.preview(key:key).blockers.isEmpty)
    }

    func testDeviceSignInIsBlockedEvenWithoutAnOrdinaryRefreshToken() throws {
        let vault = try temporaryVault(); defer { try? FileManager.default.removeItem(at:vault.root) }
        let root = vault.root.appendingPathComponent("easy"), core = root.appendingPathComponent("cpa-core"), auth = root.appendingPathComponent("oauth")
        for dir in [core,auth] { try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true) }
        let yaml = """
        config-version: 8
        server: {host: 127.0.0.1, port: 8445}
        management: {secret-key: fictional-management}
        access: {api-keys: [fictional-client]}
        oauth: {auth-dir: ../oauth}
        """
        try Data(yaml.utf8).write(to:core.appendingPathComponent("config.yaml"))
        let source = EasySource(root), key = try vault.workerKey(), file = auth.appendingPathComponent("fixture.json")
        for marker in [#""use_siwc":true"#,#""siwc":{"access_token":"fictional-device"}"#,#""device_id":"fictional-device""#] {
            try Data(("{\"type\":\"codex\",\"access_token\":\"fictional\"," + marker + "}").utf8).write(to:file)
            XCTAssertTrue(try source.preview(key:key).blockers.contains { $0.contains("device-grant") })
        }
        try Data(#"{"type":"codex","access_token":"fictional","use_siwc":false}"#.utf8).write(to:file)
        XCTAssertTrue(try source.preview(key:key).blockers.isEmpty)
    }

    func testImportKeepsServerIdentityAndRoutingAndNamesOnlyKnownUnsupportedSettings() async throws {
        let v=try temporaryVault(); defer { try? FileManager.default.removeItem(at:v.root) }
        let root=v.root.appendingPathComponent("easy"), core=root.appendingPathComponent("cpa-core"), auth=root.appendingPathComponent("oauth")
        for dir in [core, auth] { try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true) }
        let settings=core.appendingPathComponent("config.yaml"), instance=UUID().uuidString
        let base="""
        config-version: 8
        server: {host: 127.0.0.1, port: 8445, server-id: \(instance)}
        management: {secret-key: fictional-management}
        access: {api-keys: [fictional-model]}
        oauth: {auth-dir: ../oauth}
        routing: {strategy: round-robin, retry: {max-retry-credentials: 1}, cooldown: {disable-cooling: true}}
        models: {catalog: '', codex-catalog: ''}
        requests: {proxy-url: '', passthrough-headers: false}
        """
        try Data(base.utf8).write(to:settings)
        for (name, override) in [("A", true),("B", false),("C", false)] {
            var item: [String: Any] = ["type":"claude","access_token":"fictional-"+name]
            if override { item["disable_cooling"] = false }
            try JSONSerialization.data(withJSONObject:item).write(to:auth.appendingPathComponent(name+".json"))
        }
        let bindings=["A","B","C"].map { EasySource.Binding(file:$0+".json",id:$0,index:"i"+$0,models:["m"]) }
        let src=EasySource(root), key=try v.workerKey(), preview=try src.preview(key:key)
        XCTAssertEqual(preview.blockers,[])
        var candidate=try src.stage(in:v,expected:preview,key:key,bindings:bindings,aliases:[:])
        XCTAssertEqual(candidate.instance,instance.lowercased())
        for name in ["A","B","C"] { candidate.cooldowns[name]=Date().addingTimeInterval(600) }
        let pool=GatewayPool(), client=candidate.clients[0]
        let first=await pool.next(candidate,operation:.messages,model:"m",client:client,excluding:[])
        let capped=await pool.next(candidate,operation:.messages,model:"m",client:client,excluding:["B"])
        let second=await pool.next(candidate,operation:.messages,model:"m",client:client,excluding:[])
        XCTAssertEqual(first?.id,"B"); XCTAssertNil(capped); XCTAssertEqual(second?.id,"C")
        let v8=try V8Document(candidate)
        XCTAssertEqual(v8.value["routing"]?["cooldown"]?["disable-cooling"]?.boolValue,true)
        try Data((base+"\nupstream: {claude: {private-fixture-name: private-config-value}}\n").replacingOccurrences(of:"proxy-url: ''",with:"proxy-url: 'https://private.example.invalid'").utf8).write(to:settings)
        let bad=try src.preview(key:key)
        XCTAssertEqual(bad.settingsToReview,["requests.proxy-url","upstream.claude (unrecognized setting)"])
        let disclosure=String(decoding:try JSONEncoder().encode(bad),as:UTF8.self)
        for secret in ["private-fixture-name","private-config-value","private.example.invalid"] { XCTAssertFalse(disclosure.contains(secret)) }
        XCTAssertThrowsError(try src.stage(in:v,expected:bad,key:key,bindings:bindings,aliases:[:]))
    }

    func testRestoreExportsConfirmedRotationAndPreservesUnrelatedBytesAndACLMode() throws {
        let v=try temporaryVault();defer{try? FileManager.default.removeItem(at:v.root)}
        let r=v.root.appendingPathComponent("easy"),auth=r.appendingPathComponent("oauth"),core=r.appendingPathComponent("cpa-core")
        for u in [auth,core]{try FileManager.default.createDirectory(at:u,withIntermediateDirectories:true)}
        let standalone=ProcessInfo.processInfo.environment["ORNETIC_STANDALONE_FIXTURE"]
        let port=standalone == nil ? 8623 : Int(ProcessInfo.processInfo.environment["ORNETIC_STANDALONE_PORT"] ?? "") ?? 0
        guard (1024...65535).contains(port),port != 8317 else {throw GatewayError.invalid}
        let yaml="config-version: 8\nserver: {host: 127.0.0.1, port: \(port), server-id: 9ce296c3-cfca-4dea-89f3-d641afb884b1}\nmanagement: {secret-key: private-management}\naccess: {api-keys: [private-model]}\noauth: {auth-dir: ../oauth}\n"
        try Data(yaml.utf8).write(to:core.appendingPathComponent("config.yaml"))
        let config=r.appendingPathComponent("config.toml"),prefs="# original\nrun-on-startup = false # keep\nstart-core-on-launch = true\n[extra]\nrun-on-startup = false\n"
        try Data(prefs.utf8).write(to:config)
        let file=auth.appendingPathComponent("o.json")
        let payload=["type":"codex","email":"fiction@example.invalid","access_token":"fixture-access-0","refresh_token":"fixture-refresh-0","expired":"2099-01-01T00:00:00Z","unowned":"untouched","account_id":"fictional-id"]
        try JSONSerialization.data(withJSONObject:payload).write(to:file);try FileManager.default.setAttributes([.posixPermissions:0o640],ofItemAtPath:file.path)
        let claude=["type":"claude","access_token":"fictional-claude","expired":"2099-01-01T00:00:00Z"]
        try JSONSerialization.data(withJSONObject:claude).write(to:auth.appendingPathComponent("c.json"))
        let source=EasySource(r),key=try v.workerKey(),preview=try source.preview(key:key)
        let candidate=try source.stage(in:v,expected:preview,key:key,bindings:[.init(file:"o.json",id:"public",index:"idx",models:["test"]),
            .init(file:"c.json",id:"claude",index:"idx-c",models:["c-test"])],aliases:[:])
        let h=GatewayHandoff(v),j=try h.arm(original:"service",revision:preview.revision,trial:.init(accounts:["idx":.codex,"idx-c":.claude],clientID:candidate.clients[0].id,codexModel:"test",claudeModel:"c-test"))
        try h.consumeAttempt(j.id);try h.advance(j.id,to:.fenced);try h.advance(j.id,to:.copied)
        try h.activateStaged(j.id,verifiedSourceRevision:preview.revision);try h.activateStaged(j.id,verifiedSourceRevision:preview.revision)
        try h.advance(j.id,to:.testing,candidate:"epoch")
        for slot in GatewayHandoff.Slot.allCases {
            try h.reserve(slot,id:j.id,generation:"epoch")
            if slot == .limits {
                for op in ["list","usage:idx","usage:idx-c"] {
                    try h.admit(j.id,generation:"epoch",slot:slot,operation:op);try h.observed(j.id,generation:"epoch",slot:slot,operation:op)
                }
            } else {
                let codex=slot == .codex
                try h.admit(j.id,generation:"epoch",slot:slot,operation:slot.rawValue)
                XCTAssertThrowsError(try h.confirm(slot,id:j.id,generation:"epoch"))
                try h.observedModel(j.id,slot:slot,receipt:.init(accountIndex:codex ? "idx":"idx-c",operation:codex ? "/v1/responses":"/v1/messages",
                    model:codex ? "test":"c-test",clientID:candidate.clients[0].id,generation:"epoch",effort:codex ? "xhigh":nil))
            }
            try h.confirm(slot,id:j.id,generation:"epoch")
        }
        try h.advance(j.id,to:.committed)
        let rot=GatewayRotation(v),claim=try rot.claim("public",expected:0)
        var g=try XCTUnwrap(v.read().grants["public"]);g.token="fixture-access-1";g.refreshToken="fixture-refresh-1";g.pending=false;g.generation=1
        try rot.receive(claim,grant:g);_=try rot.recover("public")
        if let standalone {
            // Export only this fictional, committed Ornetic state for the signed-ZIP test.
            // No source file, Easy executable, launch intent or import archive crosses over.
            let parent=URL(fileURLWithPath:standalone).resolvingSymlinksInPath().standardizedFileURL
            let temporary=FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
            guard parent.deletingLastPathComponent().pathComponents == temporary.pathComponents,
                  parent.lastPathComponent.hasPrefix("ornetic-standalone-") else {throw GatewayError.invalid}
            let target=parent.appendingPathComponent("ornetic-imported",isDirectory:true)
            try FileManager.default.createDirectory(at:target,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            for name in ["state.sealed","handoff.sealed","fixture.key"] {
                try FileManager.default.copyItem(at:v.root.appendingPathComponent(name),to:target.appendingPathComponent(name))
            }
        }
        try h.advance(j.id,to:.restoring)
        try source.reconcileGrants(in:v,originalRevision:preview.revision);try source.reconcileGrants(in:v,originalRevision:preview.revision)
        let copy=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:String])
        XCTAssertEqual(copy["refresh_token"],"fixture-refresh-1");XCTAssertEqual(copy["unowned"],"untouched")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? Int,0o640)
        let index=PortableRotation.index(client:"app_EMoamEEZ73f0CkXaXp7hrann",token:"fixture-refresh-0")
        let receipt=try JSONSerialization.jsonObject(with:Data(contentsOf:auth.appendingPathComponent(".codex-refresh/"+index+"/receipt"))) as? [String:[String:String]]
        XCTAssertEqual(receipt?["value"]?["refresh_token"],"fixture-refresh-1")
        if let out=ProcessInfo.processInfo.environment["ORNETIC_V8_READER_FIXTURE"] {
            // Only fictional bytes from this test, in a new directory below the system temporary root.
            let parent=URL(fileURLWithPath:out).resolvingSymlinksInPath().standardizedFileURL
            let tmp=FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
            let tmpPath=tmp.path.trimmingCharacters(in:CharacterSet(charactersIn:"/"))
            guard parent.deletingLastPathComponent().path.trimmingCharacters(in:CharacterSet(charactersIn:"/")) == tmpPath,
                  parent.lastPathComponent.hasPrefix("ornetic-v8-reader-") else {throw GatewayError.invalid}
            try FileManager.default.copyItem(at:auth,to:parent.appendingPathComponent("synthetic"))
        }
        let independent=Data(#"{"type":"codex","access_token":"operator-edit"}"#.utf8);try independent.write(to:file)
        XCTAssertThrowsError(try source.reconcileGrants(in:v,originalRevision:preview.revision));XCTAssertEqual(try Data(contentsOf:file),independent)
        try source.restoreStartupFlags(run:true,start:false)
        XCTAssertEqual(try String(contentsOf:config,encoding:.utf8),"# original\nrun-on-startup = true # keep\nstart-core-on-launch = false\n[extra]\nrun-on-startup = false\n")
    }
}
