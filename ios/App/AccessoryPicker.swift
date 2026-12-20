import AccessorySetupKit
import CoreBluetooth
import PendantKit
import UIKit

/// The picker of the system that adds the Pendant. With AccessorySetupKit in Info.plist, Bluetooth is "on" for this app only
/// after an accessory was added, so the Bluetooth client starts after that, or at launch when it remembers the Pendant.
@MainActor
final class AccessoryPicker {
    var added: (UUID) -> Void = { _ in }
    /// The accessories that the system knows when the session starts.
    var ready: ([UUID]) -> Void = { _ in }
    var removed: () -> Void = {}
    var failed: (String) -> Void = { _ in }

    private let journal: Journal
    private var session: ASAccessorySession?
    /// Nil until the session is active.
    private(set) var known: [UUID]?
    /// The picker also pairs the Pendant. If that failed, the next try leaves the pairing to the first encrypted write.
    private var pairsInPicker = true
    private var isWanted = false
    private var firstAdded = FirstAdded()

    init(journal: Journal) { self.journal = journal }

    func start() {
        guard session == nil else { return }
        let session = ASAccessorySession()
        self.session = session
        session.activate(on: .main) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
    }

    /// The session must be active before the picker may be shown.
    func show() {
        isWanted = true
        start()
        if known != nil { present() }
    }

    private func present() {
        guard isWanted, let session else { return }
        isWanted = false
        firstAdded.forget()
        let image = Self.image
        let items = Self.descriptors(pairs: pairsInPicker).map { ASPickerDisplayItem(name: "Pendant", productImage: image, descriptor: $0) }
        journal.note("picker asked items=\(items.count) pairs=\(pairsInPicker)")
        session.showPicker(for: items) { [journal] error in
            let code = error.map { ($0 as NSError).code }
            Task { @MainActor in
                journal.note("picker ended \(code.map { "error=\($0)" } ?? "ok")")
                if let code, code != ASError.userCancelled.rawValue { self.failed("error \(code)") }
            }
        }
    }

    /// Two ways to find the same Pendant: by its service, and by its name together with its company ID. On some iPhones the
    /// picker does not find it by the service. iOS ends the app if a value here is not in Info.plist.
    static func descriptors(pairs: Bool) -> [ASDiscoveryDescriptor] {
        let byService = ASDiscoveryDescriptor()
        byService.bluetoothServiceUUID = CBUUID(string: PendantUUIDs.audioService)
        let byName = ASDiscoveryDescriptor()
        byName.bluetoothCompanyIdentifier = ASBluetoothCompanyIdentifier(0xFFFF)
        byName.bluetoothNameSubstring = "Pendant"
        let both = [byService, byName]
        if pairs { both.forEach { $0.supportedOptions = [.bluetoothPairingLE] } }
        return both
    }

    /// Which fields a descriptor has, without their values. iOS can give back an empty one, so only the log uses this.
    static func fields(of descriptor: ASDiscoveryDescriptor) -> String {
        func word(_ has: Bool) -> String { has ? "yes" : "no" }
        return "service=\(word(descriptor.bluetoothServiceUUID != nil)) company=\(word(descriptor.bluetoothCompanyIdentifier.rawValue != 0)) "
            + "name=\(word(descriptor.bluetoothNameSubstring?.isEmpty == false))"
    }

    /// Both picker items can find the same Pendant, so iOS could report it two times.
    private func add(_ id: UUID) {
        if firstAdded.accepts(id) { added(id) } else { journal.note("one more report of an added accessory: ignored") }
    }

    private func handle(_ event: ASAccessoryEvent) {
        let problem = event.error.map { " error=\(ErrorKind.name($0))" } ?? ""
        journal.note("accessory event=\(Self.name(event.eventType))\(problem)")
        if event.eventType == .invalidated {
            (session, known) = (nil, nil)
            if isWanted { failed("iOS has no accessory setup here") }
            isWanted = false
            return
        }
        let before = known
        if let session { known = session.accessories.filter { $0.state == .authorized }.compactMap(\.bluetoothIdentifier) }
        switch event.eventType {
        case .activated:
            journal.note("accessories known=\(known?.count ?? 0)")
            ready(known ?? [])
            present()
        case .accessoryAdded:
            if let accessory = event.accessory { journal.note("added accessory has \(Self.fields(of: accessory.descriptor))") }
            if let id = event.accessory?.bluetoothIdentifier { add(id) } else { journal.note("the accessory has no Bluetooth ID") }
        case .accessoryRemoved:
            firstAdded.keep(ifIn: known ?? [])
            removed()
        case .accessoryChanged:
            if before?.isEmpty == true, let id = known?.first { add(id) }
        case .pickerSetupFailed:
            pairsInPicker.toggle()
        default:
            break
        }
    }

    private static func name(_ type: ASAccessoryEventType) -> String {
        switch type {
        case .activated: "activated"
        case .invalidated: "invalidated"
        case .accessoryAdded: "added"
        case .accessoryRemoved: "removed"
        case .accessoryChanged: "changed"
        case .pickerDidPresent: "picker-shown"
        case .pickerDidDismiss: "picker-closed"
        case .pickerSetupPairing: "picker-pairing"
        case .pickerSetupFailed: "picker-setup-failed"
        default: "type-\(type.rawValue)"
        }
    }

    /// A simple drawing. The picker shows it in a box of 180 by 120 points.
    private static var image: UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 180, height: 120)).image { context in
            UIColor.darkGray.setStroke()
            let cord = UIBezierPath(arcCenter: CGPoint(x: 90, y: 4), radius: 40, startAngle: 0, endAngle: .pi, clockwise: true)
            cord.lineWidth = 3
            cord.stroke()
            UIColor.darkGray.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 56, y: 40, width: 68, height: 68))
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 86, y: 52, width: 8, height: 8))
        }
    }
}

/// The accessory that was added first since the picker was shown. A later one does not take its place.
struct FirstAdded {
    private var id: UUID?

    /// True for the first accessory only.
    mutating func accepts(_ new: UUID) -> Bool {
        guard id == nil else { return false }
        id = new
        return true
    }

    /// The person opened the picker again: the next accessory counts.
    mutating func forget() { id = nil }

    /// After an accessory was removed. If it was the first one, the next accessory counts.
    mutating func keep(ifIn known: [UUID]) {
        if let id, !known.contains(id) { forget() }
    }
}
