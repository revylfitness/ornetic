import Foundation
import CryptoKit
import CVaporBcrypt

public enum GatewayError: String, Error, LocalizedError, Sendable {
    case invalid = "The gateway configuration is invalid."
    case unauthorized = "The key does not authorize this operation."
    case locked = "Unlock the gateway’s private store to continue."
    case conflict = "The saved configuration changed. Review it again."
    case unconfigured = "Set up the Local API first."
    case unavailable = "No eligible account is available for this model."
    case unsupported = "This operation is unavailable for this account."
    case corrupt = "The saved gateway data could not be verified."
    case busy = "Another service or transaction owns this resource."
    case blocked = "The migration has not passed its required checks."
    public var errorDescription: String? { rawValue }
}

public enum GatewayProvider: String, Codable, CaseIterable, Sendable {
    case claude, codex, openai, gemini, xai, antigravity
    public var title: String { switch self { case .claude: "Claude"; case .codex: "Codex"; case .openai: "OpenAI"; case .gemini: "Gemini"; case .xai: "xAI"; case .antigravity: "Antigravity" } }
}
public enum GrantKind: String, Codable, Sendable { case apiKey, oauth }
public struct GatewayGrant: Codable, Equatable, Sendable {
    public var kind: GrantKind
    public var token: String
    public var refreshToken: String?
    public var oauthClientID: String?
    public var idToken: String?
    public var refreshAt: Date?
    public var expires: Date?
    public var generation: Int = 0
    public var pending: Bool = false
    public init(_ kind: GrantKind, token: String, refreshToken: String? = nil, expires: Date? = nil) {
        self.kind = kind; self.token = token; self.refreshToken = refreshToken; self.expires = expires
    }
}
public struct GatewayAccount: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var index: String
    public var name: String
    public var provider: GatewayProvider
    public var enabled = true
    public var models: [String]?
    public var email: String?
    public var workspace: String?
    public var plan: String?
    public var project: String?
    public var weight = 1
    public var tier = 0
    public var disableCooling: Bool?
    public var websockets: Bool? // Only an explicit per-account opt-in selects an upstream WebSocket.
    public init(id: String, index: String, name: String, provider: GatewayProvider, models: [String]?) {
        self.id = id; self.index = index; self.name = name; self.provider = provider; self.models = models
    }
}
public enum RoutingPolicy: String, Codable, CaseIterable, Sendable { case roundRobin, firstAvailable, weighted, leastUsed }
public struct GatewayAlias: Codable, Equatable, Sendable {
    public var model: String
    public var effort: String?
    public init(_ model: String, effort: String? = nil) { self.model = model; self.effort = effort }
}
public struct GatewayClient: Identifiable, Codable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var name: String
    public var consumers: [String]
    public var pinnedAccount: String?
    public var enabled = true
    public var verifier: KeyVerifier
    public init(name: String, consumers: [String], key: String, pinnedAccount: String? = nil) {
        self.name = name; self.consumers = consumers; self.verifier = .init(key); self.pinnedAccount = pinnedAccount
    }
}
public struct KeyVerifier: Codable, Equatable, Sendable {
    private var salt: Data?
    private var digest: Data?
    private var bcrypt: String?
    public init(_ plain: String) {
        let random = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        salt = random; digest = Self.mac(plain, random)
    }
    public init(importing value: String) throws {
        if value.hasPrefix("$2") {
            guard value.range(of: #"^\$2[aby]\$(0[4-9]|1[0-4])\$[./A-Za-z0-9]{53}$"#, options: .regularExpression) != nil else { throw GatewayError.unsupported }
            bcrypt = value; return
        }
        guard !value.isEmpty else { throw GatewayError.invalid }
        let v = KeyVerifier(value); salt = v.salt; digest = v.digest
    }
    private static func mac(_ s: String, _ salt: Data) -> Data { Data(HMAC<SHA256>.authenticationCode(for: Data(s.utf8), using: SymmetricKey(data: salt))) }
    public func accepts(_ plain: String) -> Bool {
        guard !plain.isEmpty, !plain.utf8.contains(0), plain.utf8.count <= 4096 else { return false }
        if let salt, let digest { return HMAC<SHA256>.isValidAuthenticationCode(digest, authenticating: Data(plain.utf8), using: SymmetricKey(data: salt)) }
        guard var b = bcrypt, plain.utf8.count <= 72 else { return false }
        if b.hasPrefix("$2y$") { b.replaceSubrange(b.startIndex..<b.index(b.startIndex, offsetBy: 4), with: "$2b$") }
        var buf = [CChar](repeating: 0, count: 61)
        guard vapor_bcrypt_hashpass(plain, b, &buf, buf.count) == 0 else { return false }
        let a = Array(b.utf8), c = buf.prefix(60).map { UInt8(bitPattern: $0) }
        guard a.count == c.count else { return false }
        return zip(a,c).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
    public static func issue() -> String { "or_" + SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "") } }
}

