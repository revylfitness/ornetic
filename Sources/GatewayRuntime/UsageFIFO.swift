import Foundation
import GatewayCore
import ProfileKit

/// A process-local destructive queue for management consumers. Never fall back to
/// activity.sqlite: consuming a notification must not delete a durable receipt.
final class UsageFIFO: @unchecked Sendable {
    private let lock = NSLock()
    private struct Item { let at: ContinuousClock.Instant, value: JSONValue }
    private var items: ArraySlice<Item> = []
    private func prune(now: ContinuousClock.Instant, retention: Int) {
        let cutoff = now.advanced(by:.seconds(-retention))
        while let first = items.first, first.at < cutoff { items.removeFirst() }
        // ArraySlice retains its prefix, including records already consumed.
        if items.isEmpty { items = [] }
        else if items.startIndex >= max(64,items.count) { items = Array(items)[...] }
    }
    func append(_ value: JSONValue, retention: Int, now: ContinuousClock.Instant = .now) {
        lock.withLock {
            prune(now:now,retention:retention)
            items.append(Item(at:now,value:value))
        }
    }
    func pop(_ count: Int, retention: Int, now: ContinuousClock.Instant = .now) -> [JSONValue] {
        lock.withLock {
            prune(now:now,retention:retention)
            let n = min(count,items.count), result = items.prefix(n).map(\.value)
            items.removeFirst(n)
            if items.isEmpty { items = [] }
            return result
        }
    }
}

struct UsageAttempt {
    let requestID: String, began = Date(), start = ContinuousClock.now
    var status = 502, meter = GatewayMeter(), responseModel: String?, firstByteMs: Int64 = 0
    init(requestID: String) { self.requestID = requestID }
    func elapsed() -> Int64 {
        let d = start.duration(to:.now).components
        return max(0,d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
    }
    func row(account: GatewayAccount, client: String, kind: GrantKind, model: String, alias: String, op: GatewayOperation,
             stream: Bool, effort: String?) -> JSONValue {
        var row: [String:JSONValue] = [
            "request_id":.string(requestID),"trace_id":.string(requestID),"execution_id":.string(UUID().uuidString.lowercased()),
            "timestamp":.string(began.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds:true))),
            "latency_ms":.int(elapsed()),"ttft_ms":.int(firstByteMs),"provider":.string(account.provider.rawValue),
            "auth_id":.string(account.id),"auth_index":.string(account.index),"source":.string(account.index),
            "auth_type":.string(kind == .oauth ? "oauth" : "apikey"),"api_key":.string(client),"is_native_key":true,
            "model":.string(model),"alias":.string(alias),"endpoint":.string("POST "+op.rawValue),
            "failed":.bool(status >= 400),"fail":["status_code":.int(Int64(status)),"body":""],
            "generate":.bool(op != .countTokens),"stream":.bool(stream),"reasoning_effort":.string(effort ?? "")
        ]
        if let responseModel { row["response_model"] = .string(responseModel) }
        var tokens: [String:JSONValue] = [:]
        tokens["input_tokens"] = meter.input.map(JSONValue.int); tokens["output_tokens"] = meter.output.map(JSONValue.int)
        tokens["cache_read_tokens"] = meter.cacheRead.map(JSONValue.int); tokens["cached_tokens"] = tokens["cache_read_tokens"]
        tokens["cache_creation_tokens"] = meter.cacheWrite.map(JSONValue.int); tokens["reasoning_tokens"] = meter.reasoning.map(JSONValue.int)
        if let input = meter.input, let output = meter.output {
            // Anthropic's input_tokens excludes cache reads/writes. OpenAI includes cached input.
            let counts = [input,output] + (account.provider == .claude ? [meter.cacheRead ?? 0,meter.cacheWrite ?? 0] : [])
            if let sum = counts.reduce(Optional(Int64(0)), { sum, n in sum.flatMap { s in let (v,o)=s.addingReportingOverflow(n); return o ? nil:v } }) {
                tokens["total_tokens"] = .int(sum)
            }
        }
        row["tokens"] = .object(tokens)
        return .object(row)
    }
}
