import Foundation
import GatewayCore

@objc public protocol GatewayServiceIPC {
    func perform(_ request: Data, withReply reply: @escaping (Data) -> Void)
}
public enum GatewayIdentity {
    public static let mach = "dev.local.profiledeck.gateway.control"
    public static let plist = "dev.local.profiledeck.gateway.plist"
    public static let worker = "dev.local.profiledeck.gateway.worker"
    public static let supervisor = "dev.local.profiledeck.gateway.supervisor"
}
