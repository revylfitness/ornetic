import Foundation
import CryptoKit

public struct PortableRotation:Codable,Sendable {
    public var oldReference:String, grant:GatewayGrant
    public static func index(client:String,token:String)->String {SHA256.hash(data:Data((client+"\0"+token).utf8)).map{String(format:"%02x",$0)}.joined()}
}

/// The claim and the provider reply are separately durable. Only a recorded reply can be published after a crash.
public struct GrantRotation: Codable, Equatable, Sendable {
    public let claim: UUID, account: String, generation: Int
    public var previousAttempts: Int?
    public var startedAt: Date?
    public var received: GatewayGrant?
}
public struct GatewayRotation: Sendable {
    public let vault: GatewayVault
    public init(_ vault:GatewayVault) {self.vault=vault}
    private func marker(client: String, token: String) throws -> String {
        try vault.fingerprint(Data(("refresh\0" + client + "\0" + token).utf8))
    }

    public func claim(_ account:String, expected:Int, matching observed: GatewayGrant? = nil, now: Date = Date()) throws -> GrantRotation {
        let id=UUID()
        let img=try vault.change { s in
            guard let owner = s.accounts.first(where:{$0.id==account && $0.enabled}),
                  var old=s.grants[account],old.kind == .oauth,old.generation==expected,!old.pending,
                  observed == nil || old == observed,
                  let refresh=old.refreshToken,!refresh.isEmpty,
                  !s.grants.contains(where:{$0.key != account && $0.value.refreshToken==refresh}),
                  s.rotations?[account] == nil else {throw GatewayError.conflict}
            guard s.canRefresh(owner, now: now) else { throw GatewayError.busy }
            let fingerprint = try marker(client: old.oauthClientID ?? "", token: refresh)
            if s.spentGrants == nil {s.spentGrants=[]}
            guard s.spentGrants?.insert(fingerprint).inserted == true else {throw GatewayError.blocked}
            old.pending=true;s.grants[account]=old
            if s.rotations == nil {s.rotations=[:]}
            s.rotations?[account] = .init(claim:id,account:account,generation:expected,
                                        previousAttempts:s.refreshFailures?[account]?.attempts,startedAt:now,received:nil)
            s.refreshFailures?[account] = nil
        }
        guard let row=img.rotations?[account] else {throw GatewayError.corrupt};return row
    }
    /// Release the claim only for a known unsent request or an explicit rate rejection.
    /// An unknown outcome keeps both the claim and its spent-token marker.
    public func fail(_ claim: GrantRotation, reason: RefreshFailure.Reason, status: Int? = nil,
                     retryAfter: TimeInterval? = nil, now: Date = Date()) throws {
        let image = try vault.change { state in
            let id = claim.account
            guard let row = state.rotations?[id], row.claim == claim.claim, row.received == nil,
                  var old = state.grants[id], old.pending, old.generation == claim.generation,
                  state.refreshFailures?[id] == nil, let refresh = old.refreshToken else { throw GatewayError.conflict }
            let failure = RefreshFailure(reason: reason, status: status, at: now,
                                         attempts: (row.previousAttempts ?? 0) + 1,
                                         retryAfter: retryAfter)
            if failure.retryAt != nil {
                let fingerprint = try marker(client: old.oauthClientID ?? "", token: refresh)
                guard state.spentGrants?.remove(fingerprint) != nil else { throw GatewayError.conflict }
                old.pending = false
                state.grants[id] = old
                state.rotations?[id] = nil
            }
            if state.refreshFailures == nil { state.refreshFailures = [:] }
            state.refreshFailures?[id] = failure
        }
        if image.usage, let failure = image.refreshFailures?[claim.account] {
            var receipt = GatewayReceipt(operation: "oauth.refresh", account: claim.account, model: nil,
                                         status: status ?? 0, outcome: failure.activityLabel, generation: String(claim.generation))
            receipt.instance = image.instance
            try? GatewayRecords(vault).append(receipt)
        }
    }
    public func receive(_ claim:GrantRotation, grant:GatewayGrant) throws {
        try vault.change { s in
            guard var entry=s.rotations?[claim.account],entry.claim == claim.claim,entry.received == nil, s.refreshFailures?[claim.account] == nil,
                  let old=s.grants[claim.account],old.pending,old.generation==entry.generation,grant.kind == .oauth,
                  !grant.token.isEmpty,grant.generation==old.generation+1,!grant.pending,let expiry=grant.expires,expiry>Date() else {throw GatewayError.conflict}
            entry.received=grant;s.rotations?[claim.account]=entry
        }
    }
    @discardableResult public func recover(_ account:String) throws -> GatewayGrant {
        let img=try vault.change { s in
            guard let record=s.rotations?[account],let old=s.grants[account],old.pending,
                  old.generation==record.generation,let next=record.received,next.generation==old.generation+1 else {throw GatewayError.blocked}
            if let refresh=old.refreshToken,let client=old.oauthClientID {
                // A successful reply can explicitly or implicitly retain a reusable token.
                // Only release the marker after the replacement grant is durable.
                if next.refreshToken == refresh && next.oauthClientID == client {
                    let key = try marker(client: client, token: refresh)
                    s.spentGrants?.remove(key)
                }
                let row=PortableRotation(oldReference:PortableRotation.index(client:client,token:refresh),grant:next)
                if s.grantHistory==nil {s.grantHistory=[:]}
                s.grantHistory?[account,default:[]].append(row)
            }
            s.refreshFailures?[account] = nil
            s.grants[account]=next;s.rotations?[account]=nil
        };guard let result=img.grants[account] else {throw GatewayError.corrupt};return result
    }
    public func verifiedGrant(_ account:String) throws -> GatewayGrant {
        let s=try vault.read()
        guard let grant=s.grants[account] else {throw GatewayError.invalid}
        return grant.pending ? try recover(account) : grant
    }
}
