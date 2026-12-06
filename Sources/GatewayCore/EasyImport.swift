import Foundation
import CryptoKit
import Yams
import ProfileKit
import Darwin

public struct EasyPreview: Codable, Sendable {
    public var port: Int
    public var accountCount: Int
    public var clientKeyCount: Int
    public var counts: [String:Int]
    public var verifierOnly: Bool
    public var blockers: [String]
    public var revision: String
    public var policy: RoutingPolicy
    public var usage: Bool
    public var hasHistory:Bool = false
    public var startCoreOnLaunch:Bool?
    public var runOnStartup:Bool?
    public var settingsToReview: [String]?
    public var handoffRequirements: [String]?
    public static func explanation(for setting: String) -> String? {
        switch setting {
        case "multimedia.disable-image-generation": "Direct Codex JSON image generation and edits, partial images and an explicit Responses image tool have been compared. Automatic tool injection, multipart edits and other providers still differ."
        case "multimedia.video-result-auth-cache-ttl": "Known video jobs return to their issuing account. Ornetic refuses unknown or expired jobs; Easy can select another account."
        case "oauth.providers.aistudio.ws-auth": "AI Studio’s authenticated WebSocket gateway is not available."
        case "oauth.providers.antigravity.antigravity-credits": "Ornetic does not switch an Antigravity model request to paid credits after a quota refusal."
        case "oauth.providers.codex.signin-with-chatgpt-identifier": "Ordinary Codex OAuth is separate from Easy’s device sign-in and renewal flow."
        case "upstream.codex.websocket-compression": "Use a Boolean to select compressed or uncompressed Responses messages."
        case "upstream.codex.disable-codex-cloaking","upstream.claude.disable-claude-cloak-mode": "Ornetic does not reproduce Easy’s client identity rewriting."
        case "upstream.claude.disable-cloaking-model-list": "Ornetic returns the original model IDs; some Easy clients can see rewritten IDs."
        case "upstream.claude.session-date-pin-days": "Ornetic does not rewrite the system date in a Claude conversation."
        case "management.disable-control-panel": "An enabled panel requires the verified local Management Center v1.29.5 asset."
        default: nil
        }
    }
    public var disableCooling: Bool?
}
// Import reads only the selected Easy instance. It never enumerates CLI profile homes.
public struct EasySource: Sendable {
    public let root: URL
    public static var installedRoot: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.cpa.gui") }
    public init(_ root: URL) { self.root = root.standardizedFileURL }
    /// Read only the access-key list and history; no grant files, vault or
    /// destructive management queue are needed. Never display a key or its hash.
    public func inspectHistory() throws -> (summary: EasyHistory.Summary?, report: EasyHistory.Report?, labels: [String:String]) {
        let file = root.appendingPathComponent("cpa-core/config.yaml"), before = try bytes(file)
        guard let yaml = String(data:before,encoding:.utf8), let doc = try Yams.load(yaml:yaml) as? [String:Any] else { throw GatewayError.invalid }
        let keys = (doc["access"] as? [String:Any])?["api-keys"] as? [String] ?? [], secret = SymmetricKey(size:.bits256)
        var labels = [String:String]()
        for (i,k) in keys.enumerated() { labels[EasyHistory.keyGroup(k,secret:secret)] = "Configured key " + String(i+1) }
        let (summary,report) = try EasyHistory.inspect(inside:root,secret:secret)
        guard try bytes(file) == before else { throw GatewayError.conflict }
        return (summary,report,labels)
    }
    func bytes(_ f: URL, cap: Int = 8 << 20) throws -> Data {
        guard f.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else { throw GatewayError.blocked }
        let fd = open(f.path,O_RDONLY | O_NONBLOCK | O_NOFOLLOW); guard fd >= 0 else { throw GatewayError.unavailable }
        let h = FileHandle(fileDescriptor:fd,closeOnDealloc:true); var st = stat()
        guard fstat(fd,&st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_size <= cap,
              let d = try h.read(upToCount:cap+1), d.count <= cap else { throw GatewayError.blocked }; return d
    }
    private func serverSettings() throws ->[String:Any] {
        let data=try bytes(root.appendingPathComponent("cpa-core/config.yaml"))
        guard let yaml=String(data:data,encoding:.utf8),let doc=try Yams.load(yaml:yaml) as? [String:Any],let server=doc["server"] as? [String:Any] else {throw GatewayError.blocked}
        return server
    }
    public func listenerPort(loopbackOnly:Bool=false) throws ->Int {
        let server=try serverSettings()
        guard !loopbackOnly || (["localhost","127.0.0.1"].contains(server["host"] as? String ?? "") && (server["tls"] as? [String:Any])?["enable"] as? Bool != true),
              let port=server["port"] as? Int,(1...65535).contains(port) else {throw GatewayError.blocked}
        return port
    }
    public static func needsHandoff(_ image:GatewayImage) throws ->Bool {
        if image.importRevision != nil {return true}
        guard FileManager.default.fileExists(atPath:installedRoot.path) else {return false}
        let incumbent=try EasySource(installedRoot).listenerPort()
        return image.port==8317 || image.port==incumbent
    }
    private struct Parts {
        var doc: [String:Any]; var configs: [String:Data]; var files: [(String,Data,[String:Any])]; var yaml: Data; var authRoot: URL
    }
    private func parts() throws -> Parts {
        guard root.resolvingSymlinksInPath().path==root.path || root.standardizedFileURL.path==Self.installedRoot.standardizedFileURL.path else {throw GatewayError.blocked}
        let core = root.appendingPathComponent("cpa-core"), f = core.appendingPathComponent("config.yaml"), raw = try bytes(f)
        guard let str = String(data:raw,encoding:.utf8), let doc = try Yams.load(yaml:str) as? [String:Any] else { throw GatewayError.invalid }
        let sub = doc["oauth"] as? [String:Any] ?? [:]
        let name = sub["auth-dir"] as? String ?? doc["auth-dir"] as? String ?? "../oauth"
        guard !name.hasPrefix("~") else { throw GatewayError.blocked }
        let auth = URL(fileURLWithPath:name,relativeTo:URL(fileURLWithPath:core.path,isDirectory:true)).standardizedFileURL
        guard auth.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else { throw GatewayError.blocked }
        let names = try FileManager.default.contentsOfDirectory(at:auth,includingPropertiesForKeys:nil).filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard names.count <= 2048 else { throw GatewayError.blocked }
        var configs = ["cpa-core/config.yaml":raw]
        if FileManager.default.fileExists(atPath:root.appendingPathComponent("config.toml").path) { configs["config.toml"] = try bytes(root.appendingPathComponent("config.toml")) }
        let management = doc["management"] as? [String:Any] ?? [:]
        if management["disable-control-panel"] as? Bool != true, GatewayPanel.knownRepository(management["panel-github-repository"] as? String),
           let panel = try? bytes(root.appendingPathComponent(GatewayPanel.source)), GatewayPanel.matches(panel) {
            configs[GatewayPanel.source] = panel
        }
        return try Parts(doc:doc,configs:configs,files:names.map { f in
            let data = try bytes(f); guard let v = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw GatewayError.invalid }
            return (f.lastPathComponent,data,v)
        },yaml:raw,authRoot:auth)
    }
    private static func revision(_ p: Parts, key: SymmetricKey) -> String {
        var h = HMAC<SHA256>(key:key)
        for (name,bytes) in (p.configs.map { ($0.key,$0.value) } + p.files.map { ("oauth/"+$0.0,$0.1) }).sorted(by:{ $0.0 < $1.0 }) {
            h.update(data:Data(name.utf8)); h.update(data:Data([0])); h.update(data:Data(SHA256.hash(data:bytes)))
        }; return Data(h.finalize()).base64EncodedString()
    }
    public func preview(key: Data) throws -> EasyPreview { try describe(parts(),key:key) }
    private func describe(_ p: Parts,key: Data) throws -> EasyPreview {
        let d = p.doc, srv = d["server"] as? [String:Any] ?? [:], access = d["access"] as? [String:Any] ?? [:], routing = d["routing"] as? [String:Any] ?? [:], mgmt = d["management"] as? [String:Any] ?? [:]
        var reasons: [String] = []
        if d["config-version"] as? Int != 8 { reasons.append("Unsupported Easy configuration version.") }
        if !["127.0.0.1","localhost"].contains(srv["host"] as? String ?? "") || (srv["tls"] as? [String:Any])?["enable"] as? Bool == true { reasons.append("The source is not a plain loopback listener.") }
        if (d["plugins"] as? [String:Any])?["enabled"] as? Bool == true { reasons.append("An enabled plugin requires a compatible runtime.") }
        if routing["session-affinity"] as? Bool == true { reasons.append("Session affinity is enabled.") }
        let verifier = mgmt["secret-key"] as? String ?? ""
        if (try? KeyVerifier(importing:verifier)) == nil { reasons.append("Management authentication cannot be preserved.") }
        let policy: RoutingPolicy
        switch routing["strategy"] as? String ?? "round-robin" { case "round-robin": policy = .roundRobin; case "fill-first": policy = .firstAvailable; case "weighted-round-robin": policy = .weighted; default: policy = .roundRobin; reasons.append("Unknown routing strategy.") }
        let clients = access["api-keys"] as? [String] ?? []; if clients.isEmpty { reasons.append("There are no portable model client keys.") }
        var counts: [String:Int] = [:]
        for (_,_,entry) in p.files {
            guard let t = entry["type"] as? String, GatewayProvider(rawValue:t) != nil else { reasons.append("An account has an unsupported provider."); continue }
            if t == "codex" {
                let mode = try entry["use_siwc"].map { try JSONValue(foundation:$0) }
                if (mode != nil && mode != false) || ["siwc","siwc_token","device_id"].contains(where:{entry[$0] != nil}) {
                    reasons.append("This Codex identity requires a separate device-grant mapping.")
                }
            }
            if t=="codex",let token=entry["refresh_token"] as? String {
                let id=entry["client_id"] as? String ?? "app_EMoamEEZ73f0CkXaXp7hrann"
                let claim=p.authRoot.appendingPathComponent(".codex-refresh").appendingPathComponent(PortableRotation.index(client:id,token:token))
                if FileManager.default.fileExists(atPath:claim.path) {
                    reasons.append("An imported Codex grant has a prior refresh claim. Reconcile its receipt before switching.")
                }
            }
            counts[t,default:0] += 1; if (entry["access_token"] as? String ?? "").isEmpty { reasons.append("A provider credential is not portable.") }
        }
        if clients.contains(where:{$0.isEmpty || ((try? KeyVerifier(importing:verifier))?.accepts($0) ?? false)}) || Set(clients).count != clients.count {
            reasons.append("The management and client keys must be distinct and unambiguous.")
        }
        let cooling = (routing["cooldown"] as? [String:Any])?["disable-cooling"] as? Bool
        let rounds = (routing["retry"] as? [String:Any])?["request-retry"] as? Int ?? 0
        var pending = try EasySettings.review(d, hasPinnedPanel:p.configs[GatewayPanel.source] != nil)
        let overrides = p.files.filter { $0.2["disabled"] as? Bool != true }.map { try? Self.coolingOverride($0.2) }
        if !GatewayImage.supportsRetry(rounds: rounds, disableCooling: cooling, activeOverrides: overrides),
           !pending.contains("routing.retry.request-retry") {
            pending.append("routing.retry.request-retry"); pending.sort()
        }
        if !pending.isEmpty { reasons.append("Some Easy settings cannot yet be carried over.") }
        for (_, _, entry) in p.files {
            if entry["type"] as? String == "codex", entry["websockets"] != nil, (try? Self.optionalFlag(entry["websockets"])) == nil {
                reasons.append("A Codex account has an unrecognized WebSocket transport setting.")
            }
            if (try? Self.coolingOverride(entry)) == nil,
               entry["disable_cooling"] != nil || entry["disable-cooling"] != nil {
                reasons.append("An account has an unrecognized cooldown setting.")
            }
            if ["request_retry","request-retry","proxy_url","proxy-url","excluded_models","excluded-models","prefix","headers"].contains(where: { key in
                guard let v = entry[key], let json = try? JSONValue(foundation: v) else { return false }
                return json != "" && json != .object([:]) && json != .array([]) && json != .null
            }) { reasons.append("An account has a custom request or routing rule that needs review.") }
        }
        let config=p.configs["config.toml"].flatMap{try? TOMLDocument(data:$0).root}
        func flag(_ name:String)->Bool? {if case .bool(let b)=config?[name] {return b};return nil}
        let history=root.appendingPathComponent("usage-records/usage.db")
        let usage = ((d["observability"] as? [String:Any])?["usage"] as? [String:Any])?["usage-statistics-enabled"] as? Bool ?? false
        var requirements = [String]()
        if p.configs[GatewayPanel.source] != nil {
            requirements.append("The saved control panel can read configuration and credentials. Its other management workflows still need verification.")
        }
        if usage {
            requirements.append("Ornetic can join historical and private client IDs. An unchanged external collector still stores them as separate key groups.")
        }
        if counts["codex",default:0]>0 {
            requirements.append("Codex text continuation works over WebSocket or HTTP. Ornetic keeps HTTP transcripts on one account. Steering, compaction and tool recovery are not qualified.")
        }
        if FileManager.default.fileExists(atPath:history.path) {
            requirements.append("Reconcile the final history snapshot and any unresolved inbox records after Easy’s senders and writers are stopped.")
        }
        return EasyPreview(port:srv["port"] as? Int ?? 8317,accountCount:p.files.count,clientKeyCount:clients.count,counts:counts,verifierOnly:verifier.hasPrefix("$2"),blockers:Array(Set(reasons)).sorted(),revision:Self.revision(p,key:SymmetricKey(data:key)),policy:policy,usage:usage,hasHistory:FileManager.default.fileExists(atPath:history.path),startCoreOnLaunch:flag("start-core-on-launch"),runOnStartup:flag("run-on-startup"),settingsToReview:pending,handoffRequirements:requirements,disableCooling:(routing["cooldown"] as? [String:Any])?["disable-cooling"] as? Bool)
    }
    private static func coolingOverride(_ entry: [String:Any]) throws -> Bool? {
        try optionalFlag(entry["disable_cooling"] ?? entry["disable-cooling"])
    }
    private static func optionalFlag(_ value: Any?) throws -> Bool? {
        guard let raw = value else { return nil }
        let v = try JSONValue(foundation: raw)
        if let b = v.boolValue { return b }
        switch v.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "t": return true
        case "false", "0", "f": return false
        default: throw GatewayError.unsupported
        }
    }
    // The public IDs and model membership come from management discovery on the
    // verified incumbent. A filename-derived guess is never a migration input.
    public struct Binding: Codable, Sendable {
        public var file, id, index: String
        public var models: [String]?
        public init(file: String,id: String,index:String,models:[String]?) { self.file=file; self.id=id; self.index=index; self.models=models }
    }
    public struct Archive:Codable,Sendable {
        public let revision:String, contract:String, candidate:GatewayImage
        public let originals:[String:Data],bindings:[Binding],history:EasyHistory.Copy?
    }
    public static func staged(in vault:GatewayVault) throws -> Archive {
        let f=vault.root.appendingPathComponent("stage/import.sealed")
        return try JSONDecoder().decode(Archive.self,from:vault.unseal(GatewayDisk.read(f,max:220<<20),purpose:"easy-stage-v2"))
    }
    public static func stagedHistoryReport(in vault:GatewayVault) throws -> EasyHistory.Report? {
        let archive = try staged(in:vault)
        guard let history = archive.history, let report = history.report else { return nil }
        _ = try EasyHistory.verify(history,in:vault)
        let key = SymmetricKey(data:try vault.workerKey())
        var aliases = [String:String]()
        for client in archive.candidate.clients {
            if let id = client.historyGroup {
                aliases[EasyHistory.keyGroup(client.id,secret:key)] = id
            }
        }
        return try EasyHistory.linked(report,aliases:aliases)
    }
    /// The caller holds the handoff lock. Stage writers take it in shared mode.
    /// This receipt detects change; only a physical sender/writer fence can
    /// prevent another process changing the source after the observation.
    static func verifyFinalCopy(in vault: GatewayVault, revision: String, contract: String) throws -> String {
        let file = vault.root.appendingPathComponent("stage/import.sealed")
        let data = try GatewayDisk.read(file,max:220<<20)
        let archive = try JSONDecoder().decode(Archive.self,from:vault.unseal(data,purpose:"easy-stage-v2"))
        let root = vault.isRehearsal ? vault.root.appendingPathComponent("easy") : installedRoot
        let source = EasySource(root), key = try vault.workerKey()
        func current() throws {
            let p = try source.preview(key:key)
            guard archive.revision == revision, archive.contract == contract, p.revision == revision,
                  p.blockers.isEmpty, p.hasHistory == (archive.history != nil) else { throw GatewayError.conflict }
        }
        try current()
        if let copy = archive.history {
            guard try EasyHistory.verify(copy,in:vault)?.inboxResolved == true,
                  try EasyHistory.matches(copy,inside:root) else { throw GatewayError.conflict }
        }
        try current()
        return try vault.fingerprint(data)
    }
    public func stage(in vault: GatewayVault, expected: EasyPreview, key: Data, bindings: [Binding], aliases: [String:GatewayAlias]) throws -> GatewayImage {
        let actual=root.resolvingSymlinksInPath().standardizedFileURL
        guard vault.isRehearsal ? actual.path.hasPrefix(vault.root.path+"/") : actual.path==Self.installedRoot.resolvingSymlinksInPath().path else {throw GatewayError.blocked}
        try GatewayDisk.privateDirectory(vault.root)
        let handoffLock = try GatewayFileLock(vault.root.appendingPathComponent("handoff.lock"),wait:true,exclusive:false)
        defer { withExtendedLifetime(handoffLock) {} }
        if let journal = try GatewayHandoff(vault).existing(), journal.phase != .fenced { throw GatewayError.blocked }
        let stageLock=try GatewayFileLock(vault.root.appendingPathComponent("stage.lock"),wait:true)
        defer {withExtendedLifetime(stageLock){}}
        let p = try parts(), current = try describe(p,key:key)
        guard current.revision == expected.revision else { throw GatewayError.conflict }
        guard current.blockers.isEmpty, bindings.count == p.files.count, Set(bindings.map(\.file)) == Set(p.files.map(\.0)),
              Set(bindings.map(\.index)).count == bindings.count, Set(bindings.map(\.id)).count == bindings.count else { throw GatewayError.blocked }
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let contract=try vault.fingerprint(encoder.encode(bindings.sorted{$0.file<$1.file})+encoder.encode(aliases))
        let history = current.hasHistory ? try EasyHistory.snapshot(inside:actual,in:vault) : nil
        if let history { try EasyHistory.verify(history,in:vault) }
        let retry = (p.doc["routing"] as? [String:Any])?["retry"] as? [String:Any]
        let rounds = retry?["request-retry"] as? Int, interval = retry?["max-retry-interval"] as? Int
        let videoTTL = (p.doc["multimedia"] as? [String:Any])?["video-result-auth-cache-ttl"] as? String
        let socket = ((p.doc["upstream"] as? [String:Any])?["codex"] as? [String:Any])?["websocket-compression"] as? Bool ?? true
        let retention = ((p.doc["observability"] as? [String:Any])?["usage"] as? [String:Any])?["redis-usage-queue-retention-seconds"] as? Int
        let http = try GatewayHTTPSettings(server:JSONValue(foundation:p.doc["server"] ?? [:]).objectValue ?? [:])
        let panel = p.configs[GatewayPanel.source]
        let panelAsset = panel == nil ? nil : GatewayPanel.digest
        if let panel { try GatewayPanel.save(panel,in:vault) }
        let stageDir = vault.root.appendingPathComponent("stage",isDirectory:true)
        let stageFile = stageDir.appendingPathComponent("import.sealed")
        func save(_ archive: Archive) throws {
            try GatewayDisk.privateDirectory(stageDir)
            try GatewayDisk.write(vault.seal(encoder.encode(archive),purpose:"easy-stage-v2"),to:stageFile)
        }
        if FileManager.default.fileExists(atPath:stageFile.path) {
            let old=try Self.staged(in:vault)
            if old.revision==current.revision,old.contract==contract {
                var cached = old.candidate
                let groupKey = SymmetricKey(data:try vault.workerKey())
                for i in cached.clients.indices {
                    if let plain = cached.clientSecrets[cached.clients[i].id] {
                        cached.clients[i].historyGroup = EasyHistory.keyGroup(plain,secret:groupKey)
                    }
                }
                for (name,_,fields) in p.files where fields["type"] as? String == "codex" {
                    if let id=bindings.first(where:{$0.file==name})?.id, let i=cached.accounts.firstIndex(where:{$0.id==id}) {
                        cached.accounts[i].websockets = try Self.optionalFlag(fields["websockets"])
                    }
                }
                if cached.accounts != old.candidate.accounts || cached.responsesSocketCompression != socket || cached.clients != old.candidate.clients || cached.retryRounds != rounds || cached.retryMaxInterval != interval || cached.httpSettings != http || cached.usageQueueRetention != retention || cached.panelAsset != panelAsset || cached.videoCacheTTL != videoTTL || old.history?.digest != history?.digest || old.history?.report != history?.report || (old.history == nil) != (history == nil) {
                    // Older stages omitted these fields. Keep their issued IDs and key verifiers.
                    cached.retryRounds = rounds; cached.retryMaxInterval = interval
                    cached.videoCacheTTL = videoTTL
                    cached.responsesSocketCompression = socket
                    cached.panelAsset = panelAsset; cached.disableControlPanel = panel == nil
                    cached.httpSettings = http; cached.usageQueueRetention = retention
                    try cached.validate()
                    try save(Archive(revision:old.revision,contract:old.contract,candidate:cached,
                                     originals:old.originals,bindings:old.bindings,history:history))
                }
                return cached
            }
        }
        var s = GatewayImage(); s.port=current.port; s.policy=current.policy; s.usage=current.usage; s.aliases=aliases; s.importRevision=current.revision
        if let raw = (p.doc["server"] as? [String:Any])?["server-id"] as? String, let id = UUID(uuidString: raw) {
            s.instance = id.uuidString.lowercased()
        }
        s.disableCooling = current.disableCooling
        s.retryAccountLimit = retry?["max-retry-credentials"] as? Int
        s.retryRounds = rounds
        s.retryMaxInterval = interval
        s.videoCacheTTL = videoTTL
        s.responsesSocketCompression = socket
        s.panelAsset = panelAsset; s.disableControlPanel = panel == nil
        s.httpSettings = http; s.usageQueueRetention = retention
        let mgmt = (p.doc["management"] as? [String:Any])?["secret-key"] as? String ?? ""; s.management = [try .init(importing:mgmt)]
        if !current.verifierOnly { s.displayManagementKey=mgmt }
        for (i,k) in (((p.doc["access"] as? [String:Any])?["api-keys"] as? [String]) ?? []).enumerated() {
            var c = GatewayClient(name:"Imported key \(i+1)",consumers:[],key:k)
            c.historyGroup = EasyHistory.keyGroup(k,secret:SymmetricKey(data:try vault.workerKey()))
            s.clients.append(c); s.clientSecrets[c.id]=k
        }
        for (name,_,e) in p.files {
            guard let b = bindings.first(where:{ $0.file == name }), let token=e["access_token"] as? String, let type=e["type"] as? String, let provider=GatewayProvider(rawValue:type) else { throw GatewayError.blocked }
            var a = GatewayAccount(id:b.id,index:b.index,name:e["email"] as? String ?? b.id,provider:provider,models:b.models)
            a.email=e["email"] as? String; a.workspace=e["account_id"] as? String; a.plan=e["plan_type"] as? String; a.project=e["project_id"] as? String
            a.enabled = !(e["disabled"] as? Bool ?? false); a.tier=e["priority"] as? Int ?? 0
            a.disableCooling = try Self.coolingOverride(e)
            if provider == .codex { a.websockets = try Self.optionalFlag(e["websockets"]) }
            let iso = ISO8601DateFormatter(); var date: Date?
            if let stamp=e["expired"] as? String { date=iso.date(from:stamp); if date == nil { iso.formatOptions.insert(.withFractionalSeconds); date=iso.date(from:stamp) } }
            var g=GatewayGrant(.oauth,token:token,refreshToken:e["refresh_token"] as? String,expires:date)
            // Only supported legacy public-client formats may rotate a copied refresh grant.
            if let client=e["client_id"] as? String,!client.isEmpty {g.oauthClientID=client}
            else if provider == .codex {g.oauthClientID="app_EMoamEEZ73f0CkXaXp7hrann"}
            else if provider == .claude {g.oauthClientID="9d1c250a-e61b-44d9-88ed-5944d1962f5e"}
            g.idToken=e["id_token"] as? String
            s.accounts.append(a);s.grants[a.id]=g
        }
        try s.validate()
        // Archive the original bytes (including unknown fields) separately, under authenticated encryption.
        var archive = p.configs; for (name,raw,_) in p.files { archive["oauth/"+name] = raw }
        let package=Archive(revision:current.revision,contract:contract,candidate:s,originals:archive,bindings:bindings,history:history)
        try save(package)
        return s
    }
    /// The physical recovery coordinator must already have proved both writers stopped.
    /// Repeating after a crash accepts only the original or our exact output. Foreign edits stay in place.
    public func reconcileGrants(in vault:GatewayVault,originalRevision:String) throws {
        let journal = try GatewayHandoff(vault).read()
        guard journal.phase == .restoring, journal.originalRevision == originalRevision else {throw GatewayError.blocked}
        let actual=root.resolvingSymlinksInPath().standardizedFileURL
        guard vault.isRehearsal ? actual.path.hasPrefix(vault.root.path+"/") : actual.path==Self.installedRoot.resolvingSymlinksInPath().path else {throw GatewayError.blocked}
        let arc = try verifyRecoveryArchive(in:vault,journal:journal),current=try vault.read(),p=try parts()
        guard arc.revision==originalRevision,arc.candidate.instance==current.instance,
              Set(arc.bindings.map(\.file))==Set(p.files.map(\.0)),Set(current.accounts.map(\.id))==Set(arc.candidate.accounts.map(\.id)),
              current.rotations?.isEmpty != false else {throw GatewayError.conflict}
        let iso=ISO8601DateFormatter()
        struct Plan {let file:URL,base:Data,desired:Data,receipts:[(URL,Data)]}
        var plans=[Plan]()
        for b in arc.bindings {
            guard let original=arc.originals["oauth/"+b.file],let initial=arc.candidate.grants[b.id],let grant=current.grants[b.id],!grant.pending,
                  let owner=current.accounts.first(where:{$0.id==b.id && $0.index==b.index}),
                  let baseAccount=arc.candidate.accounts.first(where:{$0.id==b.id}),owner==baseAccount,
                  var payload=(try JSONSerialization.jsonObject(with:original)) as? [String:Any] else {throw GatewayError.conflict}
            let url=p.authRoot.appendingPathComponent(b.file)
            var receipts=[(URL,Data)](),desired=original
            if grant != initial {
                let chain=current.grantHistory?[b.id] ?? []
                guard grant.generation>initial.generation,chain.last?.grant==grant,chain.count==grant.generation-initial.generation,
                      let expiry=grant.expires,expiry>Date(),[GatewayProvider.claude,.codex].contains(owner.provider) else {throw GatewayError.blocked}
                payload["access_token"]=grant.token;payload["refresh_token"]=grant.refreshToken;payload["expired"]=iso.string(from:expiry)
                if let token=grant.idToken {payload["id_token"]=token}
                desired=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys,.withoutEscapingSlashes])
                if owner.provider == .codex {
                    for (i,event) in chain.enumerated() {
                        let g=event.grant,prev=i==0 ? initial:chain[i-1].grant
                        guard let client=prev.oauthClientID,let old=prev.refreshToken,event.oldReference==PortableRotation.index(client:client,token:old),
                              let deadline=g.expires,let next=g.refreshToken,g.generation==prev.generation+1 else {throw GatewayError.conflict}
                        let value=["id_token":g.idToken ?? "","access_token":g.token,"refresh_token":next,"expired":iso.string(from:deadline),"account_id":owner.workspace ?? "","email":owner.email ?? ""]
                        let receipt=try JSONSerialization.data(withJSONObject:["value":value],options:[.sortedKeys,.withoutEscapingSlashes])
                        let f=p.authRoot.appendingPathComponent(".codex-refresh").appendingPathComponent(event.oldReference).appendingPathComponent("receipt")
                        if FileManager.default.fileExists(atPath:f.path),try bytes(f) != receipt {throw GatewayError.conflict}
                        receipts.append((f,receipt))
                    }
                }
            }
            let actual=try bytes(url);guard actual==original || actual==desired else {throw GatewayError.conflict}
            plans.append(Plan(file:url,base:original,desired:desired,receipts:receipts))
        }
        for plan in plans {
            for (url,data) in plan.receipts {
                let dir=url.deletingLastPathComponent();try GatewayDisk.privateDirectory(dir.deletingLastPathComponent());try GatewayDisk.privateDirectory(dir)
                if !FileManager.default.fileExists(atPath:url.path) {try GatewayDisk.write(data,to:url)}
                guard try bytes(url)==data else {throw GatewayError.conflict}
            }
            if try bytes(plan.file) != plan.desired {try Self.replaceOwned(plan.file,expected:plan.base,with:plan.desired,reader:bytes)}
        }
    }
    /// Recovery may have already exported a confirmed grant before a crash.
    /// Check the immutable archive and original history separately from that
    /// idempotent file reconciliation. Never replace a changed source database.
    public func verifyRecoveryArchive(in vault:GatewayVault,journal:GatewayHandoff.Journal) throws -> Archive {
        let actual = root.resolvingSymlinksInPath().standardizedFileURL
        guard journal.phase == .restoring,
              vault.isRehearsal ? actual.path.hasPrefix(vault.root.path+"/") : actual == Self.installedRoot.resolvingSymlinksInPath().standardizedFileURL else { throw GatewayError.blocked }
        let data = try GatewayDisk.read(vault.root.appendingPathComponent("stage/import.sealed"),max:220<<20)
        let archive = try JSONDecoder().decode(Archive.self,from:vault.unseal(data,purpose:"easy-stage-v2"))
        guard archive.revision == journal.originalRevision else { throw GatewayError.conflict }
        if let seal = journal.finalCopySeal {
            guard archive.contract == journal.stageContract, try vault.fingerprint(data) == seal,
                  (archive.history != nil) == FileManager.default.fileExists(atPath:actual.appendingPathComponent("usage-records/usage.db").path) else { throw GatewayError.conflict }
            if let copy = archive.history {
                guard try EasyHistory.verify(copy,in:vault)?.inboxResolved == true, try EasyHistory.matches(copy,inside:actual) else { throw GatewayError.conflict }
            }
        }
        return archive
    }
    static func replaceOwned(_ file:URL,expected:Data,with desired:Data,reader:(URL,Int)throws->Data) throws {
        let dir=file.deletingLastPathComponent(),privateFile=dir.appendingPathComponent(".ornetic-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:privateFile)}
        guard try reader(file,8<<20)==expected else {throw GatewayError.conflict}
        try GatewayDisk.write(desired,to:privateFile)
        guard copyfile(file.path,privateFile.path,nil,copyfile_flags_t(COPYFILE_SECURITY|COPYFILE_XATTR))==0 else {throw GatewayError.locked}
        let fd=open(privateFile.path,O_RDONLY|O_NOFOLLOW);guard fd>=0 else {throw GatewayError.locked};defer{close(fd)}
        guard fsync(fd)==0,try reader(file,8<<20)==expected,rename(privateFile.path,file.path)==0 else {throw GatewayError.conflict}
        try GatewayDisk.syncDir(dir)
    }

}

