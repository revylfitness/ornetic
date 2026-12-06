import Foundation
import ProfileKit

public struct GatewayHTTPSettings: Codable, Equatable, Sendable {
    public let maxBodyBytes: Int, compressionEnabled: Bool, compressionMinBytes: Int
    public var effectiveThreshold: Int { compressionMinBytes == 0 ? 1024 : compressionMinBytes }
    // Existing native vaults keep their original behavior. Import/PUT uses v8 defaults.
    public static let native = Self(maxBodyBytes: 16 << 20, compressionEnabled: false, compressionMinBytes: 1024)
    private init(maxBodyBytes: Int, compressionEnabled: Bool, compressionMinBytes: Int) {
        self.maxBodyBytes = maxBodyBytes; self.compressionEnabled = compressionEnabled; self.compressionMinBytes = compressionMinBytes
    }
    init(server: [String:JSONValue]) throws {
        func bytes(_ v: JSONValue?, fallback: Int) throws -> Int {
            guard let v else { return fallback }
            guard case .int(let n) = v, let count = Int(exactly:n), count >= 0 else { throw GatewayError.unsupported }
            return count
        }
        let block = server["response-compression"]
        guard block == nil || (block?.objectValue.map { Set($0.keys).isSubset(of:["enabled","min-bytes"]) } == true),
              block?["enabled"] == nil || block?["enabled"]?.boolValue != nil else { throw GatewayError.unsupported }
        maxBodyBytes = try bytes(server["max-request-body-bytes"],fallback:0)
        compressionEnabled = block?["enabled"]?.boolValue ?? true
        compressionMinBytes = try bytes(block?["min-bytes"],fallback:1024)
    }
    var fields: [String:JSONValue] { [
        "max-request-body-bytes":.int(Int64(maxBodyBytes)),
        "response-compression":["enabled":.bool(compressionEnabled),"min-bytes":.int(Int64(compressionMinBytes))]
    ] }
}
