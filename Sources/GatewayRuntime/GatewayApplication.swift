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
typealias Writer = NIOAsyncChannelOutboundWriter<HTTPServerResponsePart>
struct Exchange: Sendable {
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
    init(vault: GatewayVault, transport: ProviderTransport, generation: String) {
        self.vault = vault; self.transport = transport; self.generation = generation
    }
    func write(_ reply: WireReply, to w: Writer) async throws {
        var h = reply.headers; h.add(name:"Content-Type",value:reply.type); h.add(name:"Content-Length",value:String(reply.body.count)); h.add(name:"Cache-Control",value:"no-store")
        try await w.write(.head(.init(version:.http1_1,status:reply.status,headers:h)))
        if !reply.body.isEmpty { try await w.write(.body(.byteBuffer(.init(bytes:reply.body)))) }; try await w.write(.end(nil))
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
            let m = Set(img.accounts.filter { $0.enabled && (client.pinnedAccount == nil || $0.id == client.pinnedAccount) }.flatMap { $0.models ?? [] })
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
            guard let models = a.models else { return WireReply(.serviceUnavailable,["error":"Models have not been reported."]) }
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
            try vault.change(img.revision) { $0.cooldowns[a.id] = nil }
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
    private func currentGrant(_ id:String,trial:TrialAdmission?) async throws -> GatewayGrant {
        let s=try vault.read()
        guard let g=s.grants[id],s.accounts.contains(where:{$0.id==id && $0.enabled}) else {throw GatewayError.unavailable}
        if let trial {
            guard try GatewayHandoff(vault).mode(generation:generation)?.id==trial.journal.id,!g.pending,
                  g.kind == .apiKey || (g.expires ?? .distantPast)>trial.journal.deadline.addingTimeInterval(60) else {throw GatewayError.blocked}
            return g
        }
        if g.pending {return try GatewayRotation(vault).recover(id)}
        if g.kind == .oauth,let expiry=g.expires,expiry < Date().addingTimeInterval(45) {
            return try await ProviderOAuth(vault:vault,transport:transport).renew(id)
        };return g
    }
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
        let candidates = await pool.candidates(img,operation:op,model:model,client:client)
        guard !candidates.isEmpty else { throw GatewayError.unavailable }
        let slot=try trial?.model(op:op,client:client,name:model,object:object)
        await counters.begin()
        do {
            let served=try await submit(ex,img:img,object:object,model:model,op:op,candidates:candidates,writer:writer,trial:trial,clientID:client.id)
            if let trial,let slot {
                guard let served else {throw GatewayError.unavailable}
                try trial.handoff.observedModel(trial.journal.id,slot:slot,receipt:.init(accountIndex:served.index,operation:op.rawValue,model:model,
                    clientID:client.id,generation:generation,effort:object["reasoning"]?["effort"]?.stringValue))
            }
            await counters.end()
        } catch { await counters.end(); throw error }
    }
    private func submit(_ ex: Exchange,img: GatewayImage,object: [String:JSONValue],model: String,op: GatewayOperation,candidates: [GatewayAccount],writer: Writer,trial:TrialAdmission?,clientID:String) async throws -> GatewayAccount? {
        for (n,a) in candidates.enumerated() {
            try Task.checkCancellation()
            let g=try await currentGrant(a.id,trial:trial)
            if let trial,trial.journal.trial.accounts[a.index] != a.provider {throw GatewayError.blocked}
            var headers = ["content-type":"application/json", "accept":"application/json, text/event-stream"]
            var body = object
            let target: String
            switch a.provider {
            case .claude:
                target = "https://api.anthropic.com" + op.rawValue + (ex.url.queryItems?.contains(URLQueryItem(name:"beta",value:"true")) == true ? "?beta=true" : "")
                headers["anthropic-version"] = ex.head.headers.first(name:"anthropic-version") ?? "2023-06-01"
                headers["anthropic-beta"] = ex.head.headers.first(name:"anthropic-beta")
                if g.kind == .apiKey { headers["x-api-key"] = g.token } else { headers["authorization"] = "Bearer " + g.token }
            case .codex where g.kind == .oauth:
                target = "https://chatgpt.com/backend-api/codex" + String(op.rawValue.dropFirst(3))
                headers["authorization"] = "Bearer " + g.token; headers["chatgpt-account-id"] = a.workspace
                if op == .responses { body["store"] = false; body["stream"] = true; if body["instructions"] == nil { body["instructions"] = "" } }
            case .codex, .openai: target = "https://api.openai.com" + op.rawValue; headers["authorization"] = "Bearer " + g.token
            case .xai: target = "https://api.x.ai" + op.rawValue; headers["authorization"] = "Bearer " + g.token
            default: throw GatewayError.unsupported
            }
            let r: HTTPClientResponse
            do { r = try await transport.send(url:target,method:"POST",headers:headers,payload:JSONValue.object(body).canonicalData) }
            catch { record(img,op:op.rawValue,account:a.id,model:model,status:502,outcome:"upstream unavailable"); throw error }
            if r.status == .tooManyRequests {
                let seconds = min(3600,max(1,Int(r.headers.first(name:"retry-after") ?? "") ?? 30))
                if trial == nil, !(a.disableCooling ?? img.disableCooling ?? false) {
                    _ = try? vault.change { s in
                        guard let account = s.accounts.first(where: { $0.id == a.id }),
                              !(account.disableCooling ?? s.disableCooling ?? false) else { return }
                        s.cooldowns[a.id] = Date().addingTimeInterval(TimeInterval(seconds))
                    }
                }
                if trial == nil, n + 1 < candidates.count { continue }
            }
            guard (200..<300).contains(r.status.code) else {
                if trial != nil {throw GatewayError.unavailable}
                record(img,op:op.rawValue,account:a.id,model:model,status:Int(r.status.code),outcome:"refused")
                try await write(WireReply(r.status, ["error":["type":"upstream_error","message":.string("The provider refused the request (HTTP \(r.status.code)).")]]),to:writer); return nil
            }
            let type = r.headers.first(name:"content-type") ?? "application/json"
            if type.lowercased().hasPrefix("text/event-stream"), object["stream"]?.boolValue == true {
                var h = HTTPHeaders(); h.add(name:"content-type",value:"text/event-stream"); h.add(name:"cache-control",value:"no-cache"); h.add(name:"transfer-encoding",value:"chunked")
                try await writer.write(.head(.init(version:.http1_1,status:r.status,headers:h)))
                var events = EventStreamEvidence(operation:op)
                do {
                    for try await chunk in r.body {
                        try Task.checkCancellation();events.feed(chunk.readableBytesView)
                        guard !events.invalid,trial == nil || (!events.usedTool && !events.modelChanged && (events.reportedModel ?? model)==model
                            && (!events.terminal || events.reportedModel==model)) else {throw GatewayError.invalid}
                        try await writer.write(.body(.byteBuffer(chunk)))
                        if events.terminal || events.failed {break}
                    }
                    guard events.terminal, !events.failed else { throw GatewayError.unavailable }
                    try await writer.write(.end(nil)); record(img,op:op.rawValue,account:a.id,model:model,status:200,outcome:"completed",meter:events.meter,clientID:clientID); return a
                } catch {
                    if events.terminal && !events.failed && !events.invalid && (trial == nil || (!events.usedTool && !events.modelChanged && events.reportedModel==model)) {
                        record(img,op:op.rawValue,account:a.id,model:model,status:200,outcome:"terminal received",meter:events.meter,clientID:clientID);throw StreamInterrupted()
                    }
                    record(img,op:op.rawValue,account:a.id,model:model,status:Task.isCancelled ? 499 : 502,outcome:"interrupted")
                    // A second HTTP head, terminal success, or a replay here would corrupt the conversation.
                    throw StreamInterrupted()
                }
            }
            let chunk = try await r.body.collect(upTo:24 << 20); var payload = Data(chunk.readableBytesView)
            if type.lowercased().hasPrefix("text/event-stream") {
                var final: JSONValue?
                for line in String(decoding:payload,as:UTF8.self).components(separatedBy:"\n") where line.hasPrefix("data:") {
                    if let event = try? JSONValue.parse(Data(line.dropFirst(5).utf8)), event["type"]?.stringValue == "response.completed" { final = event["response"] }
                }
                guard let final else { throw GatewayError.unavailable }; payload = final.canonicalData
            } else { guard (try? JSONValue.parse(payload).objectValue) != nil else { throw GatewayError.unavailable } }
            let parsed=try JSONValue.parse(payload)
            switch op {
            case .messages: guard parsed["type"]?.stringValue=="message",parsed["stop_reason"]?.stringValue != nil,parsed["content"]?.arrayValue != nil else {throw GatewayError.unavailable}
            case .responses: guard parsed["status"]?.stringValue=="completed",parsed["output"]?.arrayValue != nil else {throw GatewayError.unavailable}
            case .countTokens: guard case .int = parsed["input_tokens"] else {throw GatewayError.unavailable}
            case .compact: guard parsed["output"]?.arrayValue != nil else {throw GatewayError.unavailable}
            case .completions: guard parsed["choices"]?.arrayValue != nil else {throw GatewayError.unavailable}
            }
            if trial != nil {
                guard parsed["model"]?.stringValue==model, !EventStreamEvidence.includesTool(parsed)
                else {throw GatewayError.blocked}
            }
            try await write(WireReply(r.status,type:"application/json",data:payload),to:writer)
            var meter=GatewayMeter();meter.merge(parsed["usage"]);record(img,op:op.rawValue,account:a.id,model:model,status:Int(r.status.code),outcome:"completed",meter:meter,clientID:clientID); return a
        }
        throw GatewayError.unavailable
    }
}
struct StreamInterrupted: Error {}
actor RuntimeCounters {
    private(set) var active = 0
    func begin() { active += 1 }
    func end() { active -= 1 }
}
