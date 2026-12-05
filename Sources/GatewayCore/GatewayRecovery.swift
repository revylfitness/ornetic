import Foundation

public enum GatewaySocketOwner: Equatable, Sendable { case original, candidate, vacant, foreign, unknown }
/// The adapter must prove physical identity for each action. A process ID or a successful TCP connection alone is insufficient.
public protocol GatewayRecoveryAdapter:Sendable {
    func owner() async throws -> GatewaySocketOwner
    func fenceCandidate(_ journal:GatewayHandoff.Journal) async throws
    func reconcileData(_ journal:GatewayHandoff.Journal) async throws
    func restoreOriginalPolicy(_ journal:GatewayHandoff.Journal) async throws
    func startOriginal(_ journal:GatewayHandoff.Journal) async throws
    func verifyOriginal(_ journal:GatewayHandoff.Journal) async throws -> Bool
    func resumeCommitted(_ journal:GatewayHandoff.Journal) async throws
}
public enum RecoveryResult:String,Sendable {case noTransaction,restored,committed,needsAttention}
public struct GatewayRecovery:Sendable {
    public let vault:GatewayVault
    public init(_ vault:GatewayVault){self.vault=vault}
    /// Called by startup, explicit Restore and the independent rescue executable. All share a physical recovery lock.
    public func run(_ adapter:any GatewayRecoveryAdapter,explicit:Bool=false) async throws -> RecoveryResult {
        let hold=try GatewayFileLock(vault.root.appendingPathComponent("rescue.lock"),wait:false);defer{withExtendedLifetime(hold){}}
        let journal=GatewayHandoff(vault);guard var j=try journal.existing() else {return .noTransaction}
        if j.phase == .restored {return try await adapter.verifyOriginal(j) ? .restored:.needsAttention}
        if j.phase == .committed && !explicit {
            switch try await adapter.owner() {
            case .vacant,.candidate:try await adapter.resumeCommitted(j);return .committed
            case .foreign,.unknown,.original:return .needsAttention
            }
        }
        if j.phase != .restoring {try journal.advance(j.id,to:.restoring);j=try journal.read()}
        // Fencing is idempotent and includes checking for an unbound but still refreshing child.
        try await adapter.fenceCandidate(j)
        switch try await adapter.owner() {
        case .candidate,.foreign,.unknown:return .needsAttention
        case .original:
            // Easy may still be serving if the controller died before its quit took effect. Never edit its grants in this case.
            try await adapter.restoreOriginalPolicy(j)
        case .vacant:
            try await adapter.reconcileData(j);try await adapter.restoreOriginalPolicy(j)
            guard try await adapter.owner() == .vacant else {return .needsAttention}
            if j.mutationStarted {try await adapter.startOriginal(j)}
        }
        guard try await adapter.verifyOriginal(j) else {return .needsAttention}
        try journal.advance(j.id,to:.restored);return .restored
    }
}
