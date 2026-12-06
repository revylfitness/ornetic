import Foundation
import CryptoKit
import GatewayCore
import GatewayControl

/// Exercise the real watchdog with a pinned, loopback-only incumbent in a
/// disposable directory. This adapter is never linked into the app or rescue helper.
actor ReferenceRecovery: GatewayRecoveryAdapter {
    let vault:GatewayVault, port:Int, binary:URL, source:EasySource
    private var original:Process?
    init(vault:GatewayVault, port:Int) throws {
        let parent=vault.root.deletingLastPathComponent()
        guard vault.isRehearsal, parent.lastPathComponent.hasPrefix("ornetic-transfer-"),
              vault.root.lastPathComponent=="ornetic-candidate", (1024...65535).contains(port),port != 8317 else { throw GatewayError.blocked }
        self.vault=vault; self.port=port; binary=parent.appendingPathComponent("reference")
        source=EasySource(vault.root.appendingPathComponent("easy"))
        guard try source.listenerPort(loopbackOnly:true)==port,
              SHA256.hash(data:try Data(contentsOf:binary)).map({String(format:"%02x",$0)}).joined()=="5104191e63ad738f459b33cd492c43b61356302b9b1498f9e9ef416b5d910b12" else { throw GatewayError.blocked }
    }
    func owner() throws -> GatewaySocketOwner {
        let listener=ListenerInspection.inspect(port:port)
        if listener.owner == .vacant { return .vacant }
        guard let pid=listener.pid else { return .unknown }
        if let child=original, child.isRunning, child.processIdentifier==pid { return .original }
        if let data=try? GatewayDisk.read(vault.root.appendingPathComponent("ready.json")),
           let row=try? JSONDecoder().decode(GatewayReadiness.self,from:data),
           row.pid==pid, row.port==port, row.generation==(try GatewayHandoff(vault).read()).candidate { return .candidate }
        return .foreign
    }
    func fenceCandidate(_ j:GatewayHandoff.Journal) async throws {
        for _ in 0..<40 {
            if let lock=try? GatewayFileLock(vault.root.appendingPathComponent("worker.lock"),wait:false) { withExtendedLifetime(lock){}; return }
            try await Task.sleep(for:.milliseconds(100))
        }
        throw GatewayError.busy
    }
    func reconcileData(_ j:GatewayHandoff.Journal) throws {
        guard try owner() == .vacant else { throw GatewayError.busy }
        try source.reconcileGrants(in:vault,originalRevision:j.originalRevision)
    }
    func restoreOriginalPolicy(_ j:GatewayHandoff.Journal) {} // no login policy in this fixture
    func startOriginal(_ j:GatewayHandoff.Journal) throws {
        guard try owner() == .vacant, original == nil else { throw GatewayError.busy }
        let core=source.root.appendingPathComponent("cpa-core"), p=Process()
        p.executableURL=binary; p.currentDirectoryURL=core; p.arguments=["-config",core.appendingPathComponent("config.yaml").path]
        p.standardInput=FileHandle.nullDevice; p.standardOutput=FileHandle.nullDevice; p.standardError=FileHandle.nullDevice
        try p.run(); original=p
        try GatewayDisk.write(Data(String(p.processIdentifier).utf8),to:vault.root.appendingPathComponent("restored-pid"))
    }
    func verifyOriginal(_ j:GatewayHandoff.Journal) async throws -> Bool {
        for _ in 0..<60 {
            if try owner() == .original {
                let transport=URLSessionConfiguration.ephemeral; transport.connectionProxyDictionary=[:]
                let session=URLSession(configuration:transport); defer { session.invalidateAndCancel() }
                var r=URLRequest(url:URL(string:"http://127.0.0.1:"+String(port)+"/v8/management/server/server-id")!,timeoutInterval:1)
                r.setValue("Bearer fictional-transfer-management",forHTTPHeaderField:"Authorization")
                let (body,response)=try await session.data(for:r)
                let fields=try JSONSerialization.jsonObject(with:body) as? [String:Any]
                return (response as? HTTPURLResponse)?.statusCode==200 && fields?["server-id"] as? String==j.originalInstance
            }
            try await Task.sleep(for:.milliseconds(100))
        }
        return false
    }
    func resumeCommitted(_ j:GatewayHandoff.Journal) throws { throw GatewayError.unsupported }
}
