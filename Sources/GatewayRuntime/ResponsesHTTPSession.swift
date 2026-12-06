import Foundation
import GatewayCore
import ProfileKit

extension ResponsesSocket {
    /// An HTTP-only account receives a self-contained text request on each real
    /// turn. The last input and output exist only in this socket's bounded memory.
    /// Account changes, uncertain results and unknown parents cannot authorize a second dispatch.
    static func httpConversation(start:Turn, account:GatewayAccount, key:String, downstream:inout Reader,
                                 out:Output, compressed:Bool, app:GatewayApplication) async throws {
        var turn=start, transcript=[JSONValue](), prior=[String:JSONValue]()
        func textMessages(_ items:[JSONValue]) -> Bool {
            items.allSatisfy { item in
                guard item["type"] == nil || item["type"] == "message",
                      let role=item["role"]?.stringValue, ["user","assistant","system","developer"].contains(role) else { return false }
                if item["content"]?.stringValue != nil { return true }
                return item["content"]?.arrayValue?.allSatisfy { part in
                    (part["type"]=="input_text" || part["type"]=="output_text") && part["text"]?.stringValue != nil
                } == true
            }
        }
        while true {
            let dependent=turn.object["previous_response_id"]?.stringValue != nil
            var obj=dependent ? prior.merging(turn.object) { _,new in new } : turn.object
            let inputs=turn.object["input"]?.arrayValue ?? []
            guard textMessages(inputs), obj["tools"] == nil || obj["tools"] == [], obj["tool_choice"] == nil || obj["tool_choice"]=="none",
                  turn.client==start.client, turn.model==start.model, turn.image.accounts.contains(account),
                  let current=turn.image.grants[account.id], !current.pending,
                  turn.image.responsesSocketCompression==start.image.responsesSocketCompression,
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
                var headers=["authorization":"Bearer "+grant.token,"content-type":"application/json","accept":"text/event-stream"]
                if oauth { headers["chatgpt-account-id"]=account.workspace }
                var usage=UsageAttempt(requestID:UUID().uuidString.lowercased())
                defer {
                    if Task.isCancelled { usage.status=499 }
                    app.record(turn.image,op:GatewayOperation.responses.rawValue,account:account.id,model:turn.model,status:usage.status,
                               outcome:usage.status==200 ? "completed":"interrupted",meter:usage.meter,clientID:turn.client.id)
                    if turn.image.usage, let now=try? app.vault.read(), now.usage {
                        app.usageQueue.append(usage.row(account:account,client:turn.client.id,kind:grant.kind,model:turn.model,alias:turn.requested,
                            op:.responses,stream:true,effort:obj["reasoning"]?["effort"]?.stringValue),retention:now.queueLifetime)
                    }
                }
                try Task.checkCancellation()
                let response=try await app.transport.send(url:url,method:"POST",headers:headers,payload:bytes)
                guard (200..<300).contains(response.status.code) else { usage.status=Int(response.status.code); throw GatewayError.unavailable }
                var terminal:String?
                try await ResponseEventReader.read(response,limit:capacity) { ev in
                    if usage.firstByteMs==0 { usage.firstByteMs=usage.elapsed() }
                    guard let kind=ev["type"]?.stringValue, !["error","response.failed","response.incomplete"].contains(kind) else { throw GatewayError.unavailable }
                    if kind=="response.completed" || kind=="response.done" {
                        guard let r=ev["response"], r["status"]=="completed", let completed=r["id"]?.stringValue,
                              !completed.isEmpty, completed.utf8.count<=256, let output=r["output"]?.arrayValue,
                              textMessages(output) else { throw GatewayError.unsupported }
                        usage.meter.merge(r["usage"]); usage.responseModel=r["model"]?.stringValue
                        transcript += output
                        guard JSONValue.array(transcript).canonicalData.count<=capacity else { throw GatewayError.invalid }
                        terminal=completed
                    }
                    try await send(ev.canonicalData,to:out,compress:compressed)
                    return terminal != nil
                }
                guard let terminal else { throw GatewayError.unavailable }; usage.status=200; id=terminal
            }
            guard let next=try await downstream.next() else { return }
            turn=try Turn(next,app:app,key:key,previous:id,defaultModel:turn.requested)
        }
    }
}
