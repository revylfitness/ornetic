import Foundation
import GatewayCore
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket

/// The client may accept compressed events while writing uncompressed requests.
/// Use the same bounded frame stream in both directions, with no HTTP redirect or reconnect.
struct UpstreamSocket: Sendable {
    let wire: SocketChannel, deflate: Bool
    private static let tls = Result { try NIOSSLContext(configuration:.makeClientConfiguration()) }
    private static let extensionOffer = "permessage-deflate; server_no_context_takeover; client_no_context_takeover"

    static func connect(_ account:GatewayAccount, grant:GatewayGrant, clientHead:HTTPRequestHead, transport:ProviderTransport) async throws -> Self {
        guard account.provider == .codex, account.websockets == true, !grant.pending else { throw GatewayError.unsupported }
        let oauth = grant.kind == .oauth
        let domain = oauth ? "chatgpt.com" : "api.openai.com"
        let path = oauth ? "/backend-api/codex/responses" : "/v1/responses"
        let fixture = transport.fixture, host = fixture == nil ? domain : "127.0.0.1", port = fixture?.port ?? 443
        var headers:HTTPHeaders = ["host": fixture == nil ? domain : "127.0.0.1:\(port)",
                                   "sec-websocket-extensions":extensionOffer, "openai-beta":"responses_websockets=2026-02-06"]
        for (k, v) in GatewayApplication.codexClientHeaders(from: clientHead) where k != "openai-beta" {
            headers.replaceOrAdd(name: k, value: v)
        }
        // No unvalidated data from an imported file can create a new HTTP header.
        func header(_ value:String) throws -> String {
            guard !value.isEmpty, value.utf8.count <= 32768, value.utf8.allSatisfy({ (33...126).contains($0) })
            else { throw GatewayError.invalid }
            return value
        }
        headers.add(name:"authorization",value:"Bearer " + (try header(grant.token)))
        if oauth, let workspace=account.workspace { headers.add(name:"chatgpt-account-id",value:try header(workspace)) }
        let head=HTTPRequestHead(version:.http1_1,method:.GET,uri:fixture == nil ? path : "/"+domain+path,headers:headers)
        let dial = ClientBootstrap(group:MultiThreadedEventLoopGroup.singleton).connectTimeout(.seconds(5))
        let (channel,result):(Channel,EventLoopFuture<Self>) = try await dial.connect(host:host,port:port) { ch in
            ch.eventLoop.makeCompletedFuture {
                let ops=ch.pipeline.syncOperations
                if fixture == nil { try ops.addHandler(NIOSSLClientHandler(context:try tls.get(),serverHostname:domain)) }
                let upgrade=NIOTypedWebSocketClientUpgrader<Self>(maxFrameSize:ResponsesSocket.capacity) { channel,response in
                    channel.eventLoop.makeCompletedFuture {
                        let extensions=response.headers["sec-websocket-extensions"]
                        guard extensions.isEmpty || (extensions.count==1 && !extensions[0].contains(",") &&
                            Set(extensions[0].lowercased().components(separatedBy:";").map{$0.trimmingCharacters(in:.whitespaces)}) ==
                                Set(["permessage-deflate","server_no_context_takeover","client_no_context_takeover"])),
                              !response.headers.contains(name:"sec-websocket-protocol") else { throw GatewayError.unsupported }
                        try channel.pipeline.syncOperations.addHandler(SocketControls(fromClient:false))
                        let wire=try SocketChannel(wrappingChannelSynchronously:channel, configuration:.init(backPressureStrategy:.init(lowWatermark:1,highWatermark:2)))
                        return Self(wire:wire,deflate:!extensions.isEmpty)
                    }
                }
                let config=NIOTypedHTTPClientUpgradeConfiguration(upgradeRequestHead:head,upgraders:[upgrade],
                    notUpgradingCompletionHandler:{$0.eventLoop.makeFailedFuture(GatewayError.unavailable)})
                return (ch,try ops.configureUpgradableHTTPClientPipeline(configuration:.init(upgradeConfiguration:config)))
            }
        }
        let deadline=channel.eventLoop.scheduleTask(in:.seconds(10)) { channel.close(promise:nil) }
        defer { deadline.cancel() }
        do { return try await withTaskCancellationHandler { try await result.get() } onCancel:{ channel.close(promise:nil) } }
        catch { channel.close(promise:nil); throw error }
    }
}
