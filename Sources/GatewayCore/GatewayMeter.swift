import Foundation
import ProfileKit

public struct GatewayMeter:Codable,Equatable,Sendable {
    public var input:Int64?,output:Int64?,cacheRead:Int64?,cacheWrite:Int64?,reasoning:Int64?
    public init(){}
    mutating public func merge(_ value:JSONValue?) {
        guard let v=value?.objectValue else{return}
        func count(_ j:JSONValue?) ->Int64? {if case .int(let n)=j,n>=0 {return n};return nil}
        input=count(v["input_tokens"]) ?? count(v["prompt_tokens"]) ?? input
        output=count(v["output_tokens"]) ?? count(v["completion_tokens"]) ?? output
        cacheRead=count(v["cache_read_input_tokens"]) ?? count(v["input_tokens_details"]?["cached_tokens"]) ?? cacheRead
        cacheWrite=count(v["cache_creation_input_tokens"]) ?? cacheWrite
        reasoning=count(v["output_tokens_details"]?["reasoning_tokens"]) ?? reasoning
    }
    public var reported:Bool {input != nil || output != nil || cacheRead != nil || cacheWrite != nil || reasoning != nil}
}
