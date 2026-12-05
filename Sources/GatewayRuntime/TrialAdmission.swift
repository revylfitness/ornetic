import Foundation
import GatewayCore
import ProfileKit

/// These checks are independent of T3. A stale refresh, unrelated process using the same
/// model key, retry, auxiliary turn or late receipt cannot be substituted for driver evidence.
struct TrialAdmission {
    let journal:GatewayHandoff.Journal, handoff:GatewayHandoff, generation:String
    func admit(_ slot:GatewayHandoff.Slot,_ op:String) throws {try handoff.admit(journal.id,generation:generation,slot:slot,operation:op)}
    func observed(_ slot:GatewayHandoff.Slot,_ op:String) throws {try handoff.observed(journal.id,generation:generation,slot:slot,operation:op)}
    func model(op:GatewayOperation,client:GatewayClient,name:String,object:[String:JSONValue]) throws -> GatewayHandoff.Slot {
        let spec=journal.trial,slot:GatewayHandoff.Slot
        guard client.id==spec.clientID else {throw GatewayError.blocked}
        let recent:JSONValue?
        func latestUser(_ turns:[JSONValue],context:Set<String>) -> JSONValue? {
            for turn in turns.reversed() {
                let role=turn["role"]?.stringValue ?? ""
                if role=="user" {return turn["content"]}
                // The pinned Claude CLI appends a system context message *after* the user's
                // text. Only pure context may follow it; never look past an assistant or tool.
                let content=turn["content"]
                guard context.contains(role),content?.stringValue != nil || content?.arrayValue?.allSatisfy({
                    ["text","input_text"].contains($0["type"]?.stringValue ?? "") && $0["text"]?.stringValue != nil
                })==true else {return nil}
            }
            return nil
        }
        switch op {
        case .messages where name==spec.claudeModel:
            slot = .claude
            recent=latestUser(object["messages"]?.arrayValue ?? [],context:["system"])
        case .responses where name==spec.codexModel:
            slot = .codex
            guard object["reasoning"]?["effort"]?.stringValue == (spec.codexEffort ?? "xhigh") else {throw GatewayError.blocked}
            recent=object["input"]?.stringValue.map(JSONValue.string) ?? latestUser(object["input"]?.arrayValue ?? [],context:["developer","system"])
        default:throw GatewayError.blocked
        }
        let parts=recent?.arrayValue?.compactMap{ item in
            ["input_text","text"].contains(item["type"]?.stringValue ?? "") ? item["text"]?.stringValue:nil
        } ?? []
        guard ([recent?.stringValue].compactMap{$0}+parts).contains(where:{$0.contains(spec.marker)}) else {throw GatewayError.blocked}
        try admit(slot,slot.rawValue);return slot
    }
    func permit(_ op:HubOperation,account:GatewayAccount) throws -> String {
        guard journal.trial.accounts[account.index]==account.provider else {throw GatewayError.blocked}
        let prefix:String
        switch op { case .usage:prefix="usage";case .credits:prefix="credits";case .identity:prefix="identity";case .redeem:throw GatewayError.blocked }
        let key=prefix+":"+account.index;try admit(.limits,key);return key
    }
    func quotaIsFresh(_ data:Data,for provider:GatewayProvider)->Bool {
        guard let body=try? JSONValue.parse(data),body.objectValue != nil else {return false}
        func numeric(_ v:JSONValue?)->Bool {switch v {case .int,.double:return true;default:return false}}
        switch provider {
        case .claude:return ["five_hour","seven_day"].contains(where:{numeric(body[$0]?["utilization"])}) || (body["limits"]?.arrayValue ?? []).contains(where:{numeric($0["percent"])})
        case .codex:return ["primary_window","secondary_window"].contains(where:{numeric(body["rate_limit"]?[$0]?["used_percent"])})
        default:return false
        }
    }
}
