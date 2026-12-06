import Foundation
import GatewayCore
import ProfileKit
import NIOHTTP1

/// An opaque job ID is not permission to try an arbitrary provider credential.
/// Bind it to the submitting client and account; a revoked or expired binding fails closed.
actor VideoJobs {
    struct Key: Hashable { let client: String, id: String }
    struct Job { let account: String, model: String, until: ContinuousClock.Instant }
    private var jobs: [Key:Job] = [:]
    func bind(client: String, id: String, account: String, model: String, seconds: Int, now: ContinuousClock.Instant = .now) {
        jobs = jobs.filter { $0.value.until > now }
        jobs[Key(client:client,id:id)] = Job(account:account,model:model,until:now.advanced(by:.seconds(seconds)))
    }
    func get(client: String, id: String, now: ContinuousClock.Instant = .now) -> Job? {
        let key = Key(client:client,id:id)
        guard let job = jobs[key], job.until > now else { jobs[key] = nil; return nil }
        return job
    }
}

extension GatewayApplication {
    static func safeJobID(_ s: String) -> Bool {
        (1...256).contains(s.utf8.count) && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }
    func readVideo(_ ex: Exchange, img: GatewayImage, client: GatewayClient, writer: Writer) async throws {
        let id = String(ex.path.dropFirst("/v1/videos/".count))
        guard Self.safeJobID(id), let job = await videoJobs.get(client:client.id,id:id),
              let a = img.accounts.first(where:{$0.id == job.account && $0.enabled && $0.provider == .xai}),
              client.pinnedAccount == nil || client.pinnedAccount == a.id,
              a.models?.contains(job.model) != false, let grant = img.grants[a.id], grant.kind == .apiKey, !grant.pending
        else { throw WireFailure.status(.notFound,"Unknown video job.") }
        let r = try await transport.send(url:"https://api.x.ai/v1/videos/"+id,method:"GET",headers:["authorization":"Bearer "+grant.token],payload:nil)
        let bytes = try await r.body.collect(upTo:2 << 20)
        guard (200..<300).contains(r.status.code) else { throw WireFailure.status(r.status,"The video provider refused the request.") }
        let data = Data(bytes.readableBytesView)
        guard try JSONValue.parse(data).objectValue != nil else { throw GatewayError.unavailable }
        await videoJobs.bind(client:client.id,id:id,account:a.id,model:job.model,seconds:img.videoLifetime)
        try await writer.send(.init(.ok,type:"application/json",data:data))
    }
    func createMedia(_ ex: Exchange, img: GatewayImage, client: GatewayClient, op: GatewayOperation, writer: Writer) async throws {
        guard ex.head.headers.first(name:"content-type")?.split(separator:";").first?.lowercased() == "application/json",
              var object = try JSONValue.parse(ex.data).objectValue else { throw GatewayError.unsupported }
        let image = op == .imageGenerate || op == .imageEdit
        let model = object["model"]?.stringValue ?? (image ? "gpt-image-2" : "grok-imagine-video")
        if image, ["gpt-image-1.5","gpt-image-2","gpt-image-2.5","gpt-image-2.5-flare","gpt-image-2.5-sunburst",
                   "gpt-image-2.6","gpt-image-2.6-flare","gpt-image-2.6-sunburst"].contains(model) {
            return try await directImage(ex,img:img,client:client,op:op,model:model,object:object,writer:writer)
        }
        guard object["stream"] == nil || object["stream"] == false else { throw GatewayError.unsupported }
        let videoModels = ["grok-imagine-video","grok-imagine-video-1.5","grok-imagine-video-1.5-lite"]
        let xaiImages = ["grok-imagine-image","grok-imagine-image-quality","grok-imagine-image-2.0"]
        guard image ? xaiImages.contains(model) : videoModels.contains(model) else { throw WireFailure.status(.badRequest,"Unsupported media model.") }
        if image {
            guard let prompt = object["prompt"]?.stringValue?.trimmingCharacters(in:.whitespacesAndNewlines), !prompt.isEmpty else {
                throw WireFailure.status(.badRequest,"A prompt is required.")
            }
            object["prompt"] = .string(prompt)
            guard op != .imageEdit || object["image"] != nil || object["images"] != nil else { throw WireFailure.status(.badRequest,"An image is required.") }
            // More size conversions and multipart image edits need independent fixtures.
            guard object["size"] == nil else { throw GatewayError.unsupported }
            object["response_format"] = object["response_format"] ?? "b64_json"
            object["aspect_ratio"] = object["aspect_ratio"] ?? "1:1"
            object["resolution"] = object["resolution"] ?? "1k"
        }
        object["model"] = .string(model)
        // Media creation can incur a charge. A lost acknowledgement never authorizes a replay.
        var eligible = img
        eligible.accounts = img.accounts.filter { $0.provider == .xai && img.grants[$0.id]?.kind == .apiKey }
        guard let a = await pool.next(eligible,operation:op,model:model,client:client,excluding:[]),
              let g = img.grants[a.id], !g.pending else { throw GatewayError.unavailable }
        let target = "https://api.x.ai" + op.rawValue
        let r = try await transport.send(url:target,method:"POST",headers:["content-type":"application/json","authorization":"Bearer "+g.token],payload:JSONValue.object(object).canonicalData)
        guard (200..<300).contains(r.status.code) else { throw WireFailure.status(r.status,"The media provider refused the request.") }
        let bytes = try await r.body.collect(upTo:24 << 20), data = Data(bytes.readableBytesView), parsed = try JSONValue.parse(data)
        if image {
            guard parsed["data"]?.arrayValue != nil else { throw GatewayError.unavailable }
        } else {
            guard let id = parsed["request_id"]?.stringValue ?? parsed["id"]?.stringValue, Self.safeJobID(id) else { throw GatewayError.unavailable }
            await videoJobs.bind(client:client.id,id:id,account:a.id,model:model,seconds:img.videoLifetime)
        }
        record(img,op:op.rawValue,account:a.id,model:model,status:Int(r.status.code),outcome:image ? "completed":"submitted",clientID:client.id)
        try await writer.send(.init(r.status,type:"application/json",data:data))
    }
}
