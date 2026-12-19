import Foundation
import PendantKit
import ServiceManagement

/// "Start at login" through `SMAppService.mainApp`. It shows what macOS says, read again whenever the menu or
/// Settings opens, because the user can change it in System Settings at any time. An error is kept as text.
@MainActor
final class LoginItemController: ObservableObject {
    @Published private(set) var state: LoginItemState = .disabled
    @Published private(set) var errorText: String?

    init() { refresh() }

    func refresh() {
        let real: LoginItemState
        switch SMAppService.mainApp.status {
        case .enabled: real = .enabled
        case .requiresApproval: real = .requiresApproval
        case .notRegistered, .notFound: real = .disabled
        @unknown default: real = .disabled
        }
        // An error text belongs to the state it was made in. If the user changed it in System Settings, it is old.
        if real != state { errorText = nil }
        state = real
    }

    /// The toggle's change, or a click on "Allow in System Settings".
    func set(_ wantOn: Bool) {
        switch state.action(wantOn: wantOn) {
        case .register: change(registering: true) { try SMAppService.mainApp.register() }
        case .unregister: change(registering: false) { try SMAppService.mainApp.unregister() }
        case .openSystemSettings: SMAppService.openSystemSettingsLoginItems()
        case .nothing: break
        }
        // The error just made stays: the state may be the same as before the call.
        let error = errorText
        refresh()
        if errorText == nil { errorText = error }
    }

    private func change(registering: Bool, _ work: () throws -> Void) {
        do {
            try work()
            errorText = nil
        } catch {
            errorText = LoginItemState.errorText(error, registering: registering)
        }
    }
}
