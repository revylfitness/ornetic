import Foundation
import NIOCore
import NIOHTTP1
import AsyncHTTPClient
import GatewayCore

public struct ProviderTransport: Sendable {
    public let client: HTTPClient
    public let fixture: URL?
    public init(fixture: URL? = nil) throws {
        if let f = fixture { guard f.scheme == "http", f.host == "127.0.0.1", f.port != nil, f.port != 8317, f.user == nil, f.password == nil, f.query == nil, f.fragment == nil else { throw GatewayError.invalid } }
        self.fixture = fixture
        var c = HTTPClient.Configuration()
        c.redirectConfiguration = .disallow; c.timeout.connect = .seconds(5); c.timeout.read = .seconds(90)
        c.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = 12
        client = HTTPClient(eventLoopGroupProvider:.singleton, configuration:c)
    }
    public func send(url: String, method: String, headers: [String:String], payload: Data?, deadline:Int64? = nil) async throws -> HTTPClientResponse {
        guard let actual = URL(string:url), actual.scheme == "https", actual.host != nil else { throw GatewayError.invalid }
        let target = fixture.map { $0.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn:"/")) + "/" + (actual.host ?? "") + actual.path + (actual.query.map { "?" + $0 } ?? "") } ?? url
        var req = HTTPClientRequest(url:target); req.method = HTTPMethod(rawValue:method)
        for (k,v) in headers { req.headers.add(name:k,value:v) }
        if let payload { req.body = .bytes(ByteBuffer(bytes:payload)) }
        return try await client.execute(req, timeout: .seconds(deadline ?? (method == "GET" ? 14 : 180)))
    }
}
