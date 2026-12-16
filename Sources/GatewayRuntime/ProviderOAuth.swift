import Foundation
import CryptoKit
import GatewayCore
import ProfileKit

/// A public-client authorization-code flow with S256 PKCE. The callback listener is optional:
/// users can paste the entire redirect URL when their browser is on another machine.
public struct OAuthChallenge: Sendable {
    public static func defaultClientID(for provider: GatewayProvider) -> String? {
        switch provider {
        case .claude: "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
        case .codex: "app_EMoamEEZ73f0CkXaXp7hrann"
        default: nil
        }
    }

    public static func defaultRedirect(for provider: GatewayProvider) -> String? {
        switch provider {
        case .claude: "http://localhost:54545/callback"
        case .codex: "http://localhost:1455/auth/callback"
        default: nil
        }
    }

    public let provider:GatewayProvider, clientID:String, authorization:URL, state:String, verifier:String, redirect:String, deadline:Date
    public init(provider:GatewayProvider, clientID:String, redirect:String) throws {
        guard [.claude,.codex].contains(provider),!clientID.isEmpty,clientID.utf8.count<=256,
              let cb=URLComponents(string:redirect),cb.scheme=="http",["localhost","127.0.0.1"].contains(cb.host),
              cb.port != nil,cb.port != 8317,cb.user==nil,cb.password==nil,cb.query==nil,cb.fragment==nil,!cb.path.isEmpty else {throw GatewayError.invalid}
        self.provider=provider; self.clientID=clientID;self.redirect=redirect
        func random() -> String { Self.base64(SymmetricKey(size:.bits256).withUnsafeBytes{Data($0)}) }
        state=random();verifier=random();deadline=Date().addingTimeInterval(600)
        var u=URLComponents()
        u.scheme="https";u.host=provider == .claude ? "claude.ai":"auth.openai.com";u.path="/oauth/authorize"
        let scope=provider == .claude ? "user:profile user:inference":"openid profile email offline_access"
        u.queryItems=["response_type":"code","client_id":clientID,"scope":scope,"redirect_uri":redirect,"state":state,"code_challenge":Self.base64(Data(SHA256.hash(data:Data(verifier.utf8)))),"code_challenge_method":"S256"].sorted{$0.key<$1.key}.map{.init(name:$0.key,value:$0.value)}
        guard let url=u.url else {throw GatewayError.invalid};authorization=url
    }
    static func base64(_ data:Data)->String {data.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")}
    public func code(in callback:String,now:Date=Date()) throws -> String {
        guard now<deadline,var u=URLComponents(string:callback),let q=u.queryItems,u.fragment==nil else {throw GatewayError.invalid}
        u.query=nil
        guard u.string==redirect,q.filter({$0.name=="state"}).map(\.value)==[state],!q.contains(where:{$0.name=="error"}),
              q.filter({$0.name=="code"}).count==1,let code=q.first(where:{$0.name=="code"})?.value,!code.isEmpty,code.utf8.count<8192 else {throw GatewayError.unauthorized}
        return code
    }
}
public struct ProviderOAuth: Sendable {
    public let vault:GatewayVault, transport:ProviderTransport
    public init(vault:GatewayVault,transport:ProviderTransport) throws {
        guard vault.isRehearsal == (transport.fixture != nil) else {throw GatewayError.blocked}
        self.vault=vault;self.transport=transport
    }
    private func exchange(_ p:GatewayProvider,fields:[String:String],previous:GatewayGrant?=nil) async throws -> GatewayGrant {
        let claude=p == .claude
        guard claude || p == .codex else {throw GatewayError.unsupported}
        let payload:Data
        if claude {payload=try JSONEncoder().encode(fields)}
        else {
            let allowed=CharacterSet(charactersIn:"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            payload=Data(fields.sorted{$0.key<$1.key}.map{ $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters:allowed) ?? "") }.joined(separator:"&").utf8)
        }
        let r=try await transport.send(url:claude ? "https://platform.claude.com/v1/oauth/token":"https://auth.openai.com/oauth/token",
                                        method:"POST",headers:["content-type":claude ? "application/json":"application/x-www-form-urlencoded","accept":"application/json"],payload:payload,deadline:18)
        guard r.status.code == 200 else {throw GatewayError.unavailable}
        let body=try await r.body.collect(upTo:128 << 10)
        struct Token:Decodable {let access_token:String,refresh_token:String?,expires_in:Int,id_token:String?,token_type:String?}
        let t=try JSONDecoder().decode(Token.self,from:Data(body.readableBytesView))
        guard !t.access_token.isEmpty,t.expires_in>0,t.expires_in<366*86400,t.token_type?.lowercased() ?? "bearer" == "bearer" else {throw GatewayError.invalid}
        var g=GatewayGrant(.oauth,token:t.access_token,refreshToken:t.refresh_token ?? previous?.refreshToken,expires:Date().addingTimeInterval(Double(t.expires_in)))
        g.generation=(previous?.generation ?? -1)+1;g.oauthClientID=fields["client_id"];g.idToken=t.id_token ?? previous?.idToken
        return g
    }
    public func complete(_ c:OAuthChallenge,callback:String) async throws -> GatewayGrant {
        let code=try c.code(in:callback);var f=["client_id":c.clientID,"grant_type":"authorization_code","code":code,"redirect_uri":c.redirect,"code_verifier":c.verifier]
        if c.provider == .claude {f["state"]=c.state}
        return try await exchange(c.provider,fields:f)
    }
    public func renew(_ account:String) async throws -> GatewayGrant {
        let rotation=GatewayRotation(vault),s=try vault.read()
        guard let a=s.accounts.first(where:{$0.id==account && $0.enabled}),let old=s.grants[account],
              [.claude,.codex].contains(a.provider) else {throw GatewayError.unsupported}
        if old.pending {return try rotation.recover(account)}
        guard let refresh=old.refreshToken,!refresh.isEmpty,let client=old.oauthClientID,!client.isEmpty else {throw GatewayError.unsupported}
        let claim=try rotation.claim(account,expected:old.generation)
        var fields=["client_id":client,"grant_type":"refresh_token","refresh_token":refresh]
        if a.provider == .codex {fields["scope"]="openid profile email"}
        // After the claim, a lost response is ambiguous. Never submit this grant again on a timeout or a 401.
        let next=try await exchange(a.provider,fields:fields,previous:old)
        try rotation.receive(claim,grant:next);return try rotation.recover(account)
    }

    public struct IDTokenProfile: Equatable, Sendable {
        public var email: String?
        public var workspace: String?
        public var plan: String?
        public init(email: String? = nil, workspace: String? = nil, plan: String? = nil) {
            self.email = email
            self.workspace = workspace
            self.plan = plan
        }
    }

    public static func decodeTokenExpiry(_ token: String?) -> Date? {
        guard let token else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONValue.parse(data).objectValue else { return nil }
        switch json["exp"] {
        case .int(let epoch) where epoch > 0: return Date(timeIntervalSince1970: TimeInterval(epoch))
        case .double(let epoch) where epoch.isFinite && epoch > 0: return Date(timeIntervalSince1970: epoch)
        default: return nil
        }
    }

    public static func decodeIDToken(_ idToken: String?) -> IDTokenProfile {
        guard let idToken else { return IDTokenProfile() }
        let parts = idToken.split(separator: ".")
        guard parts.count >= 2 else { return IDTokenProfile() }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONValue.parse(data),
              json.objectValue != nil else { return IDTokenProfile() }
        let auth = json["https://api.openai.com/auth"]
        return IDTokenProfile(
            email: json["email"]?.stringValue,
            workspace: auth?["chatgpt_account_id"]?.stringValue ?? json["chatgpt_account_id"]?.stringValue,
            plan: auth?["chatgpt_plan_type"]?.stringValue ?? json["chatgpt_plan_type"]?.stringValue
        )
    }
}
