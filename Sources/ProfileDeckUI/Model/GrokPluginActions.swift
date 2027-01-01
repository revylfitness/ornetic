import Foundation
import ProfileKit

/// Drives `GrokPluginService` actions through `AppModel` so `busy` and `ownChangeAt` stay coordinated
/// with background rescans and sudden-termination protection.
@MainActor
extension AppModel {
    func grokPluginChangePrefs(_ update: (inout GrokPluginPrefs) -> Void) async -> String? {
        guard !busy else { return AppLock.busyMessage }
        busy = true
        defer { busy = false }
        do {
            try GrokPluginPrefs.change(deps.env, update)
            await refresh()
            return nil
        } catch {
            return GrokPluginService.message(error)
        }
    }

    func grokPluginResetPrefs(evidence: String) async -> String? {
        guard !busy else { return AppLock.busyMessage }
        busy = true
        defer { busy = false }
        do {
            try GrokPluginPrefs.resetDamaged(deps.env, evidence: evidence)
            await refresh()
            return nil
        } catch {
            return GrokPluginService.message(error)
        }
    }

    func grokPluginPrepare(member: String, desired: String, action: GrokPluginAction) async -> Result<[GrokPluginReview], Error> {
        guard !busy else { return .failure(PDError.refused(AppLock.busyMessage)) }
        busy = true
        defer { busy = false }
        let service = GrokPluginService(env: deps.env)
        do {
            let review = try await Task.detached { try service.prepare(member: member, desired: desired, action: action) }.value
            return .success([review])
        } catch {
            return .failure(error)
        }
    }

    func grokPluginPrepareInstalls(member: String, desired: [String]) async -> Result<[GrokPluginReview], Error> {
        guard !busy else { return .failure(PDError.refused(AppLock.busyMessage)) }
        busy = true
        defer { busy = false }
        let service = GrokPluginService(env: deps.env)
        do {
            let plans = try await Task.detached { try service.prepareInstalls(member: member, desired: desired) }.value
            return .success(plans)
        } catch {
            return .failure(error)
        }
    }

    func grokPluginPrepareUpdates(member: String, market: String) async -> Result<[GrokPluginReview], Error> {
        guard !busy else { return .failure(PDError.refused(AppLock.busyMessage)) }
        busy = true
        defer { busy = false }
        let service = GrokPluginService(env: deps.env)
        do {
            let plans = try await Task.detached { try service.prepareUpdates(member: member, market: market) }.value
            return .success(plans)
        } catch {
            return .failure(error)
        }
    }

    func grokPluginApply(_ review: GrokPluginReview) async -> Result<GrokPluginReceipt, Error> {
        guard !busy else { return .failure(PDError.refused(AppLock.busyMessage)) }
        busy = true
        defer { busy = false }
        let service = GrokPluginService(env: deps.env)
        do {
            let receipt = try await Task.detached { try service.apply(review) }.value
            await refresh()
            return .success(receipt)
        } catch {
            await refresh()
            return .failure(error)
        }
    }

    func grokPluginDiscard(_ reviews: [GrokPluginReview]) -> String? {
        let service = GrokPluginService(env: deps.env)
        do {
            for pending in reviews { try service.discard(pending.id) }
            return nil
        } catch {
            return GrokPluginService.message(error)
        }
    }

    func grokPluginRecover() async -> String? {
        guard !busy else { return AppLock.busyMessage }
        busy = true
        defer { busy = false }
        let service = GrokPluginService(env: deps.env)
        do {
            _ = try await Task.detached { try service.recover() }.value
            await refresh()
            return nil
        } catch {
            return GrokPluginService.message(error)
        }
    }

    func grokPluginAcknowledge(member: String, displayed: [GrokPluginReceipt]) async -> String? {
        guard !busy else { return AppLock.busyMessage }
        busy = true
        defer { busy = false }
        let service = GrokPluginService(env: deps.env)
        do {
            try service.acknowledge(member: member, displayed: displayed)
            await refresh()
            return nil
        } catch {
            return GrokPluginService.message(error)
        }
    }
}
