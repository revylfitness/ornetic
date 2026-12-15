import Foundation
import GatewayCore

public enum GatewayClientConnection {
    public static func perform(_ request: ControlRequest) async -> ControlReply {
        guard let identity = try? GatewayPlatform.signingInfo(), identity.id == "dev.local.profiledeck" else { return .init(error:"Open the installed, signed Ornetic app to manage its background service.") }
        let connection=NSXPCConnection(machServiceName:GatewayIdentity.mach)
        connection.setCodeSigningRequirement(GatewayPlatform.requirement(id:GatewayIdentity.supervisor,team:identity.team))
        connection.remoteObjectInterface=NSXPCInterface(with:GatewayServiceIPC.self)
        return await withCheckedContinuation { cont in
            let once = GatewayOneReply(connection,cont)
            connection.interruptionHandler={ once.finish(.init(error:"The background service was interrupted.")) }
            connection.invalidationHandler={ once.finish(.init(error:"The background service is unavailable. Check Login Items in System Settings.")) }
            connection.resume()
            DispatchQueue.global().asyncAfter(deadline:.now()+([ControlVerb.finishSignIn,.renewAccount,.fetchQuotas,.refreshModels,.readInstance,.saveInstance,.addInstance].contains(request.verb) ? 25:6)) { once.finish(.init(error:"The background service did not answer.")) }
            guard let proxy=connection.remoteObjectProxyWithErrorHandler({ _ in once.finish(.init(error:"The background service is unavailable.")) }) as? GatewayServiceIPC, let data=try? JSONEncoder().encode(request) else {once.finish(.init(error:"The service connection failed."));return}
            proxy.perform(data) { bytes in once.finish((try? JSONDecoder().decode(ControlReply.self,from:bytes)) ?? .init(error:"The service returned an unreadable reply.")) }
        }
    }
}
private final class GatewayOneReply: @unchecked Sendable {
    let lock=NSLock();var completion:CheckedContinuation<ControlReply,Never>?
    let connection:NSXPCConnection
    init(_ c:NSXPCConnection,_ reply:CheckedContinuation<ControlReply,Never>) { connection=c;completion=reply }
    func finish(_ r:ControlReply) {
        lock.lock();let c=completion;completion=nil;lock.unlock()
        guard let c else{return};connection.invalidationHandler=nil;connection.interruptionHandler=nil;connection.invalidate();c.resume(returning:r)
    }
}
