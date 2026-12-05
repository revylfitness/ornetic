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
    guard args.count == 2 else { throw GatewayError.invalid }
    let vault = try GatewayVault.rehearsal(URL(fileURLWithPath:args[1]))
    switch args[0] {
    case "seed":
        let state = try vault.bootstrap(port:0)
        guard state.accounts.isEmpty else { throw GatewayError.conflict }
        try vault.change { s in
            s.displayManagementKey = nil; s.management = [KeyVerifier("fixture-management")]
            s.clients = [.init(name:"Shared CLI",consumers:["Claude Code","Codex"],key:"fixture-model")]
            for (id,p) in [("c1",GatewayProvider.claude),("c2",.claude),("c3",.claude),("o1",.codex),("g1",.xai),("a1",.antigravity)] {
                let model = p == .claude ? "claude-opus-5-5" : p == .codex ? "gpt-6.1-sol" : "other"
                var account = GatewayAccount(id:id+".json",index:"idx-"+id,name:id,provider:p,models:id == "c3" ? nil : [model])
                account.workspace = p == .codex ? "example-workspace" : nil; account.project = p == .antigravity ? "example-project" : nil
                s.accounts.append(account); s.grants[account.id] = .init(.oauth,token:"fixture-"+id)
            }
            s.aliases["opus"] = .init("claude-opus-5-5")
        }
    case "trial","arm":
        try vault.change { s in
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
