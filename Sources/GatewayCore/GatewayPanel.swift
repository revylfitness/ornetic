import Foundation
import CryptoKit

/// Only the published, pinned asset may run JavaScript on the management origin.
public enum GatewayPanel {
    public static let repository = "https://github.com/router-for-me/Cli-Proxy-API-Management-Center"
    public static let digest = "d072c8de222dae4e3d4d0469d91e432e51574ee292e6e128df23f196d39da94a"
    static let source = "cpa-core/static/management.html"
    public static func matches(_ data: Data) -> Bool {
        SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() == digest
    }
    static func knownRepository(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in:.whitespacesAndNewlines), !v.isEmpty else { return true }
        return v.lowercased() == repository.lowercased()
    }
    private static func asset(_ vault: GatewayVault) -> URL { vault.root.appendingPathComponent("panel-" + digest + ".html") }
    static func save(_ data: Data, in vault: GatewayVault) throws {
        guard matches(data) else { throw GatewayError.unsupported }
        if let existing = try? read(in:vault), existing == data { return }
        try GatewayDisk.write(data,to:asset(vault))
    }
    public static func read(in vault: GatewayVault) throws -> Data {
        let data = try GatewayDisk.read(asset(vault),max:8 << 20)
        guard matches(data) else { throw GatewayError.corrupt }
        return data
    }
}
