import Foundation
import NIOCore
import NIOHTTP1
import AsyncHTTPClient
import GatewayCore
import ProfileKit

struct WireReply: Sendable {
    var status: HTTPResponseStatus
    var type: String
    var headers:HTTPHeaders = [:]
    var body: Data
    init(_ status: HTTPResponseStatus, _ value: JSONValue) { self.status = status; type = "application/json"; body = value.canonicalData }
    init<T: Encodable>(_ value: T) throws { status = .ok; type = "application/json"; body = try JSONEncoder().encode(value) }
    init(_ status: HTTPResponseStatus, type: String, data: Data) { self.status = status; self.type = type; self.body = data }
}
enum WireFailure: Error { case status(HTTPResponseStatus, String) }
struct Exchange: Sendable {
    let id = UUID().uuidString.lowercased()
    let head: HTTPRequestHead, data: Data
    let url: URLComponents
    init(head: HTTPRequestHead, data: Data) throws {
        guard head.uri.hasPrefix("/"), !head.uri.hasPrefix("//"), let u = URLComponents(string:head.uri), u.host == nil, u.fragment == nil else { throw GatewayError.invalid }
        self.head = head; self.data = data; url = u
    }
    var path: String { url.path }
    var method: String { head.method.rawValue }
    func key(model: Bool) throws -> String {
        let all = head.headers["authorization"], x = model ? head.headers["x-api-key"] : head.headers["x-management-key"]
        guard all.count <= 1, x.count <= 1 else { throw GatewayError.unauthorized }
        var bearer: String?
        if let a = all.first {
            guard a.lowercased().hasPrefix("bearer ") else { throw GatewayError.unauthorized }; bearer = String(a.dropFirst(7))
        }
        guard let key = bearer ?? x.first, !key.isEmpty, key.utf8.count <= 4096, x.first == nil || bearer == nil || x.first == bearer else { throw GatewayError.unauthorized }; return key
    }
}
struct GatewayApplication: Sendable {
    let vault: GatewayVault, transport: ProviderTransport, pool = GatewayPool()
    let generation: String
    let counters = RuntimeCounters()
    let quotaScores = QuotaScoreCache()
    let authRefresher = AuthRefreshGate()
    init(vault: GatewayVault, transport: ProviderTransport, generation: String) {
        self.vault = vault; self.transport = transport; self.generation = generation
    }

    static let defaultClaudeModels = [
        "claude-fable-5-2", "claude-fable-5-1", "claude-fable-5",
        "claude-opus-5-6", "claude-sonnet-5-6",
        "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5",
        "claude-opus-5", "claude-sonnet-5",
        "claude-opus-4-6", "claude-sonnet-4-6", "claude-haiku-4-5-20251001"
    ]
    static let defaultCodexModels = [
        "gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra",
        "gpt-6.1-terra", "gpt-6.1-sol",
        "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
        "gpt-5.4", "gpt-5.3-codex", "gpt-5.2-codex", "gpt-5.1-codex-max", "gpt-5.1-codex", "gpt-5-codex"
    ]

    static func reportedModels(for account: GatewayAccount, catalog: [String: [String]]? = nil) -> [String]? {
        if let explicit = account.models {
            return explicit
        }
        if let cached = catalog?[account.provider.rawValue], !cached.isEmpty {
            return cached
        }
        switch account.provider {
        case .claude: return defaultClaudeModels
        case .codex: return defaultCodexModels
        default: return nil
        }
    }

    static func sanitizeHeader(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 512,
              !value.contains("\r"), !value.contains("\n"), !value.utf8.contains(0) else { return nil }
        return value
    }

