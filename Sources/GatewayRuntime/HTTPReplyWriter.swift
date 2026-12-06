import Foundation
import NIOHTTP1
import NIOCore
import GatewayCore

typealias RawWriter = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>

struct Writer: Sendable {
    let raw: RawWriter
    private let enabled: Bool, headOnly: Bool, threshold: Int, coding: BodyCoding?
    init(_ raw: RawWriter, head: HTTPRequestHead? = nil, settings: GatewayHTTPSettings = .native) {
        self.raw = raw
        enabled = settings.compressionEnabled && head?.headers.first(name:"upgrade")?.lowercased() != "websocket"
        headOnly = head?.method == .HEAD
        var q = [String:Double]()
        for token in (head?.headers["accept-encoding"] ?? []).joined(separator:",").lowercased().split(separator:",") {
            let parts = token.components(separatedBy:";")
            let name = parts[0].trimmingCharacters(in:.whitespaces)
            var quality = 1.0
            for part in parts.dropFirst() {
                let kv = part.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
                if kv.count == 2 && kv[0].trimmingCharacters(in:.whitespaces) == "q" {
                    let n = Double(kv[1].trimmingCharacters(in:.whitespaces)) ?? 0
                    quality = (0...1).contains(n) ? n : 0
                }
            }
            q[name] = quality
        }
        let z = q["zstd"] ?? q["*"] ?? 0, g = q["gzip"] ?? q["*"] ?? 0
        coding = !enabled || headOnly || max(z,g) <= 0 ? nil : (z >= g ? .zstd : .gzip)
        threshold = (q["identity"] ?? q["*"] ?? 1) <= 0 ? 0 : settings.effectiveThreshold
    }

    private func prepare(_ h: inout HTTPHeaders, status: HTTPResponseStatus, type: String, size: Int) -> BodyCoding? {
        if enabled {
            let tokens = h["vary"].joined(separator:",").split(separator:",").map { $0.trimmingCharacters(in:.whitespaces) }
            if !tokens.contains(where:{ $0.lowercased() == "accept-encoding" }) {
                h.replaceOrAdd(name:"vary",value:(tokens+["Accept-Encoding"]).joined(separator:", "))
            }
        }
        let mime = type.components(separatedBy:";")[0].trimmingCharacters(in:.whitespaces).lowercased()
        guard let coding, status.code >= 200, ![204,206,304].contains(status.code),
              h.first(name:"content-encoding") == nil,
              mime.hasPrefix("text/") || mime == "application/json" || (mime.hasPrefix("application/") && mime.hasSuffix("+json")) || ["application/javascript","image/svg+xml"].contains(mime),
              mime == "text/event-stream" || size >= threshold else { return nil }
        h.replaceOrAdd(name:"content-encoding",value:coding.rawValue)
        return coding
    }

    func send(_ reply: WireReply, close: Bool = false) async throws {
        var h = reply.headers, data = reply.body
        h.replaceOrAdd(name:"content-type",value:reply.type)
        h.replaceOrAdd(name:"cache-control",value:"no-store")
        if close { h.replaceOrAdd(name:"connection",value:"close") }
        if let coding = prepare(&h,status:reply.status,type:reply.type,size:data.count) {
            let codec = try BodyCodec(coding,encode:true)
            data = try data.withUnsafeBytes { try codec.encode($0,finish:true) }
        }
        h.replaceOrAdd(name:"content-length",value:String(data.count))
        try await raw.write(.head(.init(version:.http1_1,status:reply.status,headers:h)))
        if !headOnly && !data.isEmpty { try await raw.write(.body(.byteBuffer(.init(bytes:data)))) }
        try await raw.write(.end(nil))
    }

    func beginEvents(status: HTTPResponseStatus) async throws -> BodyCodec? {
        var h: HTTPHeaders = ["content-type":"text/event-stream","cache-control":"no-cache","transfer-encoding":"chunked"]
        let codec = try prepare(&h,status:status,type:"text/event-stream",size:0).map { try BodyCodec($0,encode:true) }
        try await raw.write(.head(.init(version:.http1_1,status:status,headers:h)))
        return codec
    }
    func event(_ chunk: ByteBuffer, codec: BodyCodec?) async throws {
        if let codec {
            let bytes = try chunk.withUnsafeReadableBytes { try codec.encode($0,finish:false) }
            if !bytes.isEmpty { try await raw.write(.body(.byteBuffer(.init(bytes:bytes)))) }
        } else { try await raw.write(.body(.byteBuffer(chunk))) }
    }
    func endEvents(_ codec: BodyCodec?) async throws {
        if let codec {
            let bytes = try codec.encode(.init(start:nil,count:0),finish:true)
            if !bytes.isEmpty { try await raw.write(.body(.byteBuffer(.init(bytes:bytes)))) }
        }
        try await raw.write(.end(nil))
    }
}
