import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import GatewayCore

/// Short-lived loopback HTTP listener that captures a single OAuth browser redirect
/// and shuts down automatically after handling it or timing out.
public final class OAuthCallbackListener: @unchecked Sendable {
    private let group: MultiThreadedEventLoopGroup
    private var channels: [Channel] = []
    private let lock = NSLock()
    private var closed = false
    private var timeoutTask: Task<Void, Never>?
    public let boundPort: Int

    public init(
        challenge: OAuthChallenge,
        onCallback: @escaping @Sendable (String) -> Void
    ) throws {
        guard let comps = URLComponents(string: challenge.redirect),
              let port = comps.port else { throw GatewayError.invalid }
        let expectedPath = comps.path
        let baseRedirect = challenge.redirect

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group

        let once = OnceCallback(onCallback)
        let deliverOnce: @Sendable (String) -> Bool = { fullURL in
            once.deliver(fullURL)
        }

        let makeBootstrap = {
            ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 16)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    channel.pipeline.configureHTTPServerPipeline().flatMap {
                        channel.pipeline.addHandler(CallbackHandler(
                            challenge: challenge,
                            expectedPath: expectedPath,
                            baseRedirect: baseRedirect,
                            deliver: deliverOnce
                        ))
                    }
                }
        }

        do {
            let v4 = try makeBootstrap().bind(host: "127.0.0.1", port: port).wait()
            let actualPort = v4.localAddress?.port ?? port
            var bound: [Channel] = [v4]
            if let v6 = try? makeBootstrap().bind(host: "::1", port: actualPort).wait() {
                bound.append(v6)
            }
            self.channels = bound
            self.boundPort = actualPort
        } catch {
            try? group.syncShutdownGracefully()
            throw error
        }

        let remaining = max(1, challenge.deadline.timeIntervalSinceNow)
        self.timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            self?.stop()
        }
    }

    public func stop() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let active = channels
        channels = []
        let timer = timeoutTask
        timeoutTask = nil
        lock.unlock()

        timer?.cancel()
        for ch in active {
            _ = ch.close()
        }
        group.shutdownGracefully { _ in }
    }

    deinit {
        stop()
    }
}

private final class CallbackHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let challenge: OAuthChallenge
    private let expectedPath: String
    private let baseRedirect: String
    private let deliver: @Sendable (String) -> Bool
    private var head: HTTPRequestHead?

    init(
        challenge: OAuthChallenge,
        expectedPath: String,
        baseRedirect: String,
        deliver: @escaping @Sendable (String) -> Bool
    ) {
        self.challenge = challenge
        self.expectedPath = expectedPath
        self.baseRedirect = baseRedirect
        self.deliver = deliver
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let req):
            head = req
        case .body:
            break
        case .end:
            guard let req = head else { return }
            head = nil
            handle(req, context: context)
        }
    }

    private func handle(_ req: HTTPRequestHead, context: ChannelHandlerContext) {
        guard req.method == .GET,
              let comps = URLComponents(string: req.uri),
              comps.path == expectedPath else {
            respond(context: context, status: .notFound, title: "Not Found", body: "This callback path is not active.")
            return
        }

        let query = comps.percentEncodedQuery
        let fullURL = query.map { "\(baseRedirect)?\($0)" } ?? baseRedirect

        if let err = comps.queryItems?.first(where: { $0.name == "error" })?.value {
            let desc = comps.queryItems?.first(where: { $0.name == "error_description" })?.value
            let msg = [err, desc].compactMap { $0 }.joined(separator: ": ")
            respond(context: context, status: .badRequest, title: "Sign-in cancelled", body: msg.isEmpty ? "The provider declined sign-in." : msg)
            return
        }

        do {
            _ = try challenge.code(in: fullURL)
            _ = deliver(fullURL)
            respond(
                context: context,
                status: .ok,
                title: "Sign-in complete",
                body: "Ornetic received your authorization. You can close this tab and return to Ornetic."
            )
        } catch {
            respond(
                context: context,
                status: .badRequest,
                title: "Invalid sign-in callback",
                body: "This sign-in link has expired or did not match the pending request."
            )
        }
    }

    private func respond(context: ChannelHandlerContext, status: HTTPResponseStatus, title: String, body: String) {
        let escapedTitle = escapeHTML(title)
        let escapedBody = escapeHTML(body)
        let html = """
        <!doctype html>
        <html><head><meta charset="utf-8"><title>Ornetic — \(escapedTitle)</title>
        <style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;max-width:460px;margin:72px auto;padding:0 24px;color:#1d1d1f;background:#fafafa}@media(prefers-color-scheme:dark){body{color:#f5f5f7;background:#1c1c1e}}h1{font-size:20px;margin-bottom:8px}p{font-size:14px;line-height:1.5;color:#6e6e73}</style>
        </head><body><h1>\(escapedTitle)</h1><p>\(escapedBody)</p></body></html>
        """
        let bytes = Data(html.utf8)
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/html; charset=utf-8")
        headers.add(name: "Content-Length", value: "\(bytes.count)")
        headers.add(name: "Cache-Control", value: "no-store")
        headers.add(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        var buffer = context.channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            channel.close(promise: nil)
        }
    }

    private func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private final class OnceCallback: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered = false
    private let handler: @Sendable (String) -> Void

    init(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }

    func deliver(_ value: String) -> Bool {
        lock.lock()
        guard !delivered else { lock.unlock(); return false }
        delivered = true
        lock.unlock()
        handler(value)
        return true
    }
}
