import PendantKit
import UIKit
import XCTest
@testable import PendantPhoneTest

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
        _ = ContentView(model: model, journal: model.journal).body
        _ = model.problems
        model.refresh()
        model.writeNotes()
        model.syncNow()
        model.sendLog()
        XCTAssertNotNil(model.saveReceiver(address: "100.64.0.1", key: String(repeating: "a", count: 64)), "nothing is saved yet")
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
    private func session(_ uploader: Uploader, _ old: inout URLSessionTask?) -> URLSession {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [Silent.self]
        let session = URLSession(configuration: settings, delegate: uploader, delegateQueue: .main)
        old = session.dataTask(with: URL(string: "http://127.0.0.1:9/old")!)
        old?.taskDescription = UploadName(key: "old", group: nil).text
        old?.resume()
        return session
    }

    func testOldUploadsAreCancelledWhenTheReceiverWasSavedBeforeThePagesWereOpen() async throws {
        let made = try MadeUpPages()
        var old: URLSessionTask?
        let uploader = Uploader(journal: Journal(), makeSession: { self.session($0, &old) })
        uploader.isAllowed = true
        uploader.startAgain() // the person saved another address
        uploader.start(ledger: made.ledger, queue: try UploadQueue(file: made.file("confirmed")), newestPage: nil)
        await until { old?.state == .completed }
        XCTAssertEqual(old?.state.rawValue, URLSessionTask.State.completed.rawValue)
        XCTAssertEqual((old?.error as? URLError)?.code, .cancelled)
    }

    func testOldUploadsGoOnWhenNobodyAskedToCancel() async throws {
        let made = try MadeUpPages()
        var old: URLSessionTask?
        let uploader = Uploader(journal: Journal(), makeSession: { self.session($0, &old) })
        uploader.isAllowed = true
        uploader.start(ledger: made.ledger, queue: try UploadQueue(file: made.file("confirmed")), newestPage: nil)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(old?.state.rawValue, URLSessionTask.State.running.rawValue)
        old?.cancel()
    }
}
