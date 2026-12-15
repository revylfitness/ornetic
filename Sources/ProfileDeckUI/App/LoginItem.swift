import AppKit
import ServiceManagement
import GatewayControl
import GatewayCore

/// Open at login: the only code that talks to macOS's login items (`test.sh` checks). Made only when `LoginGate`
/// allows, so tests, the demo, the Debug build, `uitest` and `snapshot` never register anything.
@MainActor
final class SystemLoginItem: LoginItem {
    var state: LoginState {
        switch SMAppService.mainApp.status {
        case .enabled: .on
        case .requiresApproval: .needsOK
        default: .off // not registered, or macOS doesn't know this copy
        }
    }

    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// Registration happens only on an explicit setup/start from the signed, installed app.
@MainActor enum GatewayRegistration {
    static var installed: Bool {
        InstallRule.installed(bundlePath:Bundle.main.bundlePath,home:NSHomeDirectory()) &&
        Bundle.main.bundleIdentifier == "dev.local.profiledeck" && (try? GatewayPlatform.signingInfo().id) == "dev.local.profiledeck"
    }
    static var service: SMAppService { .agent(plistName:GatewayIdentity.plist) }
    static var enabled: Bool { installed && service.status == .enabled }
    static var needsApproval: Bool { installed && service.status == .requiresApproval }
    static func enable() throws {
        guard installed else { throw GatewayError.unauthorized }
        if service.status == .notRegistered || service.status == .notFound { try service.register() }
    }
    static func reload() throws {
        guard installed else { throw GatewayError.unauthorized }
        // Always unregister before registering so macOS ServiceManagement replaces
        // any stale inode bookmark pointing at a pre-upgrade backup bundle.
        try? service.unregister()
        try service.register()
    }
    static func settings() { SMAppService.openSystemSettingsLoginItems() }
}
