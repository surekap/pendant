import Domain
import Foundation
import PendantKit

/// When a new bundle of pages is made. One upload for each page was too slow: iOS held single uploads for many minutes.
enum BundlePlan {
    /// So many bundles are with iOS at the same time.
    static let open = 4
    static let enough = 20
    static let longest: TimeInterval = 60
    /// Through iCloud, an answer can take hours, so many can be on their way. `CloudPhoneDesk` has the limit in bytes.
    static let openInICloud = 90
    /// Fewer and larger ones: each is a message with a push of Apple.
    static let enoughForICloud = 100
    static let longestForICloud: TimeInterval = 300

    /// `oldest`: when the first of the waiting pages came. `isLeaving`: iOS is about to suspend the app, so the last pages
    /// must not wait for the next time, which can be hours away. Then one small bundle is fine, but not more of them.
    static func mayMake(pages: Int, oldest: Date?, open: Int, isLeaving: Bool, isICloud: Bool = false, at now: Date) -> Bool {
        guard pages > 0, open < (isICloud ? openInICloud : Self.open) else { return false }
        if isICloud {
            guard let oldest else { return true }
            let age = now.timeIntervalSince(oldest)
            return pages >= enoughForICloud || age < 0 || age >= (isLeaving ? longest : longestForICloud)
        }
        if pages >= enough || (isLeaving && open == 0) { return true }
        guard let oldest else { return true }
        let age = now.timeIntervalSince(oldest)
        return age >= longest || age < 0
    }
}

/// What to do with the answer to one bundle. Only the hash that the Mac gives for a page confirms that page.
struct BundleAnswer: Equatable {
    enum Whole: Equatable { case answered, wrongKey, tryAgain, refused }

    var confirmed: [String: String] = [:]
    /// These do not get better with another try.
    var refused: [String: String] = [:]
    /// The Mac could not store these now.
    var notStored: Set<String> = []
    var whole = Whole.answered

    init(status: Int, body: Data?) {
        switch status {
        case 200:
            guard let body, let answer = try? PhoneLink.decoder.decode(PagesAnswer.self, from: body) else { whole = .tryAgain; return }
            for page in answer.pages {
                if let problem = page.problem {
                    if problem == PageAnswer.Problem.notStored { notStored.insert(page.name) } else { refused[page.name] = problem }
                } else if let hash = page.sha256 {
                    confirmed[page.name] = hash
                } else {
                    notStored.insert(page.name)
                }
            }
        case 401: whole = .wrongKey
        case 400, 413, 422: whole = .refused
        default: whole = .tryAgain
        }
    }
}

/// The files of the bundles that are with iOS. The names of the pages are beside each bundle, because the app can be ended
/// and started again while iOS sends it. If they are lost, pages go two times, and the Mac stores them one time.
struct BundleFiles {
    let folder: URL

    func body(_ id: String) -> URL { folder.appendingPathComponent(id + ".pages") }
    private func list(_ id: String) -> URL { folder.appendingPathComponent(id + ".names") }

    func write(_ pages: [BundledPage]) throws -> (id: String, sha256: String) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID().uuidString, data = try PageBundle.encode(pages)
        do {
            try Data(pages.map(\.name).joined(separator: "\n").utf8).write(to: list(id), options: .atomic)
            try data.write(to: body(id), options: .atomic)
        } catch {
            remove(id)
            throw error
        }
        return (id, PendantPageLedger.sha256Hex(data))
    }

    func names(_ id: String) -> Set<String> {
        guard let data = try? Data(contentsOf: list(id)) else { return [] }
        return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init))
    }

    func remove(_ id: String) {
        for file in [body(id), list(id)] { try? FileManager.default.removeItem(at: file) }
    }

    /// Removes what an app that was ended left behind.
    func keepOnly(_ ids: Set<String>) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let id = String(name.prefix { $0 != "." })
            if !ids.contains(id) { remove(id) }
        }
    }
}
