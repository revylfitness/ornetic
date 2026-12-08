import Foundation
import NIOHTTP1
import GatewayCore
import ProfileKit

extension ResponsesSocket {
    /// Bridge a client WebSocket session over upstream HTTP POST /responses turns,
    /// accumulating input and output items (including tool calls and tool outputs) in memory.
    static func httpConversation(start:Turn, account:GatewayAccount, key:String, head:HTTPRequestHead, downstream:inout Reader,
                                 out:Output, compressed:Bool, app:GatewayApplication) async throws {
        var turn=start, transcript=[JSONValue](), prior=[String:JSONValue]()
        while true {
            let dependent=turn.object["previous_response_id"]?.stringValue != nil
            var obj=dependent ? prior.merging(turn.object) { _,new in new } : turn.object
            let inputs=turn.object["input"]?.arrayValue ?? []
            guard turn.client==start.client, turn.model==start.model, turn.image.accounts.contains(account),
                  let current=turn.image.grants[account.id], !current.pending,
                  (account.disableCooling ?? turn.image.disableCooling ?? false) || (turn.image.cooldowns[account.id] ?? .distantPast)<=Date()
            else { throw GatewayError.unsupported }
            if !dependent { transcript.removeAll() }
            transcript += inputs
            let warm=obj["generate"] == false
            obj["previous_response_id"]=nil; obj["generate"]=nil; obj["type"]=nil; obj["stream"]=true
            prior=obj; prior["input"]=nil; obj["input"] = .array(transcript)
            let id:String
            if warm {
                guard !dependent, JSONValue.object(obj).canonicalData.count<=capacity else { throw GatewayError.unsupported }
                id="resp_prewarm_"+UUID().uuidString.lowercased()
                var r:[String:JSONValue]=["id":.string(id),"object":"response","model":.string(turn.model),"created_at":.int(Int64(Date().timeIntervalSince1970)),
                                         "status":"in_progress","background":false,"error":.null,"output":[]]
                try await send(JSONValue.object(["type":"response.created","sequence_number":0,"response":.object(r)]).canonicalData,to:out,compress:compressed)
                r["status"]="completed"; r["usage"]=["input_tokens":0,"output_tokens":0,"total_tokens":0,"input_tokens_details":["cached_tokens":0],"output_tokens_details":["reasoning_tokens":0]]
                try await send(JSONValue.object(["type":"response.completed","sequence_number":1,"response":.object(r)]).canonicalData,to:out,compress:compressed)
            } else {
                let grant=try await app.currentGrant(account.id,trial:nil)
                let oauth=grant.kind == .oauth
                guard !oauth || account.provider == .codex else { throw GatewayError.unsupported }
                if oauth { obj["store"]=false; if obj["instructions"]==nil { obj["instructions"]="" } }
                let bytes=JSONValue.object(obj).canonicalData
                guard bytes.count<=capacity else { throw GatewayError.invalid }
                let url=oauth ? "https://chatgpt.com/backend-api/codex/responses" : "https://api.openai.com/v1/responses"
                var headers = oauth ? GatewayApplication.codexClientHeaders(from: head) : [:]
                headers["authorization"] = "Bearer " + grant.token
                headers["content-type"] = "application/json"
                headers["accept"] = "text/event-stream"
                if oauth { headers["chatgpt-account-id"] = account.workspace }
                var status = 502
                var meter = GatewayMeter()
                defer {
                    if Task.isCancelled, status != 200 { status = 499 }
                    app.record(turn.image,op:GatewayOperation.responses.rawValue,account:account.id,model:turn.model,status:status,
                               outcome:status==200 ? "completed":"interrupted",meter:meter,clientID:turn.client.id)
                }
                try Task.checkCancellation()
                let response=try await app.transport.send(url:url,method:"POST",headers:headers,payload:bytes)
                guard (200..<300).contains(response.status.code) else { status=Int(response.status.code); throw GatewayError.unavailable }
                var terminal:String?
                try await ResponseEventReader.read(response,limit:capacity) { ev in
                    guard let kind=ev["type"]?.stringValue, !["error","response.failed"].contains(kind) else {
                        try? await send(ev.canonicalData, to: out, compress: compressed)
                        throw GatewayError.unavailable
                    }
                    if kind=="response.completed" || kind=="response.done" || kind=="response.incomplete" {
                        guard let r=ev["response"], let completed=r["id"]?.stringValue,
                              !completed.isEmpty, completed.utf8.count<=256 else { throw GatewayError.unsupported }
                        meter.merge(r["usage"])
                        if let output = r["output"]?.arrayValue {
                            transcript += output
                        }
                        guard JSONValue.array(transcript).canonicalData.count<=capacity else { throw GatewayError.invalid }
                        terminal=completed
                    }
                    try await send(ev.canonicalData,to:out,compress:compressed)
                    return terminal != nil
                }
                guard let terminal else { throw GatewayError.unavailable }; status=200; id=terminal
            }
            guard let next=try await downstream.next() else { return }
            turn=try Turn(next,app:app,key:key,previous:id,defaultModel:turn.requested)
        }
    }
}
