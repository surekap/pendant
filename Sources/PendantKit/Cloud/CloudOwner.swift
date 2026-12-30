import Foundation

/// The note in iCloud that says which Mac has the link. iCloud permits only one first writer, and iCloud Keychain can be
/// late: a Mac that sees no key could otherwise make a second one, and take the link without a question. Nothing in it is
/// secret.
public struct CloudOwner: Codable, Equatable, Sendable {
    /// The name of its record in `ToMac`. It is no `CloudName`, so nobody takes it for a message.
    static let name = "link-owner"

    public var mac: String
    /// The ID and the time of the newest key of this Mac.
    public var key: String
    public var madeAt: Date
    /// The person turned iCloud off on this Mac.
    public var isOff = false

    public init(mac: String, key: String, madeAt: Date, isOff: Bool = false) { (self.mac, self.key, self.madeAt, self.isOff) = (mac, key, madeAt, isOff) }
}

/// The Apple Account of this device, as the app may see it.
public enum CloudAccount: Equatable, Sendable {
    /// The name of the account for this app only. It says nothing about the person.
    case ready(String)
    /// Not signed in, or iCloud is off for this app.
    case missing
    case restricted
    case asksForPassword
    case notReachable
}

/// What the screen says about the iCloud link.
public enum CloudStatus: Equatable, Sendable {
    public enum Device: Sendable { case mac, iPhone }

    case starting
    case ready
    /// On the Mac: no iPhone sent anything yet.
    case waitsForPhone
    /// On the iPhone: no Mac has the link yet.
    case waitsForMac
    case macIsOff
    case keyIsComing
    /// On the iPhone: all is set up, and the Mac did not answer yet.
    case waitsForAnswer
    /// On the iPhone: the Mac answered before, and did not answer the last question in time.
    case macIsSilent
    case noKeychain
    /// The keychain of this device gave an error.
    case keychainFailed
    case noAccount, restricted, asksForPassword, notReachable
    case full
    /// On the Mac: the person must choose.
    case otherMac
    /// It goes on only after a yes.
    case stopped(String)

    init?(_ account: CloudAccount) {
        switch account {
        case .ready: return nil
        case .missing: self = .noAccount
        case .restricted: self = .restricted
        case .asksForPassword: self = .asksForPassword
        case .notReachable: self = .notReachable
        }
    }

    /// Nothing is wrong with the others: they are the way of a new link, or end by themselves.
    public var isProblem: Bool {
        switch self {
        case .starting, .ready, .waitsForPhone, .waitsForMac, .waitsForAnswer, .macIsSilent, .keyIsComing, .notReachable: false
        default: true
        }
    }

    /// It goes on only after a click.
    public var asksPerson: Bool {
        switch self {
        case .otherMac, .stopped: true
        default: false
        }
    }

    /// On the iPhone: a call can go to the Mac.
    public var canSend: Bool { [.ready, .waitsForAnswer, .macIsSilent, .full, .notReachable].contains(self) }

    public func text(on device: Device) -> String {
        let isMac = device == .mac, this = isMac ? "this Mac" : "this iPhone", settings = isMac ? "System Settings" : "Settings"
        return switch self {
        case .starting: "Setting up iCloud."
        case .ready: isMac ? "Connected with your iPhone." : "Connected with your Mac."
        case .waitsForPhone: "Ready. Open Chinwaggle on your iPhone. It finds this Mac by itself, with the same Apple Account."
        case .waitsForMac: "Open Chinwaggle on your Mac. This iPhone finds it by itself, with the same Apple Account."
        case .macIsOff: "iCloud is turned off on your Mac. Turn it on there, in Chinwaggle's Settings > iPhone."
        case .keyIsComing: "Your Mac is found. Its key is on its way to this iPhone. This can take some minutes."
        case .waitsForAnswer: "Your Mac is found. This iPhone waits for its first answer. Keep the Mac on, with Chinwaggle open."
        case .macIsSilent: "Your Mac did not answer through iCloud yet. Keep the Mac on, with Chinwaggle open. This can take a while. Nothing is lost."
        case .noKeychain: "The key of your Mac does not arrive, because iCloud Keychain is off on one of your devices. On this iPhone, open Settings > your name > iCloud > Passwords, and turn on Sync this iPhone. On your Mac, open System Settings > your name > iCloud > Passwords, and turn on Sync this Mac."
        case .keychainFailed: "The keychain of \(this) cannot be used now. The app tries again."
        case .noAccount: "\(isMac ? "This Mac" : "This iPhone") is not signed in to iCloud, or iCloud is off for Chinwaggle. Open \(settings)\(isMac ? " and click your name" : " and tap your name"), then iCloud."
        case .restricted: "iCloud is not permitted on \(this). Look at Screen Time, or ask the person who manages \(this)."
        case .asksForPassword: "iCloud asks for your password. Open \(settings) on \(this)."
        case .notReachable: "iCloud cannot be reached now. The app tries again."
        case .full: "Your iCloud storage is full. Make free space in iCloud. The recordings stay on your iPhone until then."
        case .otherMac: isMac ? "Another Mac receives from your iPhone. Only one Mac can do this." : "The iCloud link belongs to another Mac than your link code."
        case .stopped(let reason): "iCloud stopped. \(reason) Nothing is lost."
        }
    }
}
