import Foundation
import GatewayCore
import GatewayControl

// Development fixture builder. Not linked into or installed with Ornetic.app.
do {
    let args = Array(CommandLine.arguments.dropFirst())
    if args.first=="remote-fixture",args.count==2,let port=Int(args[1]),port>1023,port != 8317 {
        let api=try RemoteCPA(base:"http://127.0.0.1:"+String(port),credential:"fixture-management")
        let id=try await api.identity(),doc=try await api.read(instance:id)
        try await api.save(doc.text+"\n# fixture edit\n",etag:doc.etag,instance:id)
        do {try await api.save(doc.text,etag:doc.etag,instance:id);throw GatewayError.invalid} catch GatewayError.conflict {}
        do {_=try await api.read(instance:UUID().uuidString);throw GatewayError.invalid} catch GatewayError.conflict {}
        print("PASS pinned v8 instance identity, conditional edit, stale draft and wrong-instance refusal");exit(0)
    }
    if args.first=="watch-fixture",args.count==5,let stub=URL(string:args[2]),let port=Int(args[4]) {
        let a=try FaultRehearsal(root:URL(fileURLWithPath:args[1]),stub:stub,binary:URL(fileURLWithPath:args[3]),port:port)
        try await GatewayRescue.watch(vault:a.vault){try await GatewayRecovery(a.vault).run(a)};exit(0)
    }
    if args.first=="watch-reference",args.count==3,let port=Int(args[2]) {
        let vault=try GatewayVault.rehearsal(URL(fileURLWithPath:args[1]))
        let adapter=try ReferenceRecovery(vault:vault,port:port)
        try await GatewayRescue.watch(vault:vault){ try await GatewayRecovery(vault).run(adapter) };exit(0)
    }
    guard args.count == 2 else { throw GatewayError.invalid }
    let vault = try GatewayVault.rehearsal(URL(fileURLWithPath:args[1]))
    switch args[0] {
    case "seed-images":
        _ = try vault.bootstrap(port:18439)
        try vault.change { s in
            s.management = [KeyVerifier("fictional-management")]; s.displayManagementKey = nil
            s.clients = [.init(name:"Images",consumers:[],key:"fictional-image-client")]
            let a=GatewayAccount(id:"image-fixture",index:"idx-image",name:"Fixture",provider:.codex,models:["gpt-image-2","gpt-6.1-sol"])
            s.accounts=[a]; s.grants[a.id] = .init(.apiKey,token:"fictional-image-account")
        }
    case "seed-media":
        _ = try vault.bootstrap(port:18439)
        try vault.change { s in
            s.management = [KeyVerifier("fixture-management")]; s.displayManagementKey = nil
            s.clients = ["fixture-media","fixture-other"].map { .init(name:$0,consumers:[],key:$0) }
            s.videoCacheTTL = "2s"
            for name in ["a","b"] {
                let a = GatewayAccount(id:name,index:"idx-"+name,name:name,provider:.xai,models:["grok-imagine-video","grok-imagine-image"])
                s.accounts.append(a); s.grants[name] = .init(.apiKey,token:"fixture-xai-"+name)
            }
        }
    case "verify-history":
        let stage = try EasySource.staged(in:vault)
        guard let copy = stage.history, let summary = try EasyHistory.verify(copy,in:vault) else { throw GatewayError.unavailable }
        print(String(decoding:try JSONEncoder().encode(summary),as:UTF8.self))
    case "history-groups":
        guard let report = try EasySource.stagedHistoryReport(in:vault) else { throw GatewayError.unavailable }
        let stage = try EasySource.staged(in:vault)
        struct Output: Encodable { let report: EasyHistory.Report; let clients: [String:String]; let order: [String] }
        let clients = Dictionary(uniqueKeysWithValues:stage.candidate.clients.compactMap { c in c.historyGroup.map { (c.id,$0) } })
        print(String(decoding:try JSONEncoder().encode(Output(report:report,clients:clients,order:stage.candidate.clients.compactMap(\.historyGroup))),as:UTF8.self))
    case "arm-import":
        let stage = try EasySource.staged(in:vault), s = stage.candidate
        guard let client = s.clients.first else { throw GatewayError.unconfigured }
        let trial = GatewayHandoff.Trial(accounts:Dictionary(uniqueKeysWithValues:s.accounts.filter(\.enabled).map { ($0.index,$0.provider) }),
            clientID:client.id,codexModel:"gpt-6.1-sol",claudeModel:"claude-opus-5-5")
        _ = try GatewayHandoff(vault).arm(original:s.instance,revision:stage.revision,trial:trial)
    case "activate-import":
        let h = GatewayHandoff(vault), j = try h.read()
        try h.activateStaged(j.id,verifiedSourceRevision:j.originalRevision)
    case "restore-import":
        let j = try GatewayHandoff(vault).read()
        try EasySource(vault.root.appendingPathComponent("easy")).reconcileGrants(in:vault,originalRevision:j.originalRevision)
    case "stage-only", "seed-import":
        // The lab owns this disposable vault. Exercise the real importer on a sibling set of fictional files.
        _ = try vault.bootstrap(port:0)
        let source = EasySource(vault.root.appendingPathComponent("easy")), key = try vault.workerKey()
        let bindings = try JSONDecoder().decode([EasySource.Binding].self, from:GatewayDisk.read(vault.root.appendingPathComponent("bindings.json")))
        let staged = try source.stage(in:vault, expected:source.preview(key:key), key:key, bindings:bindings, aliases:[:])
        if args[0] == "seed-import" { _ = try vault.change { $0 = staged } }
    case "seed","seed-socket-on","seed-socket-off","seed-socket-http":
        let state = try vault.bootstrap(port:0)
        guard state.accounts.isEmpty else { throw GatewayError.conflict }
        try vault.change { s in
            if args[0] != "seed" {s.responsesSocketCompression = args[0] != "seed-socket-off"}
            s.displayManagementKey = nil; s.management = [KeyVerifier("fixture-management")]
            s.clients = [.init(name:"Shared CLI",consumers:["Claude Code","Codex"],key:"fixture-model")]
            for (id,p) in [("c1",GatewayProvider.claude),("c2",.claude),("c3",.claude),("o1",.codex),("g1",.xai),("a1",.antigravity)] {
                let model = p == .claude ? "claude-opus-5-5" : p == .codex ? "gpt-6.1-sol" : "other"
                var account = GatewayAccount(id:id+".json",index:"idx-"+id,name:id,provider:p,models:id == "c3" ? nil : [model])
                if p == .codex && args[0].hasPrefix("seed-socket") { account.websockets = args[0] != "seed-socket-http" }
                account.workspace = p == .codex ? "example-workspace" : nil; account.project = p == .antigravity ? "example-project" : nil
                s.accounts.append(account); s.grants[account.id] = .init(.oauth,token:"fixture-"+id)
            }
            if args[0].hasPrefix("seed-socket") {
                var alt = GatewayAccount(id:"o2.json",index:"idx-o2",name:"Second fixture",provider:.codex,models:["gpt-6.1-sol"])
                alt.websockets = args[0] != "seed-socket-http"; s.accounts.append(alt);s.grants[alt.id] = .init(.oauth,token:"fixture-o2")
            }
            s.aliases["opus"] = .init("claude-opus-5-5")
        }
    case "trial","arm":
        try vault.change { s in
            if args[0]=="trial" {s.disableCooling=true; s.retryRounds=3}
            s.accounts=s.accounts.filter{[.claude,.codex].contains($0.provider)};s.grants=s.grants.filter{k,_ in s.accounts.contains{$0.id==k}}
            for id in Array(s.grants.keys) {s.grants[id]?.expires=Date().addingTimeInterval(3600)}
        }
        let img=try vault.read(), h=GatewayHandoff(vault)
        let spec=GatewayHandoff.Trial(accounts:Dictionary(uniqueKeysWithValues:img.accounts.map{($0.index,$0.provider)}),clientID:img.clients[0].id,codexModel:"gpt-6.1-sol",claudeModel:"claude-opus-5-5")
        let j=try h.arm(original:"fictional-incumbent",revision:"fixture-v1",trial:spec)
        if args[0]=="trial" {try h.consumeAttempt(j.id);try h.advance(j.id,to:.fenced);try h.advance(j.id,to:.copied);try h.advance(j.id,to:.testing,candidate:UUID().uuidString)}
        print(spec.marker)
    case "mutation","fenced","copied","testing","restoring":
        let h=GatewayHandoff(vault),j=try h.read()
        if args[0]=="mutation" {try h.consumeAttempt(j.id)} else if let phase=GatewayHandoff.Phase(rawValue:args[0]) {try h.advance(j.id,to:phase,candidate:phase == .testing ? UUID().uuidString:nil)}
    case "journal":print(try GatewayHandoff(vault).read().phase.rawValue)
    case "model-receipts":
        let rows=try GatewayHandoff(vault).read().models ?? [:]
        print(String(decoding:try JSONEncoder().encode(Dictionary(uniqueKeysWithValues:rows.map{($0.key.rawValue,$0.value)})),as:UTF8.self))
    case "commit":
        let h=GatewayHandoff(vault),j=try h.read();try h.advance(j.id,to:.committed)
    case "dispatch-limits","dispatch-codex","dispatch-claude","confirm-limits","confirm-codex","confirm-claude":
        let h=GatewayHandoff(vault),j=try h.read(),words=args[0].components(separatedBy:"-")
        guard let slot=GatewayHandoff.Slot(rawValue:words[1]),let gen=j.candidate else {throw GatewayError.invalid}
        if words[0]=="dispatch" {try h.reserve(slot,id:j.id,generation:gen)} else {try h.confirm(slot,id:j.id,generation:gen)}
    case "activity": print(String(decoding:try JSONEncoder().encode(GatewayRecords(vault).list()),as:UTF8.self))
    default: throw GatewayError.invalid
    }
} catch { FileHandle.standardError.write(Data("Could not prepare the isolated test fixture.\n".utf8)); exit(1) }
