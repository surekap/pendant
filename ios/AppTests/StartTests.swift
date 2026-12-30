import Domain
import PendantKit
import UIKit
import XCTest
@testable import Pendant

/// The parts that talk to iOS, with a fake in the place of iOS.
@MainActor
final class StartTests: XCTestCase {
    private func until(_ what: () -> Bool) async {
        for _ in 0..<200 where !what() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    // MARK: Before the first unlock

    /// The uploader reads the saved settings when it is made. Before the first unlock they look empty.
    func testBeforeTheFirstUnlockNoUploaderIsMadeAndIOSWaits() async {
        var isUnlocked = false, made = 0, told = 0
        var uploader: Uploader?
        let model = AppModel(isUnlocked: { isUnlocked }, makeUploader: { journal in
            made += 1
            let new = Uploader(journal: journal, makeSession: { URLSession(configuration: .ephemeral, delegate: $0, delegateQueue: .main) })
            uploader = new
            return new
        })
        model.launched(forBluetooth: true)
        model.systemHasUploadEvents { told += 1 }
        _ = LibraryView(model: model, library: model.library, quick: model.quick, clips: model.clips, soundLink: model.sounds, files: model.files).body
        _ = model.allProblems
        model.refresh()
        model.writeNotes()
        model.syncNow()
        model.sendLog()
        XCTAssertNotNil(model.saveLink(PhoneLinkCode(host: "100.64.0.1", port: 8765, key: String(repeating: "a", count: 64)).text), "nothing is saved yet")
        model.opened()
        model.wentToBackground()
        XCTAssertEqual(made, 0)
        XCTAssertEqual(told, 0)
        XCTAssertEqual(model.step, .waitForFirstUnlock)

        isUnlocked = true
        model.opened()
        XCTAssertEqual(made, 1)
        await until { model.ledger != nil }
        XCTAssertEqual(told, 0, "the events were not handled yet")
        uploader?.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        await until { told > 0 }
        XCTAssertEqual(told, 1)
        XCTAssertEqual(made, 1)
    }

    // MARK: Extra time

    private final class FakeSystem {
        var expire: (@MainActor @Sendable () -> Void)?
        var ended: [Int] = []
        @MainActor var system: ExtraTime.System {
            .init(begin: { _, handler in self.expire = handler; return UIBackgroundTaskIdentifier(rawValue: 7) }, end: { self.ended.append($0.rawValue) })
        }
    }

    func testAnExpiredTaskIsEndedOnceAlsoWhenItsOwnerLetsItGo() {
        let fake = FakeSystem()
        var owner: ExtraTime?
        owner = ExtraTime("test", system: fake.system) { owner = nil }
        XCTAssertNotNil(owner)
        fake.expire?()
        XCTAssertNil(owner)
        XCTAssertEqual(fake.ended, [7])
    }

    func testATaskThatWasEndedIsNotEndedAgain() {
        let fake = FakeSystem()
        let time = ExtraTime("test", system: fake.system)
        time.end()
        fake.expire?()
        time.end()
        XCTAssertEqual(fake.ended, [7])
    }

    func testATaskThatWasEndedIsFreed() {
        let fake = FakeSystem()
        weak var freed: ExtraTime?
        do {
            let time = ExtraTime("test", system: fake.system)
            freed = time
            time.end()
            fake.expire = nil // iOS lets the handler go
        }
        XCTAssertNil(freed)
    }

    // MARK: A new address before the pages are open

    /// A server that never answers. Nothing leaves the app.
    private final class Silent: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {}
        override func stopLoading() {}
    }

    /// The session of an uploader that has one running upload of the run before.
    private func session(_ uploader: Uploader, _ old: inout URLSessionTask?, name: String = UUID().uuidString, path: String = "old") -> URLSession {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [Silent.self]
        let session = URLSession(configuration: settings, delegate: uploader, delegateQueue: .main)
        old = session.dataTask(with: URL(string: "http://127.0.0.1:9/\(path)")!)
        old?.taskDescription = UploadName(key: name, group: nil).text
        old?.resume()
        return session
    }

    func testOldUploadsAreCancelledWhenTheReceiverWasSavedBeforeThePagesWereOpen() async throws {
        let made = try MadeUpPages()
        var old: URLSessionTask?
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { self.session($0, &old) })
        uploader.isAllowed = true
        uploader.startAgain() // the person saved another address
        uploader.start(ledger: made.ledger, queue: try UploadQueue(file: made.file("confirmed")), newestPage: nil)
        await until { old?.state == .completed }
        XCTAssertEqual(old?.state.rawValue, URLSessionTask.State.completed.rawValue)
        XCTAssertEqual((old?.error as? URLError)?.code, .cancelled)
    }

    func testSealedUploadsGoOnWhenNobodyAskedToCancel() async throws {
        let made = try MadeUpPages()
        var old: URLSessionTask?
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { self.session($0, &old, path: "v2/send/\(UUID())") })
        uploader.isAllowed = true
        uploader.start(ledger: made.ledger, queue: try UploadQueue(file: made.file("confirmed")), newestPage: nil)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(old?.state.rawValue, URLSessionTask.State.running.rawValue)
        old?.cancel()
    }

    /// An app from before the sealed link made it. Its pages stay in the queue and go again.
    func testUnsealedUploadsOfAnOlderAppAreCancelled() async throws {
        let made = try MadeUpPages()
        let page = try made.page(1)
        var old: URLSessionTask?
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { self.session($0, &old, path: "v1/pages") })
        uploader.isAllowed = true
        var queue = try UploadQueue(file: made.file("confirmed"))
        queue.add([page])
        uploader.start(ledger: made.ledger, queue: queue, newestPage: nil)
        await until { old?.state == .completed }
        XCTAssertEqual((old?.error as? URLError)?.code, .cancelled)
        XCTAssertEqual(uploader.waiting, 1)
        XCTAssertNil(uploader.confirmedHash(page.identity))
    }

    /// They went to another receiver, so they are cancelled, and their answers confirm nothing.
    func testUploadsOfTheTestAppAreCancelled() async throws {
        let made = try MadeUpPages()
        let page = try made.page(1)
        var old: URLSessionTask?
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { self.session($0, &old, name: "\(page.identity.stableKey) 1 b") })
        uploader.isAllowed = true
        var queue = try UploadQueue(file: made.file("confirmed"))
        queue.add([page])
        uploader.start(ledger: made.ledger, queue: queue, newestPage: nil)
        await until { old?.state == .completed }
        XCTAssertEqual((old?.error as? URLError)?.code, .cancelled)
        XCTAssertEqual(uploader.waiting, 1)
        XCTAssertNil(uploader.confirmedHash(page.identity))
    }
}
