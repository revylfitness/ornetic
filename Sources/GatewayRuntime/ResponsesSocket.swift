import Foundation
import NIOCore
import NIOHTTP1
import NIOWebSocket
import CGatewayCodec
import GatewayCore
import ProfileKit

typealias GatewayHTTPChannel = NIOAsyncChannel<HTTPServerRequestPart,HTTPServerResponsePart>
typealias SocketChannel = NIOAsyncChannel<WebSocketFrame,WebSocketFrame>
enum GatewayPeer: Sendable {
    case http(GatewayHTTPChannel, firstUpgradeHeader: String?)
    case socket(SocketChannel, HTTPRequestHead, Bool)
}
struct PendingPeer: Sendable {
    let channel: Channel, result: EventLoopFuture<GatewayPeer>
}
// The typed NIO upgrader consumes a declined upgrade request. Return a real
// HTTP response on this path so the client never waits for a discarded head.
private func denyUpgrade(_ ch:Channel,_ status:HTTPResponseStatus) -> EventLoopFuture<Void> {
    let response=HTTPResponseHead(version:.http1_1,status:status,headers:["content-length":"0","connection":"close"])
    ch.write(HTTPServerResponsePart.head(response),promise:nil)
    return ch.writeAndFlush(HTTPServerResponsePart.end(nil)).flatMap { ch.close() }
}
private final class UpgradeShape:ChannelInboundHandler,RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias InboundOut = HTTPServerRequestPart
    private let firstUpgradeHeader: NIOLoopBoundBox<String?>
    private var denied=false
    init(firstUpgradeHeader: NIOLoopBoundBox<String?>) { self.firstUpgradeHeader = firstUpgradeHeader }
    func channelRead(context:ChannelHandlerContext,data:NIOAny) {
        guard !denied else {return}
        guard case .head(var h)=unwrapInboundIn(data) else { context.fireChannelRead(data); return }
        if h.headers.contains(name:"upgrade") {
            let websocket = h.headers[canonicalForm:"upgrade"].map({$0.lowercased()}) == ["websocket"]
            let switching = h.headers[canonicalForm:"connection"].contains(where:{$0.lowercased()=="upgrade"})
            if h.method == .POST, websocket, !switching,
               !h.headers.contains(where: { $0.name.lowercased().hasPrefix("sec-websocket-") }) {
                // This POST does not request a protocol switch. NIO's typed upgrader
                // routes by Upgrade alone. Keep the original for the HTTP middleware,
                // which matches v8 by leaving this response uncompressed.
                firstUpgradeHeader.value = h.headers.first(name:"upgrade")
                h.headers.remove(name:"upgrade")
            } else {
                guard websocket, switching, h.method == .GET, h.headers["sec-websocket-version"]==["13"],
                  h.headers["sec-websocket-key"].count==1, Data(base64Encoded:h.headers["sec-websocket-key"][0])?.count==16,
                  !h.headers.contains(name:"transfer-encoding"), (h.headers.first(name:"content-length") ?? "0")=="0" else {
                    denied=true; _=denyUpgrade(context.channel,.badRequest);return
                }
            }
        }
        context.fireChannelRead(wrapInboundOut(.head(h)))
        context.pipeline.syncOperations.removeHandler(self,promise:nil)
    }
}
/// Answer pings and close the channel even while an upstream turn has not
/// delivered an event. Closing the channel cancels the in-flight provider task.
final class SocketControls:ChannelInboundHandler {
    let fromClient: Bool
    init(fromClient: Bool = true) { self.fromClient = fromClient }
    typealias InboundIn=WebSocketFrame
    typealias OutboundOut=WebSocketFrame
    func userInboundEventTriggered(context:ChannelHandlerContext,event:Any) {
        if event is IdleStateHandler.IdleStateEvent {context.close(promise:nil)} else {context.fireUserInboundEventTriggered(event)}
    }
    func channelRead(context:ChannelHandlerContext,data:NIOAny) {
        let f=unwrapInboundIn(data)
        guard (f.maskKey != nil) == fromClient, !f.rsv2, !f.rsv3 else {context.close(promise:nil);return}
        guard f.opcode.isControlOpcode else {context.fireChannelRead(data);return}
        guard f.fin, !f.rsv1, f.data.readableBytes <= 125 else {context.close(promise:nil);return}
        switch f.opcode {
        case .ping: context.writeAndFlush(wrapOutboundOut(.init(fin:true,opcode:.pong,maskKey:fromClient ? nil : .random(),data:f.unmaskedData)),promise:nil)
        case .pong: break
        case .connectionClose:
            let ch=context.channel
            ch.writeAndFlush(WebSocketFrame(fin:true,opcode:.connectionClose,maskKey:fromClient ? nil : .random(),data:ByteBuffer())).whenComplete {_ in ch.close(promise:nil)}
        default: context.close(promise:nil)
        }
    }
}

