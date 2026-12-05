import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import GatewayCore
import ProfileKit

public enum GatewayServer {
    public static func run(vault: GatewayVault, port: Int, transport: ProviderTransport, generation: String = UUID().uuidString, ready: @escaping @Sendable (GatewayReadiness) throws -> Void) async throws {
        guard (0...65535).contains(port), vault.isRehearsal == (transport.fixture != nil),
              !vault.isRehearsal || port == 0 || (1024...65535).contains(port) && port != 8317 else { throw GatewayError.invalid }
        let img = try vault.read()
        let lock = try GatewayFileLock(vault.root.appendingPathComponent("worker.lock"),wait:false); defer { withExtendedLifetime(lock) {} }
        _ = try GatewayHandoff(vault).mode(generation:generation)
        let app = GatewayApplication(vault:vault,transport:transport,generation:generation)
        typealias Child = NIOAsyncChannel<HTTPServerRequestPart,HTTPServerResponsePart>
        let listener: NIOAsyncChannel<Child,Never> = try await ServerBootstrap(group:MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.backlog,value:64)
            .serverChannelOption(.socketOption(.so_reuseaddr),value:1)
            .childChannelOption(.socketOption(.tcp_nodelay),value:1)
            .bind(host:"127.0.0.1",port:port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    return try Child(wrappingChannelSynchronously:channel)
                }
            }
        guard let bound = listener.channel.localAddress?.port else { throw GatewayError.unavailable }
        do { try ready(.init(generation:app.generation,instance:img.instance,port:bound,pid:getpid())) }
        catch { try? await listener.channel.close(); throw error }
        let limit = Connections()
        try await listener.executeThenClose { inbound in
            try await withThrowingDiscardingTaskGroup { group in
                for try await c in inbound {
                    guard await limit.take() else { try? await c.channel.close(); continue }
                    group.addTask {
                        let task = Task {
                            try await c.executeThenClose { input, writer in
                                var head: HTTPRequestHead?, body = Data()
                                for try await part in input {
                                    switch part {
                                    case .head(let h): head = h; body.removeAll(keepingCapacity:false)
                                    case .body(let b):
                                        guard body.count + b.readableBytes <= 16 << 20 else { try await app.write(.init(.payloadTooLarge,["error":"Request is too large."]),to:writer); return }
                                        body.append(contentsOf:b.readableBytesView)
                                    case .end:
                                        guard let h = head else { return }
                                        do { try await app.handle(try Exchange(head:h,data:body),to:writer) }
                                        catch is StreamInterrupted { return }
                                        catch is CancellationError { return }
                                        catch {
                                            let status: HTTPResponseStatus, message: String
                                            if case WireFailure.status(let s,let m) = error { status = s; message = m }
                                            else if let e = error as? GatewayError {
                                                switch e { case .unauthorized: status = .unauthorized; case .unsupported: status = .forbidden; case .unavailable,.locked,.busy,.unconfigured,.corrupt: status = .serviceUnavailable; case .conflict: status = .conflict; default: status = .badRequest }
                                                message = e.rawValue
                                            } else if error is DecodingError || error is CocoaError { status = .badRequest; message = "The request could not be decoded." }
                                            else { status = .badGateway; message = "The upstream did not return a usable response." }
                                            try await app.write(.init(status,["error":["message":.string(message)]]),to:writer)
                                        }
                                        head = nil; body = Data()
                                        if !h.isKeepAlive { return }
                                    }
                                }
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
}
private actor Connections {
    var count = 0
    func take() -> Bool { guard count < 128 else { return false }; count += 1; return true }
    func release() { count -= 1 }
}
