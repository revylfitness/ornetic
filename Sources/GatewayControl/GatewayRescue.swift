import Foundation
import GatewayCore

/// A prior signed supervisor with the same Keychain identity can recover even when the UI or replacement app is gone.
public enum GatewayRescue {
    public static func location(_ vault:GatewayVault)->URL {vault.root.appendingPathComponent("rescue/OrneticGatewayRescue")}
    public static func keep(_ binary:URL,in vault:GatewayVault) throws {
        let identity=try GatewayPlatform.signingInfo(binary)
        guard identity.id==GatewayIdentity.supervisor else {throw GatewayError.unauthorized}
        let target=location(vault),dir=target.deletingLastPathComponent()
        try GatewayDisk.privateDirectory(dir)
        if !FileManager.default.fileExists(atPath:target.path) {
            let temp=dir.appendingPathComponent(".rescue-"+UUID().uuidString);defer {try? FileManager.default.removeItem(at:temp)}
            try FileManager.default.copyItem(at:binary,to:temp)
            let candidate=try GatewayPlatform.signingInfo(temp)
            guard candidate.id==identity.id,candidate.team==identity.team else {throw GatewayError.unauthorized}
            try FileManager.default.moveItem(at:temp,to:target);try GatewayDisk.syncDir(dir)
        }
        let sig=try GatewayPlatform.signingInfo(target)
        guard sig.id==identity.id,sig.team==identity.team else {throw GatewayError.unauthorized}
    }
    public static func checkLocation(_ vault:GatewayVault) ->Bool {
        let file=URL(fileURLWithPath:CommandLine.arguments[0]).resolvingSymlinksInPath()
        return file.path==location(vault).resolvingSymlinksInPath().path && (try? GatewayPlatform.signingInfo().id)==GatewayIdentity.supervisor
    }
    /// A driver owns driver.lock from before arming through commit. A crashed driver releases it in the kernel.
    public static func watch(vault:GatewayVault,recover:@Sendable ()async throws -> RecoveryResult) async throws {
        let guardLock=try GatewayFileLock(vault.root.appendingPathComponent("watchdog.lock"),wait:false)
        defer{withExtendedLifetime(guardLock){}}
        let ready=vault.root.appendingPathComponent("watchdog-ready.json")
        try GatewayDisk.write(JSONEncoder().encode(["pid":getpid()]),to:ready)
        defer{try? FileManager.default.removeItem(at:ready)}
        while !Task.isCancelled {
            if let j=try GatewayHandoff(vault).existing() {
                if j.phase == .committed || j.phase == .restored {return}
                var driverGone=false
                do {let lock=try GatewayFileLock(vault.root.appendingPathComponent("driver.lock"),wait:false);withExtendedLifetime(lock){};driverGone=true}
                catch GatewayError.busy {}
                if j.phase == .restoring || driverGone || j.session != GatewayPlatform.sessionEpoch || Date()>=j.deadline || ProcessInfo.processInfo.systemUptime>=j.uptimeDeadline {
                    // Conflicts/locks keep the intent alive; only verified restoration ends the watchdog.
                    do {if try await recover() == .restored {return}} catch {}
                }
            }
            try await Task.sleep(for:.milliseconds(250))
        }
    }
}