    static func codexClientHeaders(from head: HTTPRequestHead) -> [String: String] {
        var out: [String: String] = [:]
        for name in ["originator", "user-agent", "openai-beta", "session_id", "version", "conversation_id", "x-codex-turn-metadata", "x-codex-turn-state"] {
            if let v = sanitizeHeader(head.headers.first(name: name)) { out[name] = v }
        }
        if out["originator"] == nil { out["originator"] = "codex_cli_rs" }
        if out["user-agent"] == nil { out["user-agent"] = "codex_cli_rs/0.172.0 (Mac OS; arm64)" }
        return out
    }
    func write(_ reply: WireReply, to w: Writer) async throws {
        try await w.send(reply)
    }
    // Authenticate uploads at the head. route() checks the current vault again at
    // dispatch, so a key revoked while a slow client is uploading cannot be used.
    func authorizeBody(_ ex: Exchange, image: GatewayImage) throws {
        if ex.path.hasPrefix("/v0/management/") || ex.path.hasPrefix("/v8/management/") {
            let key = try ex.key(model:false)
            guard image.management.contains(where:{$0.accepts(key)}) else { throw GatewayError.unauthorized }
        } else {
            let key = try ex.key(model:true)
            guard image.clients.contains(where:{$0.enabled && $0.verifier.accepts(key)}) else { throw GatewayError.unauthorized }
        }
    }
    func failCurrentTrial() {
        let handoff = GatewayHandoff(vault)
        if let journal = try? handoff.mode(generation:generation) { handoff.failTrial(journal.id,generation:generation) }
    }
    func handle(_ ex: Exchange, to writer: Writer) async throws {
        let h=GatewayHandoff(vault)
        let trial=try h.mode(generation:generation).map{ TrialAdmission(journal:$0,handoff:h,generation:generation) }
        do {try await route(ex,to:writer,trial:trial)} catch {
            if let trial {h.failTrial(trial.journal.id,generation:generation)}
            throw error
        }
    }
    private func route(_ ex:Exchange,to writer:Writer,trial:TrialAdmission?) async throws {
        let img = try vault.read()
        if ex.path.hasPrefix("/v0/management/") || ex.path.hasPrefix("/v8/management/") {
            let key = try ex.key(model:false)
            guard img.management.contains(where:{ $0.accepts(key) }) else { throw GatewayError.unauthorized }
            var reply=try await management(ex,img:img,trial:trial);reply.headers.replaceOrAdd(name:"X-CPA-SERVER-ID",value:img.instance);try await write(reply,to:writer);return
        }
        let key = try ex.key(model:true)
        guard let client = img.clients.first(where:{ $0.enabled && $0.verifier.accepts(key) }) else { throw GatewayError.unauthorized }
        if ex.method == "GET" && ex.path == "/v1/models" {
            guard trial == nil else {throw GatewayError.blocked}
            var m = Set<String>()
            for a in img.accounts where a.enabled && (client.pinnedAccount == nil || a.id == client.pinnedAccount) {
                if let models = Self.reportedModels(for: a, catalog: img.catalogModels) {
                    m.formUnion(models)
                }
            }
            let ids = m.union(img.aliases.filter { m.contains($0.value.model) }.keys).sorted()
            try await write(WireReply(.ok,["object":"list","data":.array(ids.map { ["id":.string($0),"object":"model","owned_by":"ornetic"] })]),to:writer); return
        }
        guard ex.method == "POST", let op = GatewayOperation(rawValue:ex.path) else { throw WireFailure.status(.notFound,"Unknown route.") }
        try await model(ex,img:img,client:client,op:op,writer:writer,trial:trial)
    }
    func management(_ ex: Exchange, img: GatewayImage,trial:TrialAdmission?) async throws -> WireReply {
        if trial != nil && !ex.path.hasPrefix("/v0/management/") {throw GatewayError.blocked}
        switch (ex.method, ex.path) {
        case ("GET","/v0/management/auth-files"), ("GET","/v8/management/credentials"):
            if let trial {
                guard Dictionary(uniqueKeysWithValues:img.accounts.filter(\.enabled).map{($0.index,$0.provider)}) == trial.journal.trial.accounts else {throw GatewayError.blocked}
                try trial.admit(.limits,"list");try trial.observed(.limits,"list")
            }
            return try WireReply(HubAccountList(img.accounts))
        case ("GET","/v0/management/auth-files/models"), ("GET","/v8/management/credentials/models"):
            let names = ex.url.queryItems?.filter { $0.name == "name" } ?? []
            guard names.count == 1, let a = img.accounts.first(where:{ $0.id == names[0].value }) else { throw WireFailure.status(.notFound,"Unknown account.") }
            if let trial {guard trial.journal.trial.accounts[a.index]==a.provider else {throw GatewayError.blocked};try trial.admit(.limits,"models:"+a.index)}
            guard let models = Self.reportedModels(for: a, catalog: img.catalogModels) else { return WireReply(.serviceUnavailable,["error":"Models have not been reported."]) }
            return WireReply(.ok,["models":.array(models.map { ["id":.string($0)] })])
        case ("GET","/v8/management/config"),("GET","/v8/management/config.yaml"):
            let doc=try V8Document(img)
            var r=ex.path.hasSuffix(".yaml") ? WireReply(.ok,type:"application/yaml",data:Data(doc.yaml.utf8)):WireReply(.ok,doc.value)
            r.headers.add(name:"ETag",value:doc.etag);return r
        case ("PUT","/v8/management/config"),("PATCH","/v8/management/config"),("PUT","/v8/management/config.yaml"):
            let old=try V8Document(img)
            if let tag=ex.head.headers.first(name:"if-match"),tag != old.etag && tag != "*" {throw WireFailure.status(.preconditionFailed,"The configuration changed. Read it again; your draft was not applied.")}
            let yaml=ex.path.hasSuffix(".yaml") ? String(data:ex.data,encoding:.utf8):nil
            let update=try yaml.map(V8Document.parse) ?? JSONValue.parse(ex.data)
            let next=ex.method=="PATCH" ? V8Document.merge(old.value,update):update
            let saved=try vault.change(img.revision){try V8Document.apply(next,yaml:yaml,to:&$0)}
            var result=WireReply(.ok,["status":"ok","config-version":8,"server-id":.string(saved.instance)])
            result.headers.add(name:"ETag",value:try V8Document(saved).etag);return result
        case ("GET","/v8/management/server/server-id"):
            return WireReply(.ok,["server-id":.string(img.instance),"config-version":8,"status":"ok"])
        case ("GET","/v8/management/observability/requests/in-flight"):
            return WireReply(.ok,["in_flight":.int(Int64(await counters.active))])
        case ("POST","/v0/management/reset-quota"), ("POST","/v8/management/routing/cooldown/reset"):
            guard trial == nil, let idx = try JSONValue.parse(ex.data)["auth_index"]?.stringValue,
                  let a = img.accounts.first(where:{ $0.index == idx && $0.enabled }) else { throw GatewayError.invalid }
            try vault.change(img.revision) { $0.clearCooldowns(for: a.id) }
            return WireReply(.ok,["status":"ok","auth_index":.string(idx)])
        case ("POST","/v0/management/api-call"), ("POST","/v8/management/requests/api-call"):
            let call = try JSONDecoder().decode(HubProxyCall.self,from:ex.data)
            guard let a = img.accounts.first(where:{ $0.index == call.auth_index }), img.grants[a.id] != nil else { throw GatewayError.unavailable }
            let op = try HubOperation.validate(call,for:a)
            let receipt=try trial?.permit(op,account:a)
            let grant=try await currentGrant(a.id,trial:trial)
            let headers = HubOperation.headers(account:a,token:grant.token,requested:call.header ?? [:])
            let remote = try await transport.send(url:call.url,method:call.method,headers:headers,payload:call.data.map { Data($0.utf8) })
            let body = try await remote.body.collect(upTo:2 << 20)
            if let trial,let receipt,op == .usage {
                guard remote.status.code / 100 == 2,trial.quotaIsFresh(Data(body.readableBytesView),for:a.provider) else {throw GatewayError.unavailable}
                try trial.observed(.limits,receipt)
            }
            record(img,op:"hub." + String(describing:op),account:a.id,model:nil,status:Int(remote.status.code),outcome:remote.status.code / 100 == 2 ? "received" : "refused")
            return WireReply(.ok,["status_code":.int(Int64(remote.status.code)),"body":.string(String(decoding:body.readableBytesView,as:UTF8.self))])
        default: throw WireFailure.status(.notFound,"Unknown management operation.")
        }
    }
    func currentGrant(_ id:String,trial:TrialAdmission?) async throws -> GatewayGrant {
        let s=try vault.read()
        guard let g=s.grants[id],s.accounts.contains(where:{$0.id==id && $0.enabled}) else {throw GatewayError.unavailable}
        if let trial {
            guard try GatewayHandoff(vault).mode(generation:generation)?.id==trial.journal.id,!g.pending,
                  g.kind == .apiKey || (g.expires ?? .distantPast)>trial.journal.deadline.addingTimeInterval(60) else {throw GatewayError.blocked}
            return g
        }
        return try await ProviderOAuth(vault: vault, transport: transport).usableGrant(id, grant: g)
    }
    private struct AccountUnavailable: Error {}