/// The gateway does not persist a transcript. Native WebSocket turns stay on one
/// provider connection and one credential; a lost acknowledgement cannot replay.
enum ResponsesSocket {
    static let capacity = 2 << 20
    private final class Slot {
        private static let available = DispatchSemaphore(value:12)
        init?() { guard Self.available.wait(timeout:.now()) == .success else {return nil} }
        deinit {Self.available.signal()}
    }
    private static func offersDeflate(_ head: HTTPRequestHead) -> Bool {
        for offer in head.headers["sec-websocket-extensions"].joined(separator:",").lowercased().split(separator:",") {
            let parts = offer.components(separatedBy:";").map { $0.trimmingCharacters(in:.whitespaces) }
            if parts.first == "permessage-deflate", parts.dropFirst().allSatisfy({
                ["client_max_window_bits","client_max_window_bits=15","server_max_window_bits=15","client_no_context_takeover","server_no_context_takeover"].contains($0)
            }) {return true}
        }
        return false
    }
    static func configure(_ ch:Channel, app:GatewayApplication) throws -> PendingPeer {
        let ops = ch.pipeline.syncOperations
        let negotiated = NIOLoopBoundBox(false, eventLoop:ch.eventLoop)
        let firstUpgradeHeader = NIOLoopBoundBox<String?>(nil, eventLoop:ch.eventLoop)
        let upgrader = NIOTypedWebSocketServerUpgrader<GatewayPeer>(maxFrameSize:capacity, shouldUpgrade:{ ch,head in
            ch.eventLoop.makeFutureWithTask { () -> HTTPHeaders? in
                guard let ex = try? Exchange(head:head,data:Data()), let image = try? app.vault.read(),
                      let key=try? ex.key(model:true), image.clients.contains(where:{$0.enabled && $0.verifier.accepts(key)})
                else {try? await denyUpgrade(ch,.unauthorized).get();return nil}
                guard head.uri == "/v1/responses", !head.headers.contains(name:"origin")
                else {try? await denyUpgrade(ch,.forbidden).get();return nil}
                // An HTTP-only native vault or a provisional trial cannot upgrade.
                // An authenticated client can still select its ordinary HTTP transport.
                guard let compression=image.responsesSocketCompression, (try? GatewayHandoff(app.vault).ordinary { true }) == true
                else {try? await denyUpgrade(ch,.notFound).get();return nil}
                var headers = HTTPHeaders()
                if compression && offersDeflate(head) {
                    headers.add(name:"sec-websocket-extensions",value:"permessage-deflate; server_no_context_takeover; client_no_context_takeover")
                }
                return headers
            }.map { headers in
                negotiated.value = headers?.contains(name:"sec-websocket-extensions") == true
                return headers
            }
        },upgradePipelineHandler:{ ch,head in ch.eventLoop.makeCompletedFuture {
            try ch.pipeline.syncOperations.addHandler(IdleStateHandler(allTimeout:.seconds(180)))
            try ch.pipeline.syncOperations.addHandler(SocketControls())
            let ws = try SocketChannel(wrappingChannelSynchronously:ch,configuration:.init(backPressureStrategy:.init(lowWatermark:1,highWatermark:2)))
            return .socket(ws,head,negotiated.value)
        }})
        let config = NIOUpgradableHTTPServerPipelineConfiguration<GatewayPeer>(upgradeConfiguration:.init(upgraders:[upgrader],notUpgradingCompletionHandler:{ ch in
            ch.eventLoop.makeCompletedFuture { try .http(GatewayHTTPChannel(wrappingChannelSynchronously:ch), firstUpgradeHeader:firstUpgradeHeader.value) }
        }))
        let result = try ops.configureUpgradableHTTPServerPipeline(configuration:config)
        let upgrade = try ops.handler(type:NIOTypedHTTPServerUpgradeHandler<GatewayPeer>.self)
        try ops.addHandler(UpgradeShape(firstUpgradeHeader:firstUpgradeHeader),position:.before(upgrade))
        return PendingPeer(channel:ch,result:result)
    }
    private static func transform(_ data:Data, encode:Bool) throws -> Data {
        guard !data.isEmpty, data.count <= capacity else { throw GatewayError.invalid }
        // Keep ordinary frames small. Incompressible outbound bytes may expand;
        // send them as identity frames instead. Decoded size is bounded too.
        var size = min(capacity+1,max(512,data.count*2+128))
        while true {
            var bytes = Data(count:size), written=size
            let rc = data.withUnsafeBytes { input in bytes.withUnsafeMutableBytes { output in
                gw_ws_message(encode ? 1 : 0,input.bindMemory(to:UInt8.self).baseAddress,input.count,output.bindMemory(to:UInt8.self).baseAddress,&written)
            } }
            if rc == 0, written <= capacity {bytes.count=written;return bytes}
            if size == capacity+1 {throw GatewayError.invalid}
            size = min(capacity+1,size*2)
        }
    }
    private struct Assembly {
        var buffer=Data(), compressed=false, parts=0
        mutating func read(_ f:WebSocketFrame, negotiated:Bool, fromClient:Bool) throws -> Data? {
            guard !f.rsv2, !f.rsv3, (f.maskKey != nil) == fromClient else {throw GatewayError.invalid}
            switch f.opcode {
            case .text,.binary:
                guard parts==0, !f.rsv1 || negotiated else {throw GatewayError.invalid}; compressed=f.rsv1
            case .continuation: guard parts>0, !f.rsv1 else {throw GatewayError.invalid}
            default: throw GatewayError.invalid
            }
            let bytes=f.unmaskedData
            guard parts<256, bytes.readableBytes <= capacity-buffer.count else {throw GatewayError.invalid}
            buffer.append(contentsOf:bytes.readableBytesView);parts+=1
            guard f.fin else {return nil}
            defer {self=Self()}
            return try compressed ? transform(buffer,encode:false) : buffer
        }
    }

