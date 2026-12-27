import AppKit
import Combine
import Domain
import Foundation
import PendantKit

/// The gateway for other apps on this Mac: the switch, the server, and the questions to the owner.
/// The rules are in `PendantKit` (`GatewayService`, `GatewayRouter`, `GatewayClients`), where the tests reach them.
@MainActor
final class GatewayController: ObservableObject {
    static let enabledKey = "Pendant.gatewayEnabled", portKey = "Pendant.gatewayPort", defaultPort = 8766

    @Published private(set) var isOn: Bool
    @Published private(set) var state = PhoneLinkServer.State.stopped
    @Published private(set) var apps: [GatewayClient] = []
    /// The app that waits for an answer.
    @Published private(set) var request: GatewayRequest?
    @Published private(set) var isDamaged = false
    @Published private(set) var problem: String?
    /// The consent sheet for `request` is open.
    @Published var showsRequest = false

    let port: Int
    private let clients: GatewayClients
    private let service: GatewayService
    private let library: LibraryController
    private let defaults: UserDefaults
    private let contacts: @MainActor () -> GatewayContacts
    private var server: PhoneLinkServer?
    private var serverID = UUID()
    private var loop: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []
    private let activity = BackgroundActivityHold(
        // Without this, macOS slows down an app that has no window, and other apps wait for its answers.
        begin: { ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for connected apps") },
        end: { ProcessInfo.processInfo.endActivity($0) })

    init(library: LibraryController, client: PendantClient, background: BackgroundSync, phone: PhoneLinkController, defaults: UserDefaults = .standard) {
        (self.library, self.defaults) = (library, defaults)
        let port = defaults.integer(forKey: Self.portKey)
        self.port = (1...65_535).contains(port) ? port : Self.defaultPort
        isOn = defaults.bool(forKey: Self.enabledKey)
        clients = GatewayClients(root: library.libraryFolder)
        service = GatewayService(root: library.libraryFolder, clients: clients) { [weak phone] id in try await phone?.audioCopy(of: id) }
        contacts = { [weak client, weak background, weak phone] in
            let macCollects = phone?.collector == .mac
            return GatewayContacts(pendantConnected: macCollects ? client?.state == .ready : nil,
                                   pendantContact: macCollects ? background?.lastSuccess : phone?.contact.lastPages, phoneContact: phone?.contact.last)
        }
        refresh()
    }

    /// Safe to call more than once.
    func start() {
        guard subscriptions.isEmpty else { return }
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            Task { @MainActor in await self?.server?.renew() }
        }.store(in: &subscriptions)
        apply()
    }

    func turn(on: Bool) {
        isOn = on
        defaults.set(on, forKey: Self.enabledKey)
        apply()
        if on { Task { await NotificationService.shared.requestAuthorizationIfNeeded() } }
    }

    private func apply() {
        let old = server
        server = nil
        state = .stopped
        loop?.cancel()
        activity.setHolding(isOn)
        // Only the newest server may change what the app shows.
        let id = UUID()
        serverID = id
        guard isOn else {
            (request, showsRequest) = (nil, false)
            Task { await old?.stop() }
            return
        }
        let new = PhoneLinkServer.gateway(port: port, service: service, clients: clients) { [weak self] state in
            Task { @MainActor in if self?.serverID == id { self?.state = state } }
        }
        server = new
        Task {
            await old?.stop()
            await new.start()
        }
        loop = Task { [weak self] in
            var turn = 0
            while !Task.isCancelled {
                await self?.look(alsoLibrary: turn % 15 == 0)
                turn += 1
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// The rows are kept up to date also while no app asks, so that `changedAt` is right.
    private func look(alsoLibrary: Bool) async {
        refresh()
        if let new = clients.pending() {
            if request?.id != new.id {
                (request, showsRequest) = (new, false)
                let open: @MainActor () -> Void = { [weak self] in self?.review() }
                Task {
                    _ = await NotificationService.shared.post(title: "“\(new.name)” wants to read your conversations",
                                                              body: "Code: \(Self.shown(code: new.code)). Select this to allow it or not.", onSelect: open)
                }
            }
        } else if !showsRequest { request = nil } // an open sheet says that the request ended
        guard alsoLibrary else { return }
        // It tries again soon. A client gets "the library cannot be read now" meanwhile.
        try? await service.note(contacts())
        try? await service.look()
    }

    private func refresh() {
        let all = clients.all
        if all != apps { apps = all }
        if clients.isDamaged != isDamaged { isDamaged = clients.isDamaged }
    }

    // MARK: - The owner

    /// Opens the consent sheet.
    func review() {
        guard request != nil else { return }
        AppModel.shared.openSettings?()
        showsRequest = true
    }

    /// False when the app does not wait any more.
    func decide(_ request: GatewayRequest, allow scopes: Set<GatewayScope>?) -> Bool {
        let done = clients.decide(request.id, allow: scopes)
        if done { (self.request, showsRequest) = (nil, false) }
        return done
    }

    /// The token of the new app, to show one time.
    func add(name: String, scopes: Set<GatewayScope>) -> String? {
        var token: String?
        change("The app could not be added.") { token = try clients.add(name: name, scopes: scopes).token }
        return token
    }

    func remove(_ app: GatewayClient) { change("The app could not be removed.") { try clients.remove(app.id) } }
    func take(_ scope: GatewayScope, from app: GatewayClient) { change("This could not be changed.") { try clients.take(scope, from: app.id) } }
    func startAgain() { change("The damaged file could not be moved.") { try clients.startAgain() } }

    private func change(_ failure: String, _ body: () throws -> Void) {
        do { try body(); problem = nil } catch { problem = failure }
        refresh()
    }

    /// Which apps read this recording.
    func readers(of id: UUID) async -> [GatewayReader] { await service.readers(of: id) }

    static func shown(code: String) -> String { "\(code.prefix(3)) \(code.dropFirst(3))" }
}
