import AppKit
import CryptoKit
import Foundation
import GatewayCore

/// Frozen before any incumbent mutation. Configuration and management material never leave the encrypted vault.
public struct MacRecoveryManifest:Codable,Sendable {
    public var journal:UUID,instance:String,port:Int,coreSHA256:String,bundleVersion:String,bundleTeam:String
    public var management:String,originalRevision:String,runOnStartup:Bool,startCoreOnLaunch:Bool
    public static func store(_ m:Self,in v:GatewayVault) throws {
        guard !v.isRehearsal else {throw GatewayError.blocked}
        try GatewayDisk.write(v.seal(JSONEncoder().encode(m),purpose:"mac-recovery-v1"),to:v.root.appendingPathComponent("mac-rescue.sealed"))
    }
    static func read(_ v:GatewayVault) throws ->Self {
        try JSONDecoder().decode(Self.self,from:v.unseal(GatewayDisk.read(v.root.appendingPathComponent("mac-rescue.sealed")),purpose:"mac-recovery-v1"))
    }
}
private final class RefuseRedirects:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest:URLRequest,completionHandler:@escaping (URLRequest?)->Void){completionHandler(nil)}
}
public struct MacRecovery:GatewayRecoveryAdapter {
    private let vault:GatewayVault,manifest:MacRecoveryManifest
    private let easy=URL(fileURLWithPath:"/Applications/EasyCLIProxyAPI.app",isDirectory:true)
    public init(vault:GatewayVault) throws {
        guard !vault.isRehearsal else {throw GatewayError.blocked}
        self.vault=vault;manifest=try MacRecoveryManifest.read(vault)
        let j=try GatewayHandoff(vault).read()
        guard j.id==manifest.journal,j.originalInstance==manifest.instance,j.originalRevision==manifest.originalRevision,
              manifest.bundleVersion=="0.3.120",manifest.coreSHA256=="5104191e63ad738f459b33cd492c43b61356302b9b1498f9e9ef416b5d910b12",
              !manifest.management.isEmpty,(1024...65535).contains(manifest.port) else {throw GatewayError.conflict}
    }
    private func signedOriginal() throws {
        guard let b=Bundle(url:easy),b.bundleIdentifier=="com.cpa.gui",b.infoDictionary?["CFBundleShortVersionString"] as? String==manifest.bundleVersion,
              try GatewayPlatform.signingInfo(easy).team==manifest.bundleTeam else {throw GatewayError.conflict}
        let f=EasySource.installedRoot.appendingPathComponent("cpa-core/cli-proxy-api")
        guard f.resolvingSymlinksInPath().path==f.path else {throw GatewayError.conflict}
        let fp=try FileHandle(forReadingFrom:f);defer{try? fp.close()}
        var hash=SHA256()
        while let data=try fp.read(upToCount:1<<20),!data.isEmpty {hash.update(data:data)}
        guard hash.finalize().map({String(format:"%02x",$0)}).joined()==manifest.coreSHA256 else {throw GatewayError.conflict}
    }
    public func owner() async throws ->GatewaySocketOwner {
        let status=ListenerInspection.inspect(port:manifest.port)
        switch status.owner {
        case .vacant:return .vacant
        case .easy:try signedOriginal();return .original
        case .ornetic,.other:
            if let row=try? JSONDecoder().decode(GatewayReadiness.self,from:GatewayDisk.read(vault.root.appendingPathComponent("ready.json"))),
               row.pid==status.pid,row.generation==(try GatewayHandoff(vault).read()).candidate,row.port==manifest.port {return .candidate}
            return .foreign
        case .unknown:return .unknown
        }
    }
    public func fenceCandidate(_ j:GatewayHandoff.Journal) async throws {
        guard try GatewayHandoff(vault).read().phase == .restoring else {throw GatewayError.blocked}
        // The independent worker observes the journal. Never send a signal to a PID from an old ready file.
        for _ in 0..<45 {
            if let release=try? GatewayFileLock(vault.root.appendingPathComponent("worker.lock"),wait:false) {
                withExtendedLifetime(release){};return
            };try await Task.sleep(for:.milliseconds(100))
        }
        throw GatewayError.busy
    }
    public func reconcileData(_ j:GatewayHandoff.Journal) async throws {
        guard try await owner() == .vacant else {throw GatewayError.busy}
        let archive=try EasySource.staged(in:vault)
        guard archive.revision==j.originalRevision else {throw GatewayError.conflict}
        // Before candidate activation the incumbent's original files are authoritative.
        if try vault.read().instance == archive.candidate.instance {
            try EasySource(EasySource.installedRoot).reconcileGrants(in:vault,originalRevision:j.originalRevision)
        } else {
            let p=try EasySource(EasySource.installedRoot).preview(key:vault.workerKey())
            guard j.candidate==nil,p.revision==archive.revision else {throw GatewayError.conflict}
        }
    }
    public func restoreOriginalPolicy(_ j:GatewayHandoff.Journal) async throws {
        let source=EasySource(EasySource.installedRoot),p=try source.preview(key:vault.workerKey())
        if p.startCoreOnLaunch==manifest.startCoreOnLaunch,p.runOnStartup==manifest.runOnStartup{return}
        guard try await owner() == .vacant,
              await MainActor.run(body:{ NSRunningApplication.runningApplications(withBundleIdentifier:"com.cpa.gui").isEmpty }) else {throw GatewayError.busy}
        try source.restoreStartupFlags(run:manifest.runOnStartup,start:manifest.startCoreOnLaunch)
    }
    public func startOriginal(_ j:GatewayHandoff.Journal) async throws {
        try signedOriginal();guard try await owner() == .vacant else {throw GatewayError.busy}
        // Relaunch the recorded bundle normally. Do not start or terminate a core executable by name.
        try await MainActor.run {
            guard NSRunningApplication.runningApplications(withBundleIdentifier:"com.cpa.gui").isEmpty else {throw GatewayError.busy}
        }
        let configuration=NSWorkspace.OpenConfiguration();configuration.activates=false;configuration.createsNewApplicationInstance=false
        _=try await NSWorkspace.shared.openApplication(at:easy,configuration:configuration)
    }
    public func verifyOriginal(_ j:GatewayHandoff.Journal) async throws ->Bool {
        for _ in 0..<50 {
            switch try await owner() {
            case .original:
                let cfg=URLSessionConfiguration.ephemeral;cfg.httpCookieStorage=nil;cfg.urlCredentialStorage=nil;cfg.connectionProxyDictionary=[:];cfg.timeoutIntervalForRequest=2
                let session=URLSession(configuration:cfg,delegate:RefuseRedirects(),delegateQueue:nil);defer {session.invalidateAndCancel()}
                guard let u=URL(string:"http://127.0.0.1:"+String(manifest.port)+"/v8/management/server/server-id") else {return false}
                var req=URLRequest(url:u);req.setValue("Bearer "+manifest.management,forHTTPHeaderField:"Authorization")
                let (data,r)=try await session.data(for:req)
                guard let http=r as? HTTPURLResponse,http.statusCode==200,data.count<8192,
                      let obj=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],obj["server-id"] as? String==manifest.instance else {return false}
                let p=try EasySource(EasySource.installedRoot).preview(key:vault.workerKey());return p.startCoreOnLaunch==manifest.startCoreOnLaunch && p.runOnStartup==manifest.runOnStartup
            case .vacant:try await Task.sleep(for:.milliseconds(400))
            default:return false
            }
        };return false
    }
    public func resumeCommitted(_ j:GatewayHandoff.Journal) async throws {throw GatewayError.blocked} // Owned by GatewaySupervisor, never the rescue executable.
}