public struct GatewayImage: Codable, Sendable {
    public var schema = 1, revision = 0
    public var instance = UUID().uuidString
    public var port = 8317
    public var atLogin = false
    public var policy: RoutingPolicy = .roundRobin
    public var usage = true
    public var accounts: [GatewayAccount] = []
    public var grants: [String: GatewayGrant] = [:]
    public var clients: [GatewayClient] = []
    public var clientSecrets: [String: String] = [:]
    public var management: [KeyVerifier] = []
    public var displayManagementKey: String?
    public var aliases: [String: GatewayAlias] = [:]
    public var cooldowns: [String: Date] = [:]
    public var modelCooldowns: [String: [String: Date]]?
    public var disableCooling: Bool?
    public var modelLevelCooling: Bool?
    public var sessionAffinity: Bool?
    public var sessionAffinityTTL: Int?
    public var retryAccountLimit: Int?
    public var retryRounds: Int?
    public var retryMaxInterval: Int?
    public var catalogModels: [String: [String]]?
    public var catalogUpdatedAt: Date?
    /// Only an explicit opt-in permits background changes to local T3 favorites.
    public var autoUpdateT3Favorites: Bool?
    // nil retains HTTP-only behavior for existing vaults. An explicitly
    // configured Responses WebSocket is independent of streamed HTTP.
    public var responsesSocketCompression: Bool?
    public var httpSettings: GatewayHTTPSettings?
    public var http: GatewayHTTPSettings { httpSettings ?? .native }
    public var grantHistory:[String:[PortableRotation]]?
    public var spentGrants: Set<String>?
    public var refreshFailures: [String: RefreshFailure]?
    public var rotations: [String:GrantRotation]?
    public var configurationYAML:String?
    public var remotes:[ManagedInstance]?
    public var remoteKeys:[String:String]?
    public var importRevision: String?
    public init() {}
    // Positive waits (including provider-specific quota floors) are a separate compatibility gate.
    // Optional fields retain the one-round behavior of vaults written before retry support.
    static let supportedRetryRounds = 0...3
    static func supportsRetry(rounds: Int, disableCooling: Bool?, activeOverrides: [Bool?]) -> Bool {
        supportedRetryRounds.contains(rounds) && (rounds == 0 || (disableCooling == true && !activeOverrides.contains(false)))
    }
    public static let defaultSessionAffinityTTL = 3600
    public var isSessionAffinityEnabled: Bool { sessionAffinity ?? true }
    public var effectiveSessionAffinityTTL: Int { sessionAffinityTTL ?? Self.defaultSessionAffinityTTL }
    public var isModelLevelCoolingEnabled: Bool { modelLevelCooling ?? true }
    public func isCoolingDown(_ account: GatewayAccount, model: String, now: Date = Date()) -> Bool {
        if account.disableCooling ?? disableCooling ?? false { return false }
        if (cooldowns[account.id] ?? .distantPast) > now { return true }
        if (modelCooldowns?[account.id]?[model] ?? .distantPast) > now { return true }
        return false
    }
    public mutating func clearCooldowns(for accountID: String) {
        if accountID == "*" {
            cooldowns.removeAll()
            modelCooldowns = nil
            return
        }
        cooldowns[accountID] = nil
        modelCooldowns?[accountID] = nil
        if modelCooldowns?.isEmpty == true { modelCooldowns = nil }
    }
    public func validate() throws {
        guard Self.supportsRetry(rounds: retryRounds ?? 0, disableCooling: disableCooling,
                                 activeOverrides: accounts.filter(\.enabled).map(\.disableCooling)),
              (60...86400).contains(sessionAffinityTTL ?? Self.defaultSessionAffinityTTL),
              (retryMaxInterval ?? 0) >= 0, http.maxBodyBytes >= 0, http.compressionMinBytes >= 0 else { throw GatewayError.unsupported }
        guard schema == 1, (0...65535).contains(port), !instance.isEmpty, !management.isEmpty, (retryAccountLimit ?? 0) >= 0,
              Set(accounts.map(\.id)).count == accounts.count, Set(accounts.map(\.index)).count == accounts.count,
              Set(clients.map(\.id)).count == clients.count, Set(grants.keys) == Set(accounts.map(\.id)),
              (rotations ?? [:]).allSatisfy({ id, row in row.account==id && grants[id]?.pending==true && grants[id]?.generation==row.generation }),
              Set(clientSecrets.keys).isSubset(of: Set(clients.map(\.id))),
              accounts.allSatisfy({ !$0.id.isEmpty && !$0.index.isEmpty && !$0.name.isEmpty && (1...100).contains($0.weight) && (0...100).contains($0.tier) }),
              clients.allSatisfy({ c in c.pinnedAccount.map { pin in accounts.contains { $0.id == pin } } ?? true }),
              aliases.allSatisfy({ !$0.key.isEmpty && !$0.value.model.isEmpty })
        else { throw GatewayError.corrupt }
    }
}
public struct GatewayReceipt: Codable, Identifiable, Sendable {
    public var id = UUID().uuidString
    public var at = Date()
    public var operation: String
    public var account: String?
    public var model: String?
    public var status: Int
    public var outcome: String
    public var generation: String
    public var meter:GatewayMeter?
    public var clientID:String?
    public var instance:String?
    public init(operation: String, account: String?, model: String?, status: Int, outcome: String, generation: String) {
        self.operation = operation; self.account = account; self.model = model; self.status = status; self.outcome = outcome; self.generation = generation
    }
}
