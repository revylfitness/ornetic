import Foundation
import GatewayCore
import GatewayControl

// This adapter is in the development-only target. Both instances use fictional grants in different temporary stores.
struct FaultRehearsal:GatewayRecoveryAdapter {
    let vault:GatewayVault, incumbent:GatewayVault, stub:URL, binary:URL,port:Int
    init(root:URL,stub:URL,binary:URL,port:Int) throws {
        vault=try .rehearsal(root);incumbent=try .rehearsal(root.appendingPathComponent("ornetic-original"))
        guard stub.scheme=="http",stub.host=="127.0.0.1",let p=stub.port,p>1023,p != 8317,(1024...65535).contains(port),port != 8317,
              binary.lastPathComponent=="OrneticGateway" else {throw GatewayError.invalid}
        self.stub=stub;self.binary=binary;self.port=port
    }
    func handshake(_ store:GatewayVault)->GatewayReadiness? {
        guard let b=try? GatewayDisk.read(store.root.appendingPathComponent("ready.json")),
              let row=try? JSONDecoder().decode(GatewayReadiness.self,from:b),row.instance==(try? store.read().instance),row.port==port else {return nil}
        return row
    }
    func owner() async throws ->GatewaySocketOwner {
        let s=ListenerInspection.inspect(port:port)
        if s.owner == .vacant { return .vacant }
        guard let pid=s.pid else {return .unknown}
        if pid==handshake(incumbent)?.pid{return .original}
        if pid==handshake(vault)?.pid{return .candidate}
        return .foreign
    }
    func fenceCandidate(_ j:GatewayHandoff.Journal) async throws {
        for _ in 0..<40 {
            if let released=try? GatewayFileLock(vault.root.appendingPathComponent("worker.lock"),wait:false) {withExtendedLifetime(released){};return}
            try await Task.sleep(for:.milliseconds(100))
        };throw GatewayError.busy
    }
    func reconcileData(_ j:GatewayHandoff.Journal) async throws {
        let s=try vault.read()
        guard s.rotations?.isEmpty != false,s.grants.values.allSatisfy({!$0.pending}) else {throw GatewayError.blocked}
    }
    func restoreOriginalPolicy(_ j:GatewayHandoff.Journal) async throws {}
    func launch(_ store:GatewayVault) throws {
        let p=Process();p.executableURL=binary;p.arguments=["--rehearsal",store.root.path,stub.absoluteString,String(port)]
        p.standardInput=FileHandle.nullDevice;p.standardOutput=FileHandle.nullDevice;p.standardError=FileHandle.nullDevice;try p.run()
    }
    func startOriginal(_ j:GatewayHandoff.Journal) async throws {guard try await owner() == .vacant else {throw GatewayError.busy};try launch(incumbent)}
    func verifyOriginal(_ j:GatewayHandoff.Journal) async throws ->Bool {
        for _ in 0..<50 {
            if try await owner() == .original {
                let url=URL(string:"http://127.0.0.1:"+String(port)+"/v8/management/server/server-id")!
                var req=URLRequest(url:url);req.setValue("Bearer fixture-management",forHTTPHeaderField:"Authorization")
                let (body,r)=try await URLSession.shared.data(for:req)
                let data=(try? JSONSerialization.jsonObject(with:body)) as? [String:Any]
                let expected=try incumbent.read().instance
                return (r as? HTTPURLResponse)?.statusCode==200 && data?["server-id"] as? String == expected
            }
            try await Task.sleep(for:.milliseconds(100))
        };return false
    }
    func resumeCommitted(_ j:GatewayHandoff.Journal) async throws {if try await owner() == .vacant {try launch(vault)}}
}
