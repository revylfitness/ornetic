import Foundation
import NIOCore
import GatewayCore
import ProfileKit

extension GatewayApplication {
    /// The pinned provider sends dedicated image requests directly to its image
    /// endpoints. A submitted image can cost money: never replay a refused or interrupted call.
    func directImage(_ ex:Exchange, img:GatewayImage, client:GatewayClient, op:GatewayOperation,
                     model:String, object:[String:JSONValue], writer:Writer) async throws {
        guard let prompt=object["prompt"]?.stringValue, !prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              object["stream"] == nil || object["stream"]?.boolValue != nil else { throw GatewayError.invalid }
        if op == .imageEdit {
            guard let refs=object["images"]?.arrayValue, !refs.isEmpty, refs.allSatisfy({ $0["image_url"]?.stringValue?.isEmpty == false })
            else { throw WireFailure.status(.badRequest,"An image is required.") }
        }
        let stream=object["stream"] == true
        var body=object; body["model"] = .string(model); if !stream { body["stream"]=nil }
        var route=img
        route.accounts=img.accounts.filter { $0.provider == .codex || ($0.provider == .openai && img.grants[$0.id]?.kind == .apiKey) }
        guard let a=await pool.next(route,operation:op,model:model,client:client,excluding:[]) else { throw GatewayError.unavailable }
        let grant=try await currentGrant(a.id,trial:nil), oauth=grant.kind == .oauth
        let url=oauth ? "https://chatgpt.com/backend-api/codex"+String(op.rawValue.dropFirst(3)) : "https://api.openai.com"+op.rawValue
        var headers=["authorization":"Bearer "+grant.token,"content-type":"application/json","accept":stream ? "text/event-stream":"application/json"]
        if oauth { headers["chatgpt-account-id"]=a.workspace }
        var usage=UsageAttempt(requestID:ex.id)
        defer {
            if Task.isCancelled { usage.status=499 }
            record(img,op:op.rawValue,account:a.id,model:model,status:usage.status,outcome:usage.status == 200 ? "completed":"interrupted",meter:usage.meter,clientID:client.id)
            if img.usage, let now=try? vault.read(), now.usage {
                usageQueue.append(usage.row(account:a,client:client.id,kind:grant.kind,model:model,alias:model,op:op,stream:stream,effort:nil),retention:now.queueLifetime)
            }
        }
        let response=try await transport.send(url:url,method:"POST",headers:headers,payload:JSONValue.object(body).canonicalData)
        guard (200..<300).contains(response.status.code) else {
            usage.status=Int(response.status.code)
            throw WireFailure.status(response.status,"The image provider refused the request.")
        }
        if !stream {
            let bytes=try await response.body.collect(upTo:24<<20), data=Data(bytes.readableBytesView)
            let result=try JSONValue.parse(data)
            guard let images=result["data"]?.arrayValue, !images.isEmpty else { throw GatewayError.unavailable }
            usage.meter.merge(result["usage"]); try await writer.send(.init(response.status,type:"application/json",data:data))
        } else {
            let prefix=op == .imageEdit ? "image_edit" : "image_generation"
            let codec=try await writer.beginEvents(status:response.status)
            do {
                try await ResponseEventReader.read(response,limit:24<<20) { ev in
                    guard let kind=ev["type"]?.stringValue, [prefix+".partial_image",prefix+".completed"].contains(kind) else { throw GatewayError.unavailable }
                    if usage.firstByteMs==0 { usage.firstByteMs=usage.elapsed() }
                    let frame="event: "+kind+"\ndata: "+ev.canonicalString+"\n\n"
                    try await writer.event(ByteBuffer(string:frame),codec:codec)
                    usage.meter.merge(ev["usage"]); return kind==prefix+".completed"
                }
                try await writer.endEvents(codec)
            } catch { throw StreamInterrupted() }
        }
        usage.status=200
    }
}
