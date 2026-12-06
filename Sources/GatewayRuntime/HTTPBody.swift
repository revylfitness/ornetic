import Foundation
import Darwin
import CGatewayCodec
import GatewayCore
import NIOCore
import NIOHTTP1
import ProfileKit

enum BodyFailure: Error {
    case declaredSize, wireSize, decodedSize, invalidEncoding
    var reply: WireReply {
        switch self {
        case .declaredSize: WireReply(.payloadTooLarge, ["error":"http: request body too large"])
        case .wireSize, .decodedSize: WireReply(.payloadTooLarge, ["error":["type":"invalid_request_error","message":"Invalid request: http: request body too large"]])
        case .invalidEncoding: WireReply(.badRequest, ["error":["type":"invalid_request_error","message":"Invalid request: invalid content encoding"]])
        }
    }
}

// Small requests stay in memory. Only authenticated requests can get here, and at
// most two large uploads/decodes per worker may hold files or enter the JSON parser.
final class BodyAdmission {
    private static let slots = DispatchSemaphore(value:2)
    private var large = false
    func acquireLarge() throws {
        guard !large else { return }
        guard Self.slots.wait(timeout:.now()) == .success else { throw GatewayError.busy }
        large = true
    }
    deinit { if large { Self.slots.signal() } }
}

final class BodyBuffer {
    private var small = Data()
    private var file: UnsafeMutablePointer<FILE>?
    private(set) var count = 0
    let limit: Int, admission: BodyAdmission
    init(limit: Int, admission: BodyAdmission) { self.limit = limit; self.admission = admission }
    deinit { if let file { fclose(file) } }

    func append(_ bytes: UnsafeRawBufferPointer, overflow: BodyFailure) throws {
        guard !bytes.isEmpty else { return }
        let (next, over) = count.addingReportingOverflow(bytes.count)
        guard !over, limit == 0 || next <= limit else { throw overflow }
        if file == nil && next > 1 << 20 {
            try admission.acquireLarge()
            // tmpfile unlinks the file before returning. Never create a named prompt archive.
            guard let f = tmpfile() else { throw GatewayError.unavailable }
            file = f
            var info = stat()
            guard fstat(fileno(f), &info) == 0, info.st_nlink == 0, info.st_mode & 0o077 == 0,
                  fcntl(fileno(f), F_SETFD, FD_CLOEXEC) == 0 else { throw GatewayError.unavailable }
            try small.withUnsafeBytes { if !$0.isEmpty && fwrite($0.baseAddress, 1, $0.count, f) != $0.count { throw GatewayError.unavailable } }
            small = Data()
        }
        if let file {
            guard fwrite(bytes.baseAddress, 1, bytes.count, file) == bytes.count else { throw GatewayError.unavailable }
        } else { small.append(contentsOf:bytes) }
        count = next
    }
    func data() throws -> Data {
        guard let file else { return small }
        guard fflush(file) == 0, let p = mmap(nil, count, PROT_READ, MAP_PRIVATE, fileno(file), 0), p != MAP_FAILED else { throw GatewayError.unavailable }
        return Data(bytesNoCopy:p,count:count,deallocator:.unmap)
    }
}

enum BodyCoding: String { case gzip, zstd }

/// One state per frame sequence (or downstream stream). Output is bounded before
/// appending each chunk, including intermediate layers of a stacked encoding.
final class BodyCodec {
    private let handle: OpaquePointer
    init(_ coding: BodyCoding, encode: Bool) throws {
        guard let p = gw_codec_create(coding == .gzip ? GW_GZIP : GW_ZSTD, encode ? 1 : 0) else { throw GatewayError.unavailable }
        handle = p
    }
    deinit { gw_codec_free(handle) }
    func pump(_ bytes: UnsafeRawBufferPointer, action: GWAction, emit: (UnsafeRawBufferPointer) throws -> Void) throws {
        var offset = 0
        try withUnsafeTemporaryAllocation(of:UInt8.self, capacity:32 << 10) { output in
            while true {
                try Task.checkCancellation()
                var used = min(bytes.count-offset, 1 << 30), written = output.count
                let rc = gw_codec_step(handle,action,bytes.baseAddress?.advanced(by:offset).assumingMemoryBound(to:UInt8.self),&used,output.baseAddress,&written)
                guard rc >= 0 else { throw BodyFailure.invalidEncoding }
                try emit(.init(start:output.baseAddress,count:written))
                offset += used
                if rc == 1 && offset == bytes.count { return }
                guard used > 0 || written > 0 else { throw BodyFailure.invalidEncoding }
            }
        }
    }
    func encode(_ bytes: UnsafeRawBufferPointer, finish: Bool) throws -> Data {
        var data = Data()
        try pump(bytes,action:finish ? GW_END : GW_FLUSH) { data.append(contentsOf:$0) }
        return data
    }
}

enum RequestBody {
    static func decode(_ body: BodyBuffer, coding: String?) throws -> Data {
        let raw = try body.data()
        var data = raw
        guard let coding else { return data }
        do {
            for name in coding.lowercased().split(separator:",").reversed() {
                let format: BodyCoding
                switch name.trimmingCharacters(in:.whitespaces) {
                case "gzip","x-gzip": format = .gzip
                case "zstd": format = .zstd
                case "","identity": continue
                default: throw BodyFailure.invalidEncoding
                }
                let decoded = BodyBuffer(limit:body.limit,admission:body.admission)
                let codec = try BodyCodec(format,encode:false)
                try data.withUnsafeBytes { bytes in
                    try codec.pump(bytes,action:GW_CONTINUE) { try decoded.append($0,overflow:.decodedSize) }
                }
                data = try decoded.data()
            }
        } catch BodyFailure.invalidEncoding {
            // v8 tolerates a stale Content-Encoding on an already-decoded JSON body.
            guard (try? JSONSerialization.jsonObject(with:raw,options:.fragmentsAllowed)) != nil else { throw BodyFailure.invalidEncoding }
            return raw
        }
        return data
    }
}