    func record(_ img: GatewayImage, op: String, account: String?, model: String?, status: Int, outcome: String,meter:GatewayMeter?=nil,clientID:String?=nil) {
        guard img.usage else { return }
        var row=GatewayReceipt(operation:op,account:account,model:model,status:status,outcome:outcome,generation:generation)
        row.meter=meter?.reported==true ? meter:nil;row.clientID=clientID;row.instance=img.instance
        try? GatewayRecords(vault).append(row)
    }
    func model(_ ex: Exchange, img: GatewayImage, client: GatewayClient, op: GatewayOperation, writer: Writer,trial:TrialAdmission?) async throws {
        guard var object = try JSONValue.parse(ex.data).objectValue, let original = object["model"]?.stringValue, !original.isEmpty else { throw GatewayError.invalid }
        let alias = img.aliases[original], model = alias?.model ?? original
        object["model"] = .string(model)
        if let effort = alias?.effort, op == .responses { var reasoning = object["reasoning"]?.objectValue ?? [:]; reasoning["effort"] = .string(effort); object["reasoning"] = .object(reasoning) }
        let slot=try trial?.model(op:op,client:client,name:model,object:object)
        await counters.begin()
        do {
            let served=try await submit(ex,img:img,object:object,model:model,aliasName:original,op:op,client:client,writer:writer,trial:trial)
            if let trial,let slot {
                guard let served else {throw GatewayError.unavailable}
                try trial.handoff.observedModel(trial.journal.id,slot:slot,receipt:.init(accountIndex:served.index,operation:op.rawValue,model:model,
                    clientID:client.id,generation:generation,effort:object["reasoning"]?["effort"]?.stringValue))
            }
            await counters.end()
        } catch { await counters.end(); throw error }
    }
    private func submit(_ ex: Exchange, img: GatewayImage, object: [String:JSONValue], model: String, aliasName: String,
                        op: GatewayOperation, client: GatewayClient, writer: Writer, trial: TrialAdmission?) async throws -> GatewayAccount? {
        var last: (refusal: ModelRefusal, account: GatewayAccount)?
        var routing = img
        let rawHeaders = Dictionary(ex.head.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        let sessionKey = trial == nil ? GatewayOperation.sessionKey(headers: rawHeaders, body: object, clientID: client.id, operation: op) : nil
        let utilization = (trial == nil && img.policy == .leastUsed) ? await quotaScores.current(vault: vault) : [:]
        var authFailed = Set<String>()
        rounds: for _ in 0...(trial == nil ? img.retryRounds ?? 0 : 0) {
            var tried = Set<String>()
            while true {
                try Task.checkCancellation()
                if last != nil || !authFailed.isEmpty {
                    // A replay is a new dispatch. Observe revoked keys, routing edits and a new handoff.
                    routing = try vault.read()
                    guard try GatewayHandoff(vault).mode(generation:generation) == nil,
                          routing.clients.contains(client), routing.retryRounds == img.retryRounds,
                          routing.retryAccountLimit == img.retryAccountLimit, routing.policy == img.policy,
                          routing.disableCooling == img.disableCooling, routing.accounts == img.accounts,
                          routing.aliases == img.aliases else { break rounds }
                }
                guard let account = await pool.next(routing,operation:op,model:model,client:client,excluding:tried.union(authFailed),
                                                    sessionKey:sessionKey,utilization:utilization) else { break }
                tried.insert(account.id)
                do {
                    try await attempt(ex,img:routing,object:object,model:model,op:op,account:account,usageAlias:aliasName,
                                      writer:writer,trial:trial,clientID:client.id)
                    return account
                } catch is AccountUnavailable {
                    // This account never received the model request. Revalidate the route
                    // and let the pool apply pinning and the configured attempt limit.
                    authFailed.insert(account.id)
                } catch let refusal as ModelRefusal {
                    if trial != nil { throw GatewayError.unavailable }
                    last = (refusal,account)
                    if refusal.statusCode == 401 { authFailed.insert(account.id) }
                    if !refusal.retryable { break rounds }
                }
            }
            if tried.isEmpty { break }
        }
        guard let last else { throw GatewayError.unavailable }
        record(img,op:op.rawValue,account:last.account.id,model:model,status:Int(last.refusal.reply.status.code),outcome:"refused",clientID:client.id)
        try await write(last.refusal.reply,to:writer)
        return nil
    }
    private func attempt(_ ex: Exchange,img: GatewayImage,object: [String:JSONValue],model: String,op: GatewayOperation,account a: GatewayAccount,usageAlias: String,writer: Writer,trial:TrialAdmission?,clientID:String,allowAuthRefresh:Bool=true) async throws {
        try Task.checkCancellation()
        let g: GatewayGrant
        do { g = try await currentGrant(a.id, trial: trial) }
        catch {
            try Task.checkCancellation()
            guard trial == nil else { throw error }
            throw AccountUnavailable()
        }
        try Task.checkCancellation()
        if let trial,trial.journal.trial.accounts[a.index] != a.provider {throw GatewayError.blocked}
        var headers = ["content-type":"application/json", "accept":"application/json, text/event-stream"]
        var body = object
        let target: String
        switch a.provider {
        case .claude:
            let wantBeta = ex.url.queryItems?.contains(URLQueryItem(name:"beta",value:"true")) == true || g.kind == .oauth
            target = "https://api.anthropic.com" + op.rawValue + (wantBeta ? "?beta=true" : "")
            headers["anthropic-version"] = Self.sanitizeHeader(ex.head.headers.first(name:"anthropic-version")) ?? "2023-06-01"
            var betas = ex.head.headers["anthropic-beta"]
                .flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
                .filter { !$0.isEmpty && !$0.contains("\r") && !$0.contains("\n") }
            if g.kind == .oauth, !betas.contains("oauth-2025-04-20") {
                betas.append("oauth-2025-04-20")
            }
            var seen = Set<String>()
            let uniqueBetas = betas.filter { seen.insert($0).inserted }
            if !uniqueBetas.isEmpty { headers["anthropic-beta"] = uniqueBetas.joined(separator: ",") }
            if let ua = Self.sanitizeHeader(ex.head.headers.first(name: "user-agent")) {
                headers["user-agent"] = ua
            } else if g.kind == .oauth {
                headers["user-agent"] = "claude-cli/2.1.332 (external, cli)"
            }
            if let xApp = Self.sanitizeHeader(ex.head.headers.first(name: "x-app")) {
                headers["x-app"] = xApp
            } else if g.kind == .oauth {
                headers["x-app"] = "cli"
            }
            if let browser = Self.sanitizeHeader(ex.head.headers.first(name: "anthropic-dangerous-direct-browser-access")) {
                headers["anthropic-dangerous-direct-browser-access"] = browser
            }
            for (name, value) in ex.head.headers where name.lowercased().hasPrefix("x-stainless-") {
                if let clean = Self.sanitizeHeader(value) { headers[name.lowercased()] = clean }
            }
            if g.kind == .apiKey { headers["x-api-key"] = g.token } else { headers["authorization"] = "Bearer " + g.token }
        case .codex where g.kind == .oauth:
            target = "https://chatgpt.com/backend-api/codex" + String(op.rawValue.dropFirst(3))
            for (k, v) in Self.codexClientHeaders(from: ex.head) { headers[k] = v }
            headers["authorization"] = "Bearer " + g.token
            headers["chatgpt-account-id"] = a.workspace
            if op == .responses { body["store"] = false; body["stream"] = true; if body["instructions"] == nil { body["instructions"] = "" } }
        case .codex, .openai: target = "https://api.openai.com" + op.rawValue; headers["authorization"] = "Bearer " + g.token
        case .xai: target = "https://api.x.ai" + op.rawValue; headers["authorization"] = "Bearer " + g.token
        default: throw GatewayError.unsupported
        }
        let r: HTTPClientResponse
        do { r = try await transport.send(url:target,method:"POST",headers:headers,payload:JSONValue.object(body).canonicalData) }
        catch { record(img,op:op.rawValue,account:a.id,model:model,status:502,outcome:"upstream unavailable",clientID:clientID); throw error }
        guard (200..<300).contains(r.status.code) else {
            if trial != nil { throw GatewayError.unavailable }
            let refusal = await ModelRefusal(response:r, provider:a.provider,
                                             immediateFailover:a.disableCooling ?? img.disableCooling ?? false)
            let code = refusal.statusCode
            if allowAuthRefresh, trial == nil, refusal.shouldAttemptRefresh,
               g.kind == .oauth, [.claude, .codex].contains(a.provider), !g.pending,
               g.refreshToken != nil, g.oauthClientID != nil {
                if let renewed = await authRefresher.renew(accountID: a.id, failedGrant: g, vault: vault, transport: transport),
                   renewed.generation != g.generation || renewed.token != g.token {
                    try await attempt(ex, img: img, object: object, model: model, op: op, account: a, usageAlias: usageAlias,
                                      writer: writer, trial: trial, clientID: clientID, allowAuthRefresh: false)
                    return
                }
            }
            let shouldCool = refusal.retryable && (code == 429 || code == 503 || code == 529 || code == 401)
            if shouldCool, !(a.disableCooling ?? img.disableCooling ?? false) {
                let seconds: Int
                if code == 429 {
                    seconds = min(3600, max(1, Int(refusal.retryAfterSeconds ?? 30)))
                } else if code == 401 {
                    seconds = refusal.isPermanentAuthFailure ? 300 : 60
                } else {
                    seconds = min(60, max(5, Int(refusal.retryAfterSeconds ?? 15)))
                }
                let until = Date().addingTimeInterval(TimeInterval(seconds))
                _ = try? vault.change { s in
                    guard let account = s.accounts.first(where: { $0.id == a.id }),
                          !(account.disableCooling ?? s.disableCooling ?? false) else { return }
                    if code != 401 && s.isModelLevelCoolingEnabled {
                        var map = s.modelCooldowns ?? [:]
                        var perAccount = map[a.id] ?? [:]
                        perAccount[model] = until
                        map[a.id] = perAccount
                        s.modelCooldowns = map
                    } else {
                        s.cooldowns[a.id] = until
                    }
                }
            }
            throw refusal
        }
        let rawType = r.headers.first(name:"content-type")?.lowercased() ?? ""
        let isSSE = rawType.hasPrefix("text/event-stream") || (rawType.isEmpty && (body["stream"]?.boolValue == true || (a.provider == .codex && g.kind == .oauth && op == .responses)))
        if isSSE, object["stream"]?.boolValue == true {
            let codec = try await writer.beginEvents(status:r.status)
            var events = EventStreamEvidence(operation:op)
            do {
                for try await chunk in r.body {
                    try Task.checkCancellation(); events.feed(chunk.readableBytesView)
                    if trial != nil {
                        guard !events.invalid, !events.usedTool, !events.modelChanged,
                              (events.reportedModel ?? model) == model,
                              (!events.terminal || events.reportedModel == model) else { throw GatewayError.invalid }
                    }
                    try await writer.event(chunk,codec:codec)
                    if (trial != nil || op == .messages), events.terminal || events.failed { break }
                }
                if trial != nil {
                    guard events.terminal, !events.failed else { throw GatewayError.unavailable }
                }
                // A Claude stream may end without EOF, or truncate after a tool delta.
                // Never count a partial answer as completed or retry it on another account.
                if op == .messages && !events.terminal && !events.failed { throw StreamInterrupted() }
                try await writer.endEvents(codec)
                record(img,op:op.rawValue,account:a.id,model:model,status:200,outcome:events.failed ? "error" : "completed",meter:events.meter,clientID:clientID)
                return
            } catch {
                if events.terminal && !events.failed && !events.invalid && (trial == nil || (!events.usedTool && !events.modelChanged && events.reportedModel==model)) {
                    record(img,op:op.rawValue,account:a.id,model:model,status:200,outcome:"terminal received",meter:events.meter,clientID:clientID);throw StreamInterrupted()
                }
                record(img,op:op.rawValue,account:a.id,model:model,status:Task.isCancelled ? 499 : 502,outcome:"interrupted",meter:events.meter,clientID:clientID)
                throw StreamInterrupted()
            }
        }
        let chunk = try await r.body.collect(upTo:24 << 20); var payload = Data(chunk.readableBytesView)
        if isSSE {
            var final: JSONValue?
            for line in String(decoding:payload,as:UTF8.self).components(separatedBy:"\n") where line.hasPrefix("data:") {
                if let event = try? JSONValue.parse(Data(line.dropFirst(5).utf8)),
                   ["response.completed", "response.done"].contains(event["type"]?.stringValue ?? "") {
                    final = event["response"]
                }
            }
            guard let final else { throw GatewayError.unavailable }; payload = final.canonicalData
        } else { guard (try? JSONValue.parse(payload).objectValue) != nil else { throw GatewayError.unavailable } }
        let parsed=try JSONValue.parse(payload)
        if trial != nil {
            switch op {
            case .messages: guard parsed["type"]?.stringValue=="message",parsed["stop_reason"]?.stringValue != nil,parsed["content"]?.arrayValue != nil else {throw GatewayError.unavailable}
            case .responses: guard parsed["status"]?.stringValue=="completed",parsed["output"]?.arrayValue != nil else {throw GatewayError.unavailable}
            case .countTokens: guard case .int = parsed["input_tokens"] else {throw GatewayError.unavailable}
            case .compact: guard parsed["output"]?.arrayValue != nil else {throw GatewayError.unavailable}
            case .completions: guard parsed["choices"]?.arrayValue != nil else {throw GatewayError.unavailable}
            }
            guard parsed["model"]?.stringValue==model, !EventStreamEvidence.includesTool(parsed)
            else {throw GatewayError.blocked}
        }
        var meter = GatewayMeter(); meter.merge(parsed["usage"])
        try await write(WireReply(r.status,type:"application/json",data:payload),to:writer)
        record(img,op:op.rawValue,account:a.id,model:model,status:Int(r.status.code),outcome:"completed",meter:meter,clientID:clientID)
    }
}
struct StreamInterrupted: Error {}
actor RuntimeCounters {
    private(set) var active = 0
    func begin() { active += 1 }
    func end() { active -= 1 }
}
actor QuotaScoreCache {
    private var scores: [String: Double] = [:]
    private var loadedAt: Date = .distantPast
    func current(vault: GatewayVault, now: Date = Date()) -> [String: Double] {
        if now.timeIntervalSince(loadedAt) < 5 { return scores }
        loadedAt = now
        scores = AccountQuota.utilizationMap(from: vault.loadQuotas(), now: now)
        return scores
    }
}
actor AuthRefreshGate {
    private var inFlight: [String: Task<GatewayGrant?, Never>] = [:]
    private var lastAttempt: [String: (generation: Int, at: Date)] = [:]
    func renew(accountID: String, failedGrant: GatewayGrant, vault: GatewayVault, transport: ProviderTransport, now: Date = Date()) async -> GatewayGrant? {
        let failedGeneration = failedGrant.generation
        if let current = try? vault.read().grants[accountID], !current.pending, current != failedGrant {
            return current
        }
        if let task = inFlight[accountID] {
            return await task.value
        }
        if let prev = lastAttempt[accountID], prev.generation == failedGeneration, now.timeIntervalSince(prev.at) < 60 {
            return nil
        }
        lastAttempt[accountID] = (failedGeneration, now)
        let task = Task<GatewayGrant?, Never> {
            guard let oauth = try? ProviderOAuth(vault: vault, transport: transport) else { return nil }
            return try? await oauth.renew(accountID, observed: failedGrant)
        }
        inFlight[accountID] = task
        let result = await task.value
        inFlight[accountID] = nil
        return result
    }
}