extension EasySource {
    /// Restore only two recorded root TOML booleans; preserve comments, newlines, unrelated fields and permissions.
    public func restoreStartupFlags(run:Bool,start:Bool) throws {
        let f=root.appendingPathComponent("config.toml"),orig=try bytes(f)
        let doc=try TOMLDocument(data:orig)
        let first=doc.sections.first(where:{!$0.path.isEmpty})?.headerRange.lowerBound ?? orig.count
        var prefix=String(decoding:orig.prefix(first),as:UTF8.self)
        for (k,v) in [("run-on-startup",run),("start-core-on-launch",start)] {
            guard case .bool=doc.root[k] else {throw GatewayError.conflict}
            let re=try NSRegularExpression(pattern:"(?m)^([ \\t]*"+k+"[ \\t]*=[ \\t]*)(?:true|false)([ \\t]*(?:#[^\\r\\n]*)?)(?=\\r?$)")
            let ns=NSRange(prefix.startIndex...,in:prefix)
            guard re.numberOfMatches(in:prefix,range:ns)==1 else {throw GatewayError.conflict}
            prefix=re.stringByReplacingMatches(in:prefix,range:ns,withTemplate:"$1"+String(v)+"$2")
        }
        let out=Data(prefix.utf8)+orig.dropFirst(first);if out != orig {try Self.replaceOwned(f,expected:orig,with:out,reader:bytes)}
    }
}
