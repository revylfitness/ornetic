import Foundation
import AsyncHTTPClient
import GatewayCore
import ProfileKit

/// Delimit individual SSE messages even when a network chunk splits a field,
/// a CRLF pair, or a UTF-8 scalar. A terminal event need not be followed by EOF.
enum ResponseEventReader {
    static func read(_ response:HTTPClientResponse, limit:Int,
                     visit:(JSONValue) async throws -> Bool) async throws {
        guard response.headers.first(name:"content-type")?.lowercased().hasPrefix("text/event-stream") == true else { throw GatewayError.unavailable }
        var line=Data(), data=Data(), event=Data()
        for try await bytes in response.body {
            try Task.checkCancellation()
            var rest=bytes.readableBytesView[...]
            while !rest.isEmpty {
                let lf=rest.firstIndex(of:10), end=lf ?? rest.endIndex
                let head=rest[..<end]
                guard head.count <= limit-line.count-data.count-event.count else { throw GatewayError.unavailable }
                line.append(contentsOf:head)
                guard let lf else { break }
                rest=rest[rest.index(after:lf)...]
                if line.last==13 { line.removeLast() }
                if line.isEmpty {
                    if !data.isEmpty {
                        let item=try JSONValue.parse(data)
                        guard let type=item["type"]?.stringValue, event.isEmpty || event.elementsEqual(type.utf8) else { throw GatewayError.invalid }
                        if try await visit(item) { return }
                    }
                    data.removeAll(keepingCapacity:false); event.removeAll(keepingCapacity:false)
                } else if line.starts(with:"data:".utf8) {
                    var payload=line.dropFirst(5); if payload.first==32 { payload=payload.dropFirst() }
                    if !data.isEmpty { data.append(10) }; data.append(contentsOf:payload)
                } else if line.starts(with:"event:".utf8) {
                    var name=line.dropFirst(6); if name.first==32 { name=name.dropFirst() }
                    guard name.count<=256 else { throw GatewayError.invalid }; event=Data(name)
                }
                line.removeAll(keepingCapacity:false)
            }
        }
        throw GatewayError.unavailable
    }
}