    struct Reader {
        var frames: NIOAsyncChannelInboundStream<WebSocketFrame>.AsyncIterator
        let deflate: Bool, fromClient: Bool
        private var assembly = Assembly()
        init(_ stream: NIOAsyncChannelInboundStream<WebSocketFrame>, deflate: Bool, fromClient: Bool) {
            frames = stream.makeAsyncIterator(); self.deflate = deflate; self.fromClient = fromClient
        }
        mutating func next() async throws -> Data? {
            while let frame = try await frames.next() {
                if let data = try assembly.read(frame, negotiated:deflate, fromClient:fromClient) { return data }
            }
            return nil
        }
    }
    private enum TurnError: Error { case orphan }
    typealias Output = NIOAsyncChannelOutboundWriter<WebSocketFrame>
    static func send(_ data:Data, to out:Output, compress:Bool, mask:Bool = false) async throws {
        guard data.count <= capacity else { throw GatewayError.invalid }
        let coded = compress && !data.isEmpty ? try? transform(data,encode:true) : nil
        try await out.write(.init(fin:true,rsv1:coded != nil,opcode:.text,maskKey:mask ? .random() : nil,data:ByteBuffer(bytes:coded ?? data)))
    }
    struct Turn {
        let image: GatewayImage, client: GatewayClient, requested: String, model: String
        var object: [String:JSONValue]
        init(_ data:Data, app:GatewayApplication, key:String, previous:String?, defaultModel:String?) throws {
            image = try app.vault.read()
            guard try GatewayHandoff(app.vault).ordinary({true}), image.responsesSocketCompression != nil,
                  let client=image.clients.first(where:{$0.enabled && $0.verifier.accepts(key)}),
                  image.http.maxBodyBytes == 0 || data.count <= image.http.maxBodyBytes,
                  let obj=try JSONValue.parse(data).objectValue, obj["type"] == "response.create",
                  obj["input"]?.arrayValue != nil || (obj["generate"] == false && obj["input"] == nil) else { throw GatewayError.unsupported }
            if let id=obj["previous_response_id"], id != .null {
                guard let value=id.stringValue, !value.isEmpty, value==previous else { throw TurnError.orphan }
            }
            guard let requested=obj["model"]?.stringValue ?? defaultModel, !requested.isEmpty else { throw GatewayError.invalid }
            self.client=client; self.requested=requested; model=image.aliases[requested]?.model ?? requested
            object=obj; object["model"] = .string(model)
            if let effort=image.aliases[requested]?.effort {
                var r=obj["reasoning"]?.objectValue ?? [:]; r["effort"] = .string(effort); object["reasoning"] = .object(r)
            }
        }
    }
    private static func forward(_ turn:Turn, account:GatewayAccount, grant:GatewayGrant, upstream:inout Reader,
                                provider:Output, client:Output, compressUp:Bool, compressDown:Bool, app:GatewayApplication) async throws -> String {
        var usage = UsageAttempt(requestID:UUID().uuidString.lowercased())
        defer {
            if Task.isCancelled, usage.status != 200 { usage.status=499 }
            app.record(turn.image,op:GatewayOperation.responses.rawValue,account:account.id,model:turn.model,status:usage.status,
                       outcome:usage.status==200 ? "completed":"interrupted",meter:usage.meter,clientID:turn.client.id)
            if turn.image.usage, let current=try? app.vault.read(), current.usage {
                app.usageQueue.append(usage.row(account:account,client:turn.client.id,kind:grant.kind,model:turn.model,alias:turn.requested,
                    op:.responses,stream:true,effort:turn.object["reasoning"]?["effort"]?.stringValue),retention:current.queueLifetime)
            }
        }
        var obj=turn.object
        if grant.kind == .oauth { obj["store"]=false; if obj["instructions"]==nil { obj["instructions"]="" } }
        try Task.checkCancellation()
        try await send(JSONValue.object(obj).canonicalData,to:provider,compress:compressUp,mask:true)
        while let event=try await upstream.next() {
            if usage.firstByteMs==0 { usage.firstByteMs=usage.elapsed() }
            let parsed=try JSONValue.parse(event)
            guard let type=parsed["type"]?.stringValue, !["error","response.failed","response.incomplete"].contains(type) else {throw GatewayError.unavailable}
            if type=="response.completed" || type=="response.done" {
                guard parsed["response"]?["status"]=="completed", let id=parsed["response"]?["id"]?.stringValue,
                      !id.isEmpty, id.utf8.count<=256 else { throw GatewayError.unavailable }
                usage.meter.merge(parsed["response"]?["usage"]); usage.responseModel=parsed["response"]?["model"]?.stringValue
                try await send(event,to:client,compress:compressDown); usage.status=200; return id
            }
            try await send(event,to:client,compress:compressDown)
        }
        throw GatewayError.unavailable
    }

