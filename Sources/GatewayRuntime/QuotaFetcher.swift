import Foundation
import NIOCore
import GatewayCore
import ProfileKit

public enum QuotaFetcher {
    public static func fetch(
        account: GatewayAccount,
        grant: GatewayGrant,
        transport: ProviderTransport
    ) async -> AccountQuota {
        let now = Date()
        guard grant.kind == .oauth else {
            return AccountQuota(id: account.id, provider: account.provider, plan: account.plan, fetchedAt: now, error: "API key account")
        }
        let url: String
        let method: String
        let payload: Data?
        var extra: [String: String] = [:]
        switch account.provider {
        case .claude:
            url = "https://api.anthropic.com/api/oauth/usage"
            method = "GET"
            payload = nil
            extra["anthropic-beta"] = "oauth-2025-04-20"
        case .codex:
            url = "https://chatgpt.com/backend-api/wham/usage"
            method = "GET"
            payload = nil
        case .antigravity:
            guard let project = account.project, !project.isEmpty else {
                return AccountQuota(id: account.id, provider: .antigravity, plan: account.plan, fetchedAt: now, error: "Missing Antigravity project")
            }
            url = "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"
            method = "POST"
            payload = try? JSONSerialization.data(withJSONObject: ["project": project])
        default:
            return AccountQuota(id: account.id, provider: account.provider, plan: account.plan, fetchedAt: now, error: "Quota not supported")
        }

        let headers = HubOperation.headers(account: account, token: grant.token, requested: extra)
        do {
            let response = try await transport.send(url: url, method: method, headers: headers, payload: payload, deadline: 12)
            let code = response.status.code
            guard code == 200 else {
                let message: String
                switch code {
                case 401, 403: message = "Sign-in expired (HTTP \(code))"
                case 429: message = "Rate limited (HTTP 429)"
                default: message = "Unavailable (HTTP \(code))"
                }
                return AccountQuota(id: account.id, provider: account.provider, plan: account.plan, fetchedAt: now, error: message, statusCode: Int(code))
            }
            let buf = try await response.body.collect(upTo: 512 << 10)
            var parsed = AccountQuota.parse(
                accountID: account.id,
                provider: account.provider,
                data: Data(buf.readableBytesView),
                fetchedAt: now
            )
            if parsed.plan == nil { parsed.plan = account.plan }
            return parsed
        } catch {
            return AccountQuota(id: account.id, provider: account.provider, plan: account.plan, fetchedAt: now, error: "Could not reach \(account.provider.title)")
        }
    }

    public static func fetchLocalAntigravity(
        home: URL = URL(fileURLWithPath: NSHomeDirectory()),
        path: String = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    ) async -> AccountQuota? {
        guard let binary = AntigravityLocator.locate(home: home, path: path).command else { return nil }
        return await Task.detached(priority: .utility) {
            let statusResult = runCommand(binary: binary, args: ["login", "--status"], home: home, timeoutSeconds: 6)
            guard statusResult.exitCode == 0 else { return nil }
            let email = AccountQuota.parseAntigravityLoginEmail(from: String(decoding: statusResult.stdout, as: UTF8.self))
            let displayName = email ?? "Antigravity"

            let now = Date()
            let usageResult = runCommand(binary: binary, args: ["usage", "--json"], home: home, timeoutSeconds: 12)
            guard usageResult.exitCode == 0, !usageResult.stdout.isEmpty else {
                return AccountQuota(
                    id: AccountQuota.localAntigravityID,
                    provider: .antigravity,
                    accountName: displayName,
                    fetchedAt: now,
                    error: "Could not fetch Antigravity quota"
                )
            }
            var parsed = AccountQuota.parse(
                accountID: AccountQuota.localAntigravityID,
                provider: .antigravity,
                data: usageResult.stdout,
                fetchedAt: now
            )
            parsed.accountName = displayName
            return parsed
        }.value
    }

    private struct CommandOutput {
        let exitCode: Int32
        let stdout: Data
    }

    private static func runCommand(binary: URL, args: [String], home: URL, timeoutSeconds: Double) -> CommandOutput {
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = args
        proc.environment = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return CommandOutput(exitCode: -1, stdout: Data())
        }

        let done = DispatchSemaphore(value: 0)
        let box = LockedData()
        DispatchQueue.global(qos: .utility).async {
            box.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            proc.waitUntilExit()
            done.signal()
        }

        if done.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            proc.terminate()
            return CommandOutput(exitCode: -1, stdout: Data())
        }
        return CommandOutput(exitCode: proc.terminationStatus, stdout: box.get())
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ newValue: Data) { lock.lock(); data = newValue; lock.unlock() }
    func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
}
