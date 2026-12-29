import Foundation
import GatewayCore

public enum ControlVerb: String, Codable, Sendable {
    case addInstance, readInstance, saveInstance, removeInstance
    case beginSignIn, finishSignIn, cancelSignIn, renewAccount
    case fetchQuotas, resetCooldown, refreshModels
    case status, setup, start, stop, configure, addAccount, updateAccount, enableAccount, removeAccount, issueKey, updateClient, revokeKey, revealKey, addManagementKey, setAlias, removeAlias, previewImport, importEasy, restore
}
public struct ControlRequest: Codable, Sendable {
    public var verb: ControlVerb
    public var revision: Int?
    public var fields: [String:String]
    public init(_ verb: ControlVerb, revision: Int? = nil, fields: [String:String] = [:]) { self.verb = verb; self.revision = revision; self.fields = fields }
}
public struct ClientDescription: Identifiable, Codable, Sendable {
    public var id, name: String; public var consumers: [String]; public var enabled: Bool; public var pinnedAccount: String?
    public init(_ c: GatewayClient) { id = c.id; name = c.name; consumers = c.consumers; enabled = c.enabled; pinnedAccount = c.pinnedAccount }
}
public struct ControlSnapshot: Codable, Sendable {
    public var configured = false, atLogin = false, usage = false, canRevealManagement = false
    public var state = "Not set up", port = 8317, revision = 0
    public var runningPort: Int?
    public var generation: String?, instance: String?
    public var policy: RoutingPolicy = .roundRobin
    public var disableCooling: Bool?
    public var modelLevelCooling = true
    public var sessionAffinity = true
    public var sessionAffinityTTL = GatewayImage.defaultSessionAffinityTTL
    public var retryRounds = 0
    public var retryAccountLimit = 0
    public var accounts: [GatewayAccount] = []
    public var clients: [ClientDescription] = []
    public var aliases: [String:GatewayAlias] = [:]
    public var refreshFailures: [String: RefreshFailure] = [:]
    public var refreshing = Set<String>()
    public var renewable = Set<String>(), needsSignIn = Set<String>()
    public func refreshNotice(for id: String, now: Date = Date()) -> String? {
        if refreshing.contains(id) { return "Refreshing sign-in…" }
        if let failure = refreshFailures[id] {
            if let date = failure.retryAt {
                let retry = date > now
                    ? "Will retry after " + date.formatted(date: .omitted, time: .standard) + "."
                    : "Waiting to retry."
                return failure.description + " " + retry
            }
            return failure.description
        }
        return needsSignIn.contains(id) ? "Sign in again in Providers & Accounts." : nil
    }
    public var cooldowns: [String: Date] = [:]
    public var modelCooldowns: [String: [String: Date]] = [:]
    public var quotas: [AccountQuota] = []
    public var catalogCounts: [String: Int] = [:]
    public var claudeModels: [String] = []
    public var catalogUpdatedAt: Date?
    public var autoUpdateT3Favorites = false
    public var t3FavoritesStatus: String?
    public var t3FavoritesCheckedAt: Date?
    public var signInPending = false
    public var signInStatus: String?
    public var activity: [GatewayReceipt] = []
    public var instances:[ManagedInstance] = []
    public init() {}
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        atLogin = try c.decodeIfPresent(Bool.self, forKey: .atLogin) ?? false
        usage = try c.decodeIfPresent(Bool.self, forKey: .usage) ?? false
        canRevealManagement = try c.decodeIfPresent(Bool.self, forKey: .canRevealManagement) ?? false
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "Not set up"
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 8317
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        runningPort = try c.decodeIfPresent(Int.self, forKey: .runningPort)
        generation = try c.decodeIfPresent(String.self, forKey: .generation)
        instance = try c.decodeIfPresent(String.self, forKey: .instance)
        policy = try c.decodeIfPresent(RoutingPolicy.self, forKey: .policy) ?? .roundRobin
        disableCooling = try c.decodeIfPresent(Bool.self, forKey: .disableCooling)
        modelLevelCooling = try c.decodeIfPresent(Bool.self, forKey: .modelLevelCooling) ?? true
        sessionAffinity = try c.decodeIfPresent(Bool.self, forKey: .sessionAffinity) ?? true
        sessionAffinityTTL = try c.decodeIfPresent(Int.self, forKey: .sessionAffinityTTL) ?? GatewayImage.defaultSessionAffinityTTL
        retryRounds = try c.decodeIfPresent(Int.self, forKey: .retryRounds) ?? 0
        retryAccountLimit = try c.decodeIfPresent(Int.self, forKey: .retryAccountLimit) ?? 0
        accounts = try c.decodeIfPresent([GatewayAccount].self, forKey: .accounts) ?? []
        clients = try c.decodeIfPresent([ClientDescription].self, forKey: .clients) ?? []
        aliases = try c.decodeIfPresent([String: GatewayAlias].self, forKey: .aliases) ?? [:]
        refreshFailures = try c.decodeIfPresent([String: RefreshFailure].self, forKey: .refreshFailures) ?? [:]
        refreshing = try c.decodeIfPresent(Set<String>.self, forKey: .refreshing) ?? []
        renewable = try c.decodeIfPresent(Set<String>.self, forKey: .renewable) ?? []
        needsSignIn = try c.decodeIfPresent(Set<String>.self, forKey: .needsSignIn) ?? []
        cooldowns = try c.decodeIfPresent([String: Date].self, forKey: .cooldowns) ?? [:]
        modelCooldowns = try c.decodeIfPresent([String: [String: Date]].self, forKey: .modelCooldowns) ?? [:]
        quotas = try c.decodeIfPresent([AccountQuota].self, forKey: .quotas) ?? []
        catalogCounts = try c.decodeIfPresent([String: Int].self, forKey: .catalogCounts) ?? [:]
        claudeModels = try c.decodeIfPresent([String].self, forKey: .claudeModels) ?? []
        catalogUpdatedAt = try c.decodeIfPresent(Date.self, forKey: .catalogUpdatedAt)
        autoUpdateT3Favorites = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateT3Favorites) ?? false
        t3FavoritesStatus = try c.decodeIfPresent(String.self, forKey: .t3FavoritesStatus)
        t3FavoritesCheckedAt = try c.decodeIfPresent(Date.self, forKey: .t3FavoritesCheckedAt)
        signInPending = try c.decodeIfPresent(Bool.self, forKey: .signInPending) ?? false
        signInStatus = try c.decodeIfPresent(String.self, forKey: .signInStatus)
        activity = try c.decodeIfPresent([GatewayReceipt].self, forKey: .activity) ?? []
        instances = try c.decodeIfPresent([ManagedInstance].self, forKey: .instances) ?? []
    }
    public init(image s: GatewayImage) {
        let now = Date()
        instances=s.remotes ?? []; configured = true; atLogin = s.atLogin; usage = s.usage; canRevealManagement = s.displayManagementKey != nil
        state = "Stopped"; port = s.port; revision = s.revision; policy = s.policy; accounts = s.accounts; instance = s.instance
        clients = s.clients.map(ClientDescription.init); aliases = s.aliases; disableCooling=s.disableCooling
        modelLevelCooling = s.isModelLevelCoolingEnabled
        sessionAffinity = s.isSessionAffinityEnabled
        sessionAffinityTTL = s.effectiveSessionAffinityTTL
        retryRounds = s.retryRounds ?? 0
        retryAccountLimit = s.retryAccountLimit ?? 0
        refreshFailures = s.refreshFailures ?? [:]
        for (id, grant) in s.grants where grant.kind == .oauth {
            if s.isRefreshing(id, now: now) {
                refreshing.insert(id)
            } else if grant.pending {
                if s.rotations?[id]?.received == nil { needsSignIn.insert(id) }
            } else if grant.refreshToken?.isEmpty == false && grant.oauthClientID?.isEmpty == false {
                renewable.insert(id)
            } else if (grant.expires ?? .distantFuture) <= now {
                needsSignIn.insert(id)
            }
        }
        cooldowns = s.cooldowns.filter { $0.value > now }
        var activeModelCooldowns: [String: [String: Date]] = [:]
        for (accountID, entries) in s.modelCooldowns ?? [:] {
            let live = entries.filter { $0.value > now }
            if !live.isEmpty { activeModelCooldowns[accountID] = live }
        }
        modelCooldowns = activeModelCooldowns
        catalogCounts = s.catalogModels?.mapValues(\.count) ?? [:]
        claudeModels = s.availableCatalog(s.catalogModels ?? [:])["claude"] ?? []
        catalogUpdatedAt = s.catalogUpdatedAt
        autoUpdateT3Favorites = s.autoUpdateT3Favorites == true
    }
}
public struct ControlReply: Codable, Sendable {
    public var snapshot: ControlSnapshot?
    /// Only providers that answered this request can supply an automatic T3 update.
    public var refreshedModels: [String: [String]]?
    public var value: String?
    public var etag:String?
    public var preview:EasyPreview?
    public var listener:ListenerInspection?
    public var message: String?
    public var error: String?
    public init(_ snapshot: ControlSnapshot? = nil, value: String? = nil, message: String? = nil, error: String? = nil,preview:EasyPreview? = nil,listener:ListenerInspection? = nil,etag:String? = nil) {
        self.etag=etag
        self.preview=preview;self.listener=listener
        self.snapshot = snapshot; self.value = value; self.message = message; self.error = error
    }
}
public enum GatewayEditor {
    public static func edit(_ r: ControlRequest, vault: GatewayVault) throws -> String? {
        guard let rev = r.revision else { throw GatewayError.conflict }
        let f = r.fields
        func field(_ k:String) throws -> String {
            guard let text = f[k], !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, text.utf8.count <= 16384, !text.utf8.contains(0) else { throw GatewayError.invalid }; return text
        }
        var reveal: String?
        try vault.change(rev) { s in
            switch r.verb {
            case .configure:
                if f["port"] != nil || f["usage"] != nil || f["policy"] != nil || f["disableCooling"] != nil || f["retryRounds"] != nil || f["retryAccountLimit"] != nil { s.configurationYAML = nil }
                if let raw = f["disableCooling"] {
                    guard let flag = Bool(raw) else { throw GatewayError.invalid }
                    s.disableCooling = flag
                    if !flag && (s.retryRounds ?? 0) > 0 { s.retryRounds = 0 }
                }
                if let raw = f["autoUpdateT3Favorites"] {
                    guard let flag = Bool(raw) else { throw GatewayError.invalid }
                    s.autoUpdateT3Favorites = flag
                }
                if let raw = f["modelLevelCooling"] { guard let flag = Bool(raw) else { throw GatewayError.invalid }; s.modelLevelCooling = flag }
                if let raw = f["sessionAffinity"] { guard let flag = Bool(raw) else { throw GatewayError.invalid }; s.sessionAffinity = flag }
                if let raw = f["sessionAffinityTTL"] {
                    guard let ttl = Int(raw), (60...86400).contains(ttl) else { throw GatewayError.invalid }
                    s.sessionAffinityTTL = ttl
                }
                if let raw = f["retryAccountLimit"] {
                    guard let limit = Int(raw), limit >= 0 else { throw GatewayError.invalid }
                    s.retryAccountLimit = limit
                }
                if let raw = f["retryRounds"] {
                    guard let rounds = Int(raw), (0...3).contains(rounds) else { throw GatewayError.invalid }
                    s.retryRounds = rounds
                }
                if let raw = f["port"] { guard let port = Int(raw), (1024...65535).contains(port) else { throw GatewayError.invalid }; s.port = port }
                if let val = f["atLogin"] { guard let v = Bool(val) else { throw GatewayError.invalid }; s.atLogin = v }
                if let val = f["usage"] { guard let v = Bool(val) else { throw GatewayError.invalid }; s.usage = v }
                if let val = f["policy"] { guard let p = RoutingPolicy(rawValue:val) else { throw GatewayError.invalid }; s.policy = p }
            case .issueKey:
                let name = try field("name"), secret = KeyVerifier.issue()
                let rawPin = f["pin"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let pin = (rawPin?.isEmpty == false) ? rawPin : nil
                let c = GatewayClient(name:name,consumers:[name],key:secret,pinnedAccount:pin)
                s.clients.append(c); s.clientSecrets[c.id] = secret; reveal = secret
            case .updateClient:
                guard let i = s.clients.firstIndex(where: { $0.id == f["id"] }) else { throw GatewayError.invalid }
                if let rawPin = f["pin"] {
                    let trimmed = rawPin.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        s.clients[i].pinnedAccount = nil
                    } else {
                        guard s.accounts.contains(where: { $0.id == trimmed }) else { throw GatewayError.invalid }
                        s.clients[i].pinnedAccount = trimmed
                    }
                }
            case .revokeKey:
                guard let i = s.clients.firstIndex(where:{ $0.id == f["id"] }) else { throw GatewayError.invalid }
                s.clients[i].enabled = false; s.clientSecrets[s.clients[i].id] = nil
            case .addManagementKey:
                let key = KeyVerifier.issue(); s.management.append(KeyVerifier(key)); s.displayManagementKey = key; reveal = key
            case .addAccount:
                guard let p = GatewayProvider(rawValue:try field("provider")), let k = GrantKind(rawValue:f["kind"] ?? "apiKey") else { throw GatewayError.invalid }
                let models = (f["models"] ?? "").split(separator:",").map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }.filter { !$0.isEmpty }
                var a = GatewayAccount(id:UUID().uuidString,index:UUID().uuidString,name:try field("name"),provider:p,models:models.isEmpty ? nil : models)
                a.workspace = f["workspace"]; a.project = f["project"]
                s.accounts.append(a); s.grants[a.id] = .init(k,token:try field("token"))
            case .updateAccount:
                guard let i = s.accounts.firstIndex(where: { $0.id == f["id"] }) else { throw GatewayError.invalid }
                if let raw = f["weight"] {
                    guard let w = Int(raw), (1...100).contains(w) else { throw GatewayError.invalid }
                    s.accounts[i].weight = w
                }
                if let raw = f["tier"] {
                    guard let t = Int(raw), (0...100).contains(t) else { throw GatewayError.invalid }
                    s.accounts[i].tier = t
                }
                if let raw = f["disableCooling"] {
                    switch raw {
                    case "default", "": s.accounts[i].disableCooling = nil
                    case "true": s.accounts[i].disableCooling = true
                    case "false":
                        s.accounts[i].disableCooling = false
                        if s.accounts[i].enabled && (s.retryRounds ?? 0) > 0 { s.retryRounds = 0 }
                    default: throw GatewayError.invalid
                    }
                }
                if let raw = f["websockets"] {
                    guard s.accounts[i].provider == .codex || raw == "default" || raw.isEmpty else { throw GatewayError.unsupported }
                    switch raw {
                    case "default", "": s.accounts[i].websockets = nil
                    case "true": s.accounts[i].websockets = true
                    case "false": s.accounts[i].websockets = false
                    default: throw GatewayError.invalid
                    }
                }
                if let raw = f["models"] {
                    let parsed = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    s.accounts[i].models = parsed.isEmpty ? nil : parsed
                }
            case .enableAccount:
                guard let i = s.accounts.firstIndex(where:{ $0.id == f["id"] }),let enable = Bool(try field("enabled")) else { throw GatewayError.invalid }
                s.accounts[i].enabled = enable
                if enable && s.accounts[i].disableCooling == false && (s.retryRounds ?? 0) > 0 { s.retryRounds = 0 }
            case .removeAccount:
                let id = try field("id"); guard s.rotations?[id] == nil, s.accounts.contains(where:{$0.id == id}), !s.clients.contains(where:{ $0.pinnedAccount == id && $0.enabled }) else { throw GatewayError.conflict }
                s.accounts.removeAll { $0.id == id }; s.grants[id] = nil; s.refreshFailures?[id] = nil; s.clearCooldowns(for: id)
                for i in s.clients.indices where s.clients[i].pinnedAccount == id { s.clients[i].pinnedAccount = nil }
            case .resetCooldown:
                let id = try field("id")
                if id == "*" { s.clearCooldowns(for: "*") }
                else { guard s.accounts.contains(where: { $0.id == id }) else { throw GatewayError.invalid }; s.clearCooldowns(for: id) }
            case .setAlias: s.aliases[try field("name")] = .init(try field("model"),effort:f["effort"])
            case .removeAlias: s.aliases[try field("name")] = nil
            default: throw GatewayError.unsupported
            }
        }
        return reveal
    }
}

extension GatewayImage {
    func availableCatalog(_ catalog: [String: [String]]) -> [String: [String]] {
        catalog.reduce(into: [:]) { result, entry in
            let eligible = accounts.filter { $0.enabled && $0.provider.rawValue == entry.key }
            result[entry.key] = entry.value.filter { model in
                eligible.contains { $0.models?.contains(model) ?? true }
            }
        }
    }
}
