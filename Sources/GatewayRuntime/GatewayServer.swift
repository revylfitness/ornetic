import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import GatewayCore
import ProfileKit

public enum GatewayServer {
    public static func run(vault: GatewayVault, port: Int, transport: ProviderTransport, generation: String = UUID().uuidString, ready: @escaping @Sendable (GatewayReadiness) throws -> Void) async throws {
        guard (0...65535).contains(port), (vault.isRehearsal || transport.fixture == nil),
              !vault.isRehearsal || port == 0 || (1024...65535).contains(port) && port != 8317 else { throw GatewayError.invalid }
        let img = try vault.read()
        let lock = try GatewayFileLock(vault.root.appendingPathComponent("worker.lock"),wait:false); defer { withExtendedLifetime(lock) {} }
        _ = try GatewayHandoff(vault).mode(generation:generation)
        let app = GatewayApplication(vault:vault,transport:transport,generation:generation)
        let listener: NIOAsyncChannel<PendingPeer,Never> = try await ServerBootstrap(group:MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.backlog,value:64)
            .serverChannelOption(.socketOption(.so_reuseaddr),value:1)
            .childChannelOption(.socketOption(.tcp_nodelay),value:1)
            .bind(host:"127.0.0.1",port:port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try ResponsesSocket.configure(channel,app:app)
                }
            }
        guard let bound = listener.channel.localAddress?.port else { throw GatewayError.unavailable }
        do { try ready(.init(generation:app.generation,instance:img.instance,port:bound,pid:getpid())) }
        catch { try? await listener.channel.close(); throw error }
        let refreshTask = Task {
            guard let oauth = try? ProviderOAuth(vault: vault, transport: transport) else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                // Handoff trials must never spend a live refresh token.
                do {
                    if try GatewayHandoff(vault).mode(generation: generation) == nil {
                        try await oauth.refreshNext()
                    }
                } catch {
                    // The vault records exchange failures. A locked vault can be retried on the next tick.
                }
            }
        }
        defer { refreshTask.cancel() }
        let limit = Connections()
        try await listener.executeThenClose { inbound in
            try await withThrowingDiscardingTaskGroup { group in
                for try await c in inbound {
                    guard await limit.take() else { try? await c.channel.close(); continue }
                    group.addTask {
                        let task = Task {
                            switch try await c.result.get() {
                            case .http(let http, let firstUpgradeHeader):
                                try await http.executeThenClose { input,writer in try await serve(input,raw:writer,app:app,firstUpgradeHeader:firstUpgradeHeader) }
                            case .socket(let ws, let head, let compressed):
                                try await ResponsesSocket.serve(ws,head:head,compressed:compressed,app:app)
                            }
                        }
                        c.channel.closeFuture.whenComplete { _ in task.cancel() }
                        _ = await task.result
                        await limit.release()
                    }
                }
            }
        }
    }
    private static func serve(_ input: NIOAsyncChannelInboundStream<HTTPServerRequestPart>, raw: RawWriter,
                              app: GatewayApplication, firstUpgradeHeader: String?) async throws {
        var head: HTTPRequestHead?, body: BodyBuffer?
        var initialUpgrade = firstUpgradeHeader
        var writer = Writer(raw)
        for try await part in input {
            var endReceived = false
            do {
                switch part {
                case .head(var h):
                    if let value = initialUpgrade {
                        h.headers.replaceOrAdd(name:"upgrade",value:value)
                        initialUpgrade = nil
                    }
                    let image = try app.vault.read(), settings = image.http
                    head = h
                    // In v8 the declared length runs before the compression middleware.
                    if settings.maxBodyBytes > 0, let n = h.headers.first(name:"content-length").flatMap(Int.init), n > settings.maxBodyBytes {
                        writer = Writer(raw,head:h)
                        throw BodyFailure.declaredSize
                    }
                    writer = Writer(raw,head:h,settings:settings)
                    let hasBody = h.headers.contains(name:"transfer-encoding") || (h.headers.first(name:"content-length").flatMap(Int.init) ?? 0) > 0
                    if hasBody { try app.authorizeBody(Exchange(head:h,data:Data()),image:image) }
                    body = BodyBuffer(limit:settings.maxBodyBytes,admission:BodyAdmission())
                case .body(let buffer):
                    guard let body else { return }
                    try buffer.withUnsafeReadableBytes { try body.append($0,overflow:.wireSize) }
                case .end:
                    endReceived = true
                    guard let h = head, let collected = body else { return }
                    defer { withExtendedLifetime(collected) {} }
                    let ex = try Exchange(head:h,data:Data())
                    let isModel = h.method == .POST && (GatewayOperation(rawValue:ex.path) != nil || ex.path == "/v1/videos")
                    let data = try RequestBody.decode(collected,coding:isModel ? h.headers.first(name:"content-encoding") : nil)
                    try await app.handle(Exchange(head:h,data:data),to:writer)
                }
            } catch is StreamInterrupted { return }
              catch is CancellationError { return }
              catch {
                app.failCurrentTrial()
                let reply: WireReply
                if let failure = error as? BodyFailure { reply = failure.reply }
                else if case GatewayError.unauthorized = error { reply = .init(.unauthorized,["error":"Invalid API key"]) }
                else {
                    let status: HTTPResponseStatus, message: String
                    if case WireFailure.status(let s,let m) = error { status = s; message = m }
                    else if let e = error as? GatewayError {
                        switch e { case .unauthorized: status = .unauthorized; case .unsupported: status = .forbidden; case .unavailable,.locked,.busy,.unconfigured,.corrupt: status = .serviceUnavailable; case .conflict: status = .conflict; default: status = .badRequest }
                        message = e.rawValue
                    } else if error is DecodingError || error is CocoaError { status = .badRequest; message = "The request could not be decoded." }
                    else { status = .badGateway; message = "The upstream did not return a usable response." }
                    reply = .init(status,["error":["message":.string(message)]])
                }
                try await writer.send(reply,close:!endReceived)
                if !endReceived { return }
            }
            if endReceived {
                if head?.isKeepAlive != true { return }
                head = nil; body = nil; writer = Writer(raw)
            }
        }
    }

}
private actor Connections {
    var count = 0
    func take() -> Bool { guard count < 128 else { return false }; count += 1; return true }
    func release() { count -= 1 }
}
