import Foundation
import GatewayCore
import GatewayControl

private struct Responder: @unchecked Sendable { let send: (Data) -> Void }
private final class Endpoint: NSObject, GatewayServiceIPC, @unchecked Sendable {
    let service: GatewaySupervisor
    init(_ service: GatewaySupervisor) { self.service=service }
    func perform(_ request:Data,withReply reply:@escaping(Data)->Void) {
        let responder=Responder(send:reply)
        guard request.count <= 5 << 20, let cmd = try? JSONDecoder().decode(ControlRequest.self,from:request),cmd.verb == .saveInstance || request.count <= 128 << 10 else { reply(Data()); return }
        Task { let result=await service.perform(cmd); responder.send((try? JSONEncoder().encode(result)) ?? Data()) }
    }
}
private final class Listener:NSObject,NSXPCListenerDelegate {
    let target: Endpoint, team:String
    init(_ target:Endpoint,team:String) { self.target=target; self.team=team }
    func listener(_ listener:NSXPCListener,shouldAcceptNewConnection connection:NSXPCConnection)->Bool {
        guard connection.effectiveUserIdentifier==geteuid() else {return false}
        connection.setCodeSigningRequirement(GatewayPlatform.requirement(id:"dev.local.profiledeck",team:team))
        connection.exportedInterface=NSXPCInterface(with:GatewayServiceIPC.self);connection.exportedObject=target;connection.resume();return true
    }
}
// Exercise the exact packaged worker supervisor without registering a LaunchAgent or opening a live vault.
GatewayVault.disallowKeychainInteraction()
let args=Array(CommandLine.arguments.dropFirst())
if args==["--check-state"],GatewayPlatform.validInstalledHelper(id:GatewayIdentity.supervisor) {
    do {let v=GatewayVault.live();if v.exists {_=try v.read()};exit(0)} catch {exit(1)}
}
if (args==["--restore"] || args==["--watch"]),GatewayRescue.checkLocation(.live()) {
    let v=GatewayVault.live()
    Task.detached {
        do {
            if args==["--watch"] {try await GatewayRescue.watch(vault:v){try await GatewayRecovery(v).run(MacRecovery(vault:v))}
            } else if try GatewayHandoff(v).existing() == nil {print("No handoff to restore.")}
            else {
                let outcome=try await GatewayRecovery(v).run(MacRecovery(vault:v),explicit:true)
                guard outcome == .restored else {throw GatewayError.blocked};print("Verified the previous service.")
            };exit(0)
        } catch {FileHandle.standardError.write(Data("Restore needs attention. Keep the previous app and protected recovery state.\n".utf8));exit(1)}
    };dispatchMain()
}
if args.count==4,args[0]=="--rehearsal-control" {
    do {
        let v=try GatewayVault.rehearsal(URL(fileURLWithPath:args[1]))
        guard let f=URL(string:args[2]),f.scheme=="http",f.host=="127.0.0.1",let port=f.port,port>1023,port != 8317 else {throw GatewayError.blocked}
        let binary=try GatewayPlatform.executableURL().deletingLastPathComponent().appendingPathComponent("OrneticGateway")
        let fixture=GatewaySupervisor(vault:v,binary:binary,fixture:f,session:args[3])
        Task.detached {
            await fixture.reconcile()
            while let line=readLine() {
                guard line.utf8.count<128<<10,let request=try? JSONDecoder().decode(ControlRequest.self,from:Data(line.utf8)) else {exit(2)}
                let result=await fixture.perform(request)
                guard var bytes=try? JSONEncoder().encode(result) else {exit(2)};bytes.append(10);FileHandle.standardOutput.write(bytes)
            };exit(0)
        };dispatchMain()
    } catch {exit(2)}
}
guard GatewayPlatform.validInstalledHelper(id:GatewayIdentity.supervisor),let sig=try? GatewayPlatform.signingInfo(),
      let supervisor = try? GatewayPlatform.executableURL() else { exit(1) }
let helper = supervisor.deletingLastPathComponent().appendingPathComponent("OrneticGateway")
let service=GatewaySupervisor(vault:.live(),binary:helper)
private let delegate=Listener(Endpoint(service),team:sig.team)
let listener=NSXPCListener(machServiceName:GatewayIdentity.mach);listener.delegate=delegate;listener.resume()
Task { await service.reconcile() }
RunLoop.main.run()
