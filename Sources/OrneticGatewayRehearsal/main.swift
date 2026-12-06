import Foundation
import GatewayCore
import NIOCore
import NIOPosix
import NIOHTTP1

// A separately signed, opt-in self-check. Its only arguments are aggregate counts.
// It cannot open a production vault, select an upstream or accept a client credential.
private final class FictionalProvider:ChannelInboundHandler,@unchecked Sendable {
    typealias InboundIn=HTTPServerRequestPart
    typealias OutboundOut=HTTPServerResponsePart
    var path=""
    func channelRead(context:ChannelHandlerContext,data:NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let h):path=h.uri
        case .body:break
        case .end:
            let data:String
            if path.contains("/oauth/usage") {data=#"{"five_hour":{"utilization":12,"resets_at":null}}"#}
            else if path.hasSuffix("/responses") {data="event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n"}
            else {data=#"{"type":"message","stop_reason":"end_turn","content":[{"type":"text","text":"fixture"}]}"#}
            let type=path.hasSuffix("/responses") ? "text/event-stream":"application/json"
            let h=HTTPHeaders([("Content-Type",type),("Content-Length",String(data.utf8.count))])
            context.write(wrapOutboundOut(.head(.init(version:.http1_1,status:.ok,headers:h))),promise:nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(.init(string:data)))),promise:nil);context.writeAndFlush(wrapOutboundOut(.end(nil)),promise:nil)
        }
    }
}
private func wire(_ port:Int,_ path:String,key:String,body:[String:Any]?=nil) async throws->[String:Any] {
    guard port>1023,port != 8317,let u=URL(string:"http://127.0.0.1:"+String(port)+path) else {throw GatewayError.invalid}
    var request=URLRequest(url:u,timeoutInterval:3);request.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
    if let body {request.httpMethod="POST";request.httpBody=try JSONSerialization.data(withJSONObject:body);request.setValue("application/json",forHTTPHeaderField:"Content-Type")}
    let cfg=URLSessionConfiguration.ephemeral;cfg.connectionProxyDictionary=[:];cfg.urlCredentialStorage=nil;cfg.httpCookieStorage=nil
    let session=URLSession(configuration:cfg);defer{session.invalidateAndCancel()}
    let (bytes,response)=try await session.data(for:request)
    guard (response as? HTTPURLResponse)?.statusCode==200,let obj=try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else {throw GatewayError.unavailable};return obj
}
private func check(counts:[Int]) async throws {
    let me=try GatewayPlatform.signingInfo(),binary=URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("OrneticGateway")
    let peer=try GatewayPlatform.signingInfo(binary)
    // Debug and release are separate signed families. Never mix their helpers;
    // this check only starts a temporary worker, not the installed service.
    let families = ["dev.local.profiledeck", "dev.local.profiledeck.debug"]
    guard peer.team == me.team, families.contains(where: {
        me.id == $0 + ".gateway.rehearsal" && peer.id == $0 + ".gateway.worker"
    }) else { throw GatewayError.unauthorized }
    let incoming=try await ServerBootstrap(group:MultiThreadedEventLoopGroup.singleton).childChannelInitializer{ ch in
        ch.eventLoop.makeCompletedFuture{try ch.pipeline.syncOperations.configureHTTPServerPipeline();try ch.pipeline.syncOperations.addHandler(FictionalProvider())}
    }.bind(host:"127.0.0.1",port:0).get()
    defer{incoming.close(promise:nil)}
    guard let port=incoming.localAddress?.port,port>1023,port != 8317 else {throw GatewayError.invalid}
    let tmp=FileManager.default.temporaryDirectory.appendingPathComponent("ornetic-check-"+UUID().uuidString),v=try GatewayVault.rehearsal(tmp)
    defer{try? FileManager.default.removeItem(at:tmp)}
    let management=KeyVerifier.issue(),model=KeyVerifier.issue()
    _=try v.bootstrap(port:0);try v.change { s in
        s.management=[KeyVerifier(management)];s.clients=[.init(name:"Rehearsal",consumers:[],key:model)];s.displayManagementKey=nil
        for (idx,n) in counts.enumerated() {
            let p:GatewayProvider=idx==0 ? .claude:.codex
            for i in 0..<n {
                let a=GatewayAccount(id:p.rawValue+String(i),index:p.rawValue+String(i),name:"Fictional",provider:p,models:["fictional"])
                s.accounts.append(a);s.grants[a.id] = .init(.oauth,token:"fictional")
            }
        }
    }
    let p=Process();p.executableURL=binary;p.arguments=["--rehearsal",tmp.path,"http://127.0.0.1:"+String(port),"0"]
    p.standardInput=FileHandle.nullDevice;p.standardOutput=FileHandle.nullDevice;p.standardError=FileHandle.nullDevice
    try p.run();defer{if p.isRunning {p.terminate();p.waitUntilExit()}}
    var workerPort:Int?
    for _ in 0..<80 {
        if let d=try? GatewayDisk.read(tmp.appendingPathComponent("ready.json")),let r=try? JSONDecoder().decode(GatewayReadiness.self,from:d),r.pid==p.processIdentifier {workerPort=r.port;break}
        guard p.isRunning else {throw GatewayError.unavailable};try await Task.sleep(for:.milliseconds(50))
    }
    guard let workerPort,let accounts=try await wire(workerPort,"/v0/management/auth-files",key:management)["files"] as? [[String:Any]],accounts.count==counts.reduce(0,+) else {throw GatewayError.unavailable}
    if counts[0]>0 {
        let usage=try await wire(workerPort,"/v0/management/api-call",key:management,body:["auth_index":"claude0","method":"GET","url":"https://api.anthropic.com/api/oauth/usage"])
        guard usage["status_code"] as? Int==200 else {throw GatewayError.unavailable}
        let reply=try await wire(workerPort,"/v1/messages",key:model,body:["model":"fictional","messages":[],"max_tokens":8])
        guard reply["stop_reason"] as? String=="end_turn" else {throw GatewayError.unavailable}
    }
    if counts[1]>0 {let reply=try await wire(workerPort,"/v1/responses",key:model,body:["model":"fictional","input":"rehearsal"]);guard reply["status"] as? String=="completed" else {throw GatewayError.unavailable}}
}
do {
    let args=Array(CommandLine.arguments.dropFirst()),counts=args.compactMap(Int.init)
    guard args.count==2,counts.count==2,counts.allSatisfy({(0...64).contains($0)}),counts.reduce(0,+)>0 else {throw GatewayError.invalid}
    try await check(counts:counts);print("Verified isolated account discovery and model routes.");exit(0)
} catch {FileHandle.standardError.write(Data("The isolated rehearsal did not pass. Easy remains unchanged.\n".utf8));exit(1)}
