import Foundation
import Security
import GatewayRuntime
import GatewayCore

public actor GatewaySupervisor {
    public let vault: GatewayVault
    private let binary: URL
    private let fixture: URL?
    private let session: String
    private var process: Process?
    private var writer: FileHandle?
    private var failures: [Date] = []
    private var explanation: String?
    private var launchTask: Task<Void,Never>?
    private var oauthTransport:ProviderTransport?
    private var challenge:(OAuthChallenge,String,[String])?
    private func oauth() throws -> ProviderOAuth {
        if oauthTransport == nil {oauthTransport=try ProviderTransport(fixture:fixture)}
        guard let oauthTransport else {throw GatewayError.unavailable};return try ProviderOAuth(vault:vault,transport:oauthTransport)
    }
    private var bootstrapped = false
    private struct Intent: Codable { var session: String; var running: Bool }
    public init(vault: GatewayVault, binary: URL, fixture: URL? = nil, session: String? = nil) {
        self.vault = vault; self.binary = binary; self.fixture = fixture
        self.session = session ?? GatewayPlatform.sessionEpoch
    }
    private var intentURL: URL { vault.root.appendingPathComponent("run.json") }
    private func saved() -> Intent? { (try? GatewayDisk.read(intentURL)).flatMap { try? JSONDecoder().decode(Intent.self,from:$0) } }
    private func want(_ running:Bool) throws { try GatewayDisk.write(JSONEncoder().encode(Intent(session:session,running:running)),to:intentURL) }
    public func reconcile() async {
        guard !bootstrapped else { return }; bootstrapped=true
        guard vault.exists else { return }
        do {
            let img=try vault.read(), last=saved()
            if !vault.isRehearsal,let j=try GatewayHandoff(vault).existing(),j.phase != .committed {
                if j.phase == .restored {explanation="Previous service restored";return}
                let result=try await GatewayRecovery(vault).run(MacRecovery(vault:vault));explanation=result == .restored ? "Previous service restored":"Restore needs attention";return
            }
            if (last?.session == session ? last?.running == true : img.atLogin) { try want(true); try spawn() }
        } catch GatewayError.locked {
            explanation="Unlock the gateway’s private store to resume."
            launchTask=Task {try? await Task.sleep(for:.seconds(5));guard !Task.isCancelled else{return};bootstrapped=false;await reconcile()}
        } catch { explanation=(error as? GatewayError)?.rawValue ?? "The service could not resume." }
    }
    private func spawn() throws {
        if process?.isRunning == true { return }
        let p=Process(), input=Pipe()
        p.executableURL=binary
        if vault.isRehearsal, let fixture { p.arguments=["--supervised-rehearsal",vault.root.path,fixture.absoluteString,String(try vault.read().port)] }
        else {
            guard !vault.isRehearsal, fixture == nil, GatewayPlatform.validInstalledHelper(id:GatewayIdentity.supervisor),
                  let sig=try? GatewayPlatform.signingInfo(binary), sig.id == GatewayIdentity.worker, sig.team == (try? GatewayPlatform.signingInfo().team) else { throw GatewayError.unauthorized }
            let img=try vault.read()
            let owner = ListenerInspection.inspect(port: img.port)
            if owner.owner == .easy || owner.owner == .other {
                throw GatewayError.busy
            }
            p.arguments=["--serve"]
        }
        p.standardInput=input; p.standardOutput=FileHandle.nullDevice; p.standardError=FileHandle.nullDevice
        let secret=try vault.workerKey()
        p.terminationHandler={ [weak self] ended in Task { await self?.ended(ended.processIdentifier) } }
        try? FileManager.default.removeItem(at:vault.root.appendingPathComponent("ready.json"))
        try p.run(); process=p; writer=input.fileHandleForWriting
        do { if !vault.isRehearsal { try writer?.write(contentsOf:secret) } }
        catch { p.terminate(); throw GatewayError.locked }
        explanation=nil
    }
    private func ended(_ pid:Int32) {
        guard process?.processIdentifier == pid else { return }; process=nil; try? writer?.close(); writer=nil
        guard saved()?.running == true else { return }
        failures=failures.filter { Date().timeIntervalSince($0)<60 }; failures.append(Date())
        if failures.count >= 3 { try? want(false); explanation="The service stopped three times. Check the port, then restart."; return }
        explanation="Restarting"; let delay=failures.count
        launchTask=Task { try? await Task.sleep(for:.seconds(delay)); guard !Task.isCancelled, saved()?.running == true else { return }
            do { try spawn() } catch { explanation=(error as? GatewayError)?.rawValue ?? "Could not restart." }
        }
    }
    private func snapshot() throws -> ControlSnapshot {
        guard vault.exists else { return .init() }
        let s=try vault.read(); var view=ControlSnapshot(image:s)
        if let p=process,p.isRunning {
            let f=vault.root.appendingPathComponent("ready.json")
            if let d=try? GatewayDisk.read(f),let ready=try? JSONDecoder().decode(GatewayReadiness.self,from:d),
               ready.pid==p.processIdentifier,ready.instance==s.instance,ListenerInspection.inspect(port:ready.port,worker:p.processIdentifier).owner == .ornetic { view.state="Running";view.generation=ready.generation;view.runningPort=ready.port }
            else {view.state="Starting"}
        } else if let explanation { view.state=explanation }
        view.activity = Array((try GatewayRecords(vault).list()).reversed())
        return view
    }
    public func perform(_ r: ControlRequest) async -> ControlReply {
        do {
            var value:String?,message:String?
            switch r.verb {
            case .status: break
            case .addInstance:
                guard let name=r.fields["name"],!name.isEmpty,name.count<=128,let base=r.fields["base"],let key=r.fields["key"] else {throw GatewayError.invalid}
                if vault.isRehearsal,base != fixture?.absoluteString {throw GatewayError.blocked}
                let api=try RemoteCPA(base:base,credential:key),identity=try await api.identity()
                let item=ManagedInstance(name:name,base:base,serverID:identity)
                try vault.change(r.revision){s in
                    guard !(s.remotes ?? []).contains(where:{$0.base==base || $0.serverID==identity}) else {throw GatewayError.conflict}
                    if s.remotes==nil {s.remotes=[]};if s.remoteKeys==nil {s.remoteKeys=[:]}
                    s.remotes?.append(item);s.remoteKeys?[item.id]=key
                };message="Instance connected."
            case .readInstance,.saveInstance,.removeInstance:
                let img=try vault.read()
                guard let id=r.fields["id"],let item=img.remotes?.first(where:{$0.id==id}),let key=img.remoteKeys?[id] else {throw GatewayError.invalid}
                if r.verb == .removeInstance {try vault.change(r.revision){$0.remotes?.removeAll{$0.id==id};$0.remoteKeys?[id]=nil};message="Connection removed."}
                else {
                    let api=try RemoteCPA(base:item.base,credential:key)
                    if r.verb == .saveInstance {
                        guard let yaml=r.fields["draft"],let etag=r.fields["etag"],img.revision==r.revision else {throw GatewayError.conflict}
                        try await api.save(yaml,etag:etag,instance:item.serverID);message="Configuration saved."
                    }
                    let doc=try await api.read(instance:item.serverID);return .init(try snapshot(),value:doc.text,message:message,etag:doc.etag)
                }
            case .beginSignIn:
                let img=try vault.read()
                guard img.revision==r.revision,let p=GatewayProvider(rawValue:r.fields["provider"] ?? ""),let client=r.fields["clientID"],
                      let name=r.fields["name"],!name.isEmpty,name.count<=256 else {throw GatewayError.invalid}
                let redirect=r.fields["redirect"] ?? (p == .claude ? "http://localhost:54545/callback":"http://localhost:1455/auth/callback")
                let c=try OAuthChallenge(provider:p,clientID:client,redirect:redirect)
                let models=(r.fields["models"] ?? "").split(separator:",").map{String($0).trimmingCharacters(in:.whitespaces)}
                guard r.fields["replace"] == nil else {throw GatewayError.unsupported}
                try GatewayHandoff(vault).ordinary { challenge=(c,name,models) }
                value=c.authorization.absoluteString;message="Complete sign-in in your browser, then paste the redirected address."
            case .finishSignIn:
                guard let (c,name,models)=challenge,let callback=r.fields["callback"] else {throw GatewayError.invalid}
                _ = try c.code(in:callback);try GatewayHandoff(vault).ordinary {challenge=nil}
                let grant=try await oauth().complete(c,callback:callback)
                try vault.change { img in
                    let account=GatewayAccount(id:UUID().uuidString,index:UUID().uuidString,name:name,provider:c.provider,models:models.isEmpty ? nil:models)
                    img.accounts.append(account);img.grants[account.id]=grant
                }
                message="Account connected."
            case .renewAccount:
                guard let id=r.fields["id"],try vault.read().revision==r.revision else {throw GatewayError.conflict}
                _=try await oauth().renew(id);message="Account renewed."
            case .setup:
                // A new setup beside an installed incumbent defaults to a different address.
                let port:Int
                if vault.isRehearsal {port=0} else if FileManager.default.fileExists(atPath:EasySource.installedRoot.path) {
                    let other=try EasySource(EasySource.installedRoot).listenerPort();port=other==8318 ? 8319:8318
                } else {port=8317}
                _ = try vault.bootstrap(port:port)
                if !vault.isRehearsal {try GatewayRescue.keep(GatewayPlatform.executableURL(),in:vault)}
            case .start:
                _ = try vault.read(); failures=[]; try want(true)
                do { try spawn() } catch { try want(false); throw error }
            case .stop:
                if vault.exists { try want(false) }; launchTask?.cancel(); explanation=nil
                if let p=process,p.isRunning { p.terminate() }; try? writer?.close(); writer=nil
            case .revealKey:
                let s=try vault.read()
                if r.fields["id"] == "management" { value=s.displayManagementKey }
                else if let id=r.fields["id"], s.clients.contains(where:{$0.id==id && $0.enabled}) { value=s.clientSecrets[id] }
                if value == nil { throw GatewayError.unsupported }
            case .previewImport:
                let source=EasySource(EasySource.installedRoot)
                guard !vault.isRehearsal else { throw GatewayError.blocked }
                // A preview has no persistent side effects and never sends a management request.
                let key = vault.exists ? try vault.workerKey() : Data(UUID().uuidString.utf8)
                let p=try source.preview(key:key)
                return .init(try snapshot(),preview:p,listener:ListenerInspection.inspect(port:p.port,worker:process?.processIdentifier))
            case .importEasy:
                guard !vault.isRehearsal else { throw GatewayError.blocked }
                let overridePort = r.fields["port"].flatMap(Int.init)
                if let p = process, p.isRunning { p.terminate(); process = nil; try? writer?.close(); writer = nil }
                let imported = try EasySource(EasySource.installedRoot).importDirect(into: vault, port: overridePort)
                try GatewayRescue.keep(GatewayPlatform.executableURL(), in: vault)
                let owner = ListenerInspection.inspect(port: imported.port)
                if owner.owner == .easy {
                    message = "Imported \(imported.accounts.count) accounts on port \(imported.port). Quit EasyCLIProxyAPI, then click Start."
                } else {
                    message = "Imported \(imported.accounts.count) accounts on port \(imported.port). Ready to start."
                }
            case .restore:
                guard let j = try? GatewayHandoff(vault).read() else { return ControlReply(try snapshot(),message:"No gateway handoff to restore.") }
                if !vault.isRehearsal {
                    let result=try await GatewayRecovery(vault).run(MacRecovery(vault:vault),explicit:true)
                    guard result == .restored else {throw GatewayError.blocked};try want(false);message="Verified the original listener and its startup settings."
                } else {guard j.phase == .restored else {throw GatewayError.blocked};message="The previous owner is restored."}
            default: value=try GatewayEditor.edit(r,vault:vault)
            }
            return ControlReply(try snapshot(),value:value,message:message)
        } catch { return .init(error:(error as? GatewayError)?.rawValue ?? "The gateway operation could not be completed.") }
    }
}
