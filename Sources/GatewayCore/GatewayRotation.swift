import Foundation
import CryptoKit

public struct PortableRotation:Codable,Sendable {
    public var oldReference:String, grant:GatewayGrant
    public static func index(client:String,token:String)->String {SHA256.hash(data:Data((client+"\0"+token).utf8)).map{String(format:"%02x",$0)}.joined()}
}

/// The claim and the provider reply are separately durable. Only a recorded reply can be published after a crash.
public struct GrantRotation: Codable, Equatable, Sendable {
    public let claim: UUID, account: String, generation: Int
    public var received: GatewayGrant?
}
public struct GatewayRotation: Sendable {
    public let vault: GatewayVault
    public init(_ vault:GatewayVault) {self.vault=vault}
    public func claim(_ account:String, expected:Int) throws -> GrantRotation {
        let id=UUID()
        let img=try vault.change { s in
            guard s.accounts.contains(where:{$0.id==account && $0.enabled}),
                  var old=s.grants[account],old.kind == .oauth,old.generation==expected,!old.pending,
                  let refresh=old.refreshToken,!refresh.isEmpty,
                  !s.grants.contains(where:{$0.key != account && $0.value.refreshToken==refresh}),
                  s.rotations?[account] == nil else {throw GatewayError.conflict}
            let fingerprint=try vault.fingerprint(Data(("refresh\0"+(old.oauthClientID ?? "")+"\0"+refresh).utf8))
            if s.spentGrants == nil {s.spentGrants=[]}
            guard s.spentGrants?.insert(fingerprint).inserted == true else {throw GatewayError.blocked}
            old.pending=true;s.grants[account]=old
            if s.rotations == nil {s.rotations=[:]}
            s.rotations?[account] = .init(claim:id,account:account,generation:expected,received:nil)
        }
        guard let row=img.rotations?[account] else {throw GatewayError.corrupt};return row
    }
    public func receive(_ claim:GrantRotation, grant:GatewayGrant) throws {
        try vault.change { s in
            guard var entry=s.rotations?[claim.account],entry.claim == claim.claim,entry.received == nil,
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
                let row=PortableRotation(oldReference:PortableRotation.index(client:client,token:refresh),grant:next)
                if s.grantHistory==nil {s.grantHistory=[:]}
                s.grantHistory?[account,default:[]].append(row)
            }
            s.grants[account]=next;s.rotations?[account]=nil
        };guard let result=img.grants[account] else {throw GatewayError.corrupt};return result
    }
    public func verifiedGrant(_ account:String) throws -> GatewayGrant {
        let s=try vault.read()
        guard let grant=s.grants[account] else {throw GatewayError.invalid}
        return grant.pending ? try recover(account) : grant
    }
}