    static func serve(_ ws:SocketChannel, head:HTTPRequestHead, compressed:Bool, app:GatewayApplication) async throws {
        guard let slot=Slot() else { try await ws.channel.close(); return }
        defer { withExtendedLifetime(slot) {} }
        let key=try Exchange(head:head,data:Data()).key(model:true)
        try await ws.executeThenClose { input,out in
            do {
                var downstream=Reader(input,deflate:compressed,fromClient:true)
                guard let first=try await downstream.next() else { return }
                let start=try Turn(first,app:app,key:key,previous:nil,defaultModel:nil)
                guard let account=await app.pool.next(start.image,operation:.responses,model:start.model,client:start.client,excluding:[]),
                      account.provider == .codex || account.provider == .openai else { throw GatewayError.unsupported }
                if account.websockets != true {
                    try await httpConversation(start:start,account:account,key:key,downstream:&downstream,out:out,compressed:compressed,app:app)
                    return
                }
                guard start.object["generate"] != false else { throw GatewayError.unsupported }
                let grant=try await app.currentGrant(account.id,trial:nil)
                let peer=try await UpstreamSocket.connect(account,grant:grant,transport:app.transport)
                try await withTaskCancellationHandler {
                    try await peer.wire.executeThenClose { events,requests in
                        var upstream=Reader(events,deflate:peer.deflate,fromClient:false), turn=start
                        while true {
                            let limit=peer.wire.channel.eventLoop.scheduleTask(in:.seconds(180)) { peer.wire.channel.close(promise:nil) }
                            let id:String
                            do {
                                defer { limit.cancel() }
                                id=try await forward(turn,account:account,grant:grant,upstream:&upstream,provider:requests,client:out,
                                compressUp:peer.deflate && turn.image.responsesSocketCompression == true,compressDown:compressed,app:app)
                            }
                            guard let data=try await downstream.next() else { return }
                            turn=try Turn(data,app:app,key:key,previous:id,defaultModel:turn.requested)
                            guard turn.object["generate"] != false, turn.client==start.client, turn.model==start.model, turn.image.accounts.contains(account),
                                  turn.image.grants[account.id]==grant, (grant.expires ?? .distantFuture)>Date(),
                                  (account.disableCooling ?? turn.image.disableCooling ?? false) || (turn.image.cooldowns[account.id] ?? .distantPast)<=Date(),
                                  turn.image.responsesSocketCompression==start.image.responsesSocketCompression else { throw GatewayError.conflict }
                        }
                    }
                } onCancel: { peer.wire.channel.close(promise:nil) }
            } catch {
                if !Task.isCancelled {
                    let reply:JSONValue = error is TurnError ?
                        ["type":"error","status":400,"error":["type":"invalid_request_error","code":"previous_response_not_found","param":"previous_response_id","message":"Previous response is not available on this connection."]] :
                        ["type":"error","status":409,"error":["type":"invalid_request_error","code":"session_ended","message":"The turn could not continue. No input was replayed."]]
                    try? await send(reply.canonicalData,to:out,compress:compressed)
                }
            }
        }
    }
}
