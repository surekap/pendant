import CloudKit
import CryptoKit
import Foundation
import PendantKit
import UIKit

/// The iCloud way to the Mac: the clock and the waiting questions. The rules are in `CloudPhoneDesk`, and the answers go
/// to the same code as those over Tailscale, so iCloud alone never confirms anything.
@MainActor
final class CloudPhone: ObservableObject {
    private static let chosenKey = "Phone.usesICloud"
    /// What the person chose with the switch. Nil: nothing. Then iCloud is used when there is no other link (`loadLink`).
    static var choice: Bool? {
        get { UserDefaults.standard.object(forKey: chosenKey) as? Bool }
        set { UserDefaults.standard.set(newValue, forKey: chosenKey) }
    }
    /// A link code keeps its way, also after an update. The choice of the person is stronger than both.
    nonisolated static func isFirstWay(choice: Bool?, hasCode: Bool, isAvailable: Bool) -> Bool { isAvailable && (choice ?? !hasCode) }

    static var isAvailable: Bool {
        #if targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "madeUpICloud") { return true } // -madeUpICloud YES, to see the screens
        #endif
        return CloudRights.ofThisApp != nil
    }

    @Published private(set) var status = CloudStatus.starting
    @Published private var cannotStart = false
    /// What the person must do. Nil when nothing is wrong.
    var problem: String? {
        cannotStart ? "The iCloud link could not start. Look at the free space of this iPhone. The app tries again." : status.isProblem ? status.text(on: .iPhone) : nil
    }
    /// The key of the Mac came, or the account is back: do not wait for the next look at the Mac.
    var canSendAgain: () -> Void = {}
    /// The status changed: other screens say if there is a link.
    var changed: () -> Void = {}
    private var accountChanges: (any NSObjectProtocol)?

    var note: (String) -> Void = { _ in }
    /// The end of an upload, as `Uploader.ended` takes it.
    var uploaded: (_ name: String, _ status: Int?, _ body: Data?, _ error: (any Error)?, _ times: TransferTimes?) -> Void = { _, _, _, _, _ in }
    var libraryCame: (Data, Date) async -> Void = { _, _ in }
    /// The hand-over of an upload ended, so the next one can be made.
    var handedOver: () -> Void = {}

    private let folder: URL, keys: any CloudKeys
    /// When iCloud helps a link over Tailscale: the only Mac, and the mark of the link code.
    private let only: String?, mark: String?
    private let makeLink: () throws -> any CloudLink
    /// The end of the `CloudPhone` before this one. Two of them must never use one folder at a time.
    private var before: Task<Void, Never>?
    private var made: (desk: CloudPhoneDesk, link: any CloudLink)?
    private var starting: Task<Void, Never>?
    private var mayStart = false, hasStarted = false, isClosed = false
    private var answers: URL { folder.appendingPathComponent("answers", isDirectory: true) }
    private var lastLook: Date?
    private var isLooking = false
    /// One hand-over after the other, in the order of the calls.
    private var handing: Task<Void, Never>?
    private var handingCount = 0
    /// Each upload is read and sealed as a whole, so they are made one after the other.
    var isHanding: Bool { handingCount > 0 }

    /// Waiting questions, by the name of their call.
    private var asking: [String: [UUID: CheckedContinuation<CloudAnswer, any Error>]] = [:]
    /// Answers that came after nobody waited any more. The next same question gets them at once.
    private var late: [String: (answer: CloudAnswer, until: Date)] = [:]
    private static let question = "ask "
    /// Changes when the Mac answered a change. A question from before it may not answer a question after it: that library
    /// would not have the edit.
    private var age = UUID()

    init(folder: URL, keys: any CloudKeys, only: String? = nil, mark: String? = nil, after before: Task<Void, Never>? = nil, link: @escaping () throws -> any CloudLink) {
        (self.folder, self.keys, self.only, self.mark, self.before, makeLink) = (folder, keys, only, mark, before, link)
        CloudRequests.ask = { [weak self] request, body in
            guard let self else { throw CloudRequests.problem(.cancelled) }
            return try await self.ask(request, body)
        }
    }

    /// Makes them at the first use. An error, such as a full disk, ends that use, and the next one tries again.
    private func parts() async throws -> (desk: CloudPhoneDesk, link: any CloudLink) {
        await before?.value
        if let made { return made }
        try? FileManager.default.removeItem(at: answers) // the list of them was only in memory
        try FileManager.default.createDirectory(at: answers, withIntermediateDirectories: true)
        let link = try makeLink()
        let new = (desk: try CloudPhoneDesk(folder: folder, keys: keys, link: link, only: only) { [weak self] in await self?.came($0) }, link: link)
        made = new
        return new
    }

    /// For work that can begin at an answer of the Mac, and can end with a send or a look. A plain `Task` would still count as
    /// the callback of Apple's engine, which ends the app for this. See `CloudCallback`.
    @discardableResult
    static func freeTask(_ work: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> { Task.detached { await work() } }

    /// Nil in a build without the rights.
    static func real(folder: URL, only: String?, mark: String?, after before: Task<Void, Never>?) -> CloudPhone? {
        #if targetEnvironment(simulator)
        if isAvailable { return CloudPhone(folder: folder, keys: NoCloud(), only: only, mark: mark, after: before) { NoCloud() } }
        #endif
        guard let rights = CloudRights.ofThisApp else { return nil }
        return CloudPhone(folder: folder, keys: CloudKeychain(group: rights.keychainGroup), only: only, mark: mark, after: before) {
            try CloudKitLink(container: rights.container, reads: .toPhone, folder: folder.appendingPathComponent("engine", isDirectory: true))
        }
    }

    /// Only when `uploaded` can be used: the answers that waited come at once.
    func start() async {
        mayStart = true
        await look()
    }

    private func startOnce() async {
        guard mayStart, !hasStarted, !isClosed else { return }
        if let starting { return await starting.value }
        let work = Task {
            do {
                let (desk, link) = try await parts()
                // Questions of the run before: nobody waits for them.
                await desk.cancel(await desk.open.filter { $0.hasPrefix(Self.question + "GET") && asking[$0] == nil })
                await link.start { await desk.handle($0) }
                await desk.start()
                (hasStarted, cannotStart) = (true, false)
                accountChanges = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in await self?.look() }
                }
            } catch {
                note("icloud not started: \(ErrorKind.name(error))")
                cannotStart = true
            }
        }
        starting = work
        await work.value
        starting = nil
    }

    /// The person chose the other way. The Mac can have taken some calls already, which does no harm.
    func close() async {
        isClosed = true
        await starting?.value
        accountChanges.map(NotificationCenter.default.removeObserver)
        defer { for name in asking.keys { end(name, .failure(CloudRequests.problem(.cancelled))) } }
        await cancelUploads()
        guard let (desk, link) = try? await parts() else { return }
        await desk.cancel()
        await link.send()
        await link.stop()
    }

    func goOn() async {
        try? await parts().desk.goOn()
        await look()
    }

    /// Gets what waits in iCloud. Pushes of Apple can be late or missing.
    func look() async {
        guard !isLooking else { return }
        isLooking = true
        defer { isLooking = false }
        lastLook = .now
        await startOnce()
        guard hasStarted, !isClosed, let desk = made?.desk else { return }
        await desk.look()
        await show(desk)
    }

    private func show(_ desk: CloudPhoneDesk) async {
        let new = await desk.status, before = status
        guard new != before else { return }
        status = new
        changed()
        note("icloud status=\(String(describing: new).prefix { $0 != "(" })")
        // Also when a late answer came: the same question gets it now.
        if new.canSend, !before.canSend || (before == .macIsSilent && new == .ready) { canSendAgain() }
    }

    func lookIfDue(onScreen: Bool) {
        // The person looks at a link that is being made, or waits for the Mac.
        let isNew = [.waitsForMac, .keyIsComing, .waitsForAnswer, .macIsSilent].contains(status)
        guard lastLook.map({ abs($0.timeIntervalSinceNow) >= (onScreen ? isNew ? 20 : 60 : 900) }) ?? true else { return }
        Task { await look() }
    }

    // MARK: Uploads

    func openUploads() async -> [String] { (try? await parts().desk.open.filter { !$0.hasPrefix(Self.question) }) ?? [] }

    func upload(_ name: String, _ request: URLRequest, _ file: URL) {
        let before = handing, inBackground = UIApplication.shared.applicationState == .background
        handingCount += 1
        handing = Task {
            await before?.value
            defer {
                handingCount -= 1
                handedOver()
            }
            do {
                let body = try await Task.detached { try Data(contentsOf: file) }.value
                try await send(name, request, body, inBackground)
            } catch {
                uploaded(name, nil, nil, CloudRequests.problem(error), nil)
            }
        }
    }

    private func send(_ name: String, _ request: URLRequest, _ body: Data, _ inBackground: Bool) async throws {
        var headers = request.allHTTPHeaderFields ?? [:]
        headers["Authorization"] = nil // the seal takes its place
        headers[CloudMark.header] = mark
        guard !isClosed else { throw CloudSendProblem.cancelled }
        try await parts().desk.send(name, request.httpMethod ?? "GET", request.url?.path ?? "", headers: headers, body: body, inBackground: inBackground)
    }

    /// Each ends as "cancelled", as with the background session.
    func cancelUploads() async {
        await handing?.value
        let names = await openUploads()
        try? await parts().desk.cancel(Set(names))
        for name in names { uploaded(name, nil, nil, URLError(.cancelled), nil) }
    }

    // MARK: Questions

    /// The same question joins the one that waits already, so the Mac gets it one time.
    func ask(_ request: URLRequest, _ body: Data) async throws -> CloudAnswer {
        let onScreen = UIApplication.shared.applicationState == .active
        return try await ask(request, body, wait: request.timeoutInterval > 100 ? request.timeoutInterval : onScreen ? 120 : 20)
    }

    func ask(_ request: URLRequest, _ body: Data, wait: TimeInterval) async throws -> CloudAnswer {
        let text = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "") \(request.value(forHTTPHeaderField: "If-None-Match") ?? "")\n"
        let isChange = request.httpMethod == "POST"
        let name = Self.question + (isChange ? "POST " : "GET \(age.uuidString) ") + SHA256.hash(data: Data(text.utf8) + body).map { String(format: "%02x", $0) }.joined()
        late = late.filter { $0.value.until > .now }
        if let answer = late.removeValue(forKey: name)?.answer { return answer }
        do {
            try await send(name, request, body, UIApplication.shared.applicationState == .background)
        } catch CloudSendProblem.isOpen {} catch { throw CloudRequests.problem(error) }
        if let answer = late.removeValue(forKey: name)?.answer { return answer } // it came during the hand-over
        let id = UUID()
        let clock = Self.freeTask { [weak self] in
            var left = wait
            while left > 0, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(min(left, 15)))
                left -= 15
                if left > 0, !Task.isCancelled { await self?.look() }
            }
            guard !Task.isCancelled, let self else { return }
            // The page says then that the Mac did not answer. The status must say the same.
            if self.asking[name]?[id] != nil, let desk = self.made?.desk {
                await desk.nobodyWaits(for: name)
                await self.show(desk)
            }
            self.asking[name]?.removeValue(forKey: id)?.resume(throwing: CloudRequests.waits)
        }
        defer { clock.cancel() }
        return try await withCheckedThrowingContinuation { asking[name, default: [:]][id] = $0 }
    }

    private func end(_ name: String, _ result: Result<CloudAnswer, any Error>) { asking.removeValue(forKey: name)?.values.forEach { $0.resume(with: result) } }

    private func forgetOlderQuestions() async {
        age = UUID()
        late = late.filter { $0.key.hasPrefix(Self.question + "POST") }
        guard let desk = made?.desk else { return }
        await desk.cancel(await desk.open.filter { $0.hasPrefix(Self.question + "GET") && asking[$0]?.isEmpty != false })
    }

    // MARK: What comes

    private func came(_ one: CloudDelivery) async {
        switch one {
        case .answered(let name, var answer, let times):
            let isQuestion = name.hasPrefix(Self.question)
            note("icloud \(Self.kind(name)) status=\(answer.status) \(times.text)")
            if let desk = made?.desk { await show(desk) }
            guard isQuestion else {
                guard case .data(let body) = answer.body else { return uploaded(name, answer.status, nil, nil, nil) }
                return uploaded(name, answer.status, body, nil, TransferTimes([(times.madeAt, times.answeredAt)]))
            }
            if name.hasPrefix(Self.question + "POST") { await forgetOlderQuestions() }
            if case .file(let file) = answer.body { // it goes when this returns
                let mine = answers.appendingPathComponent(UUID().uuidString)
                guard (try? FileManager.default.moveItem(at: file, to: mine)) != nil else { return end(name, .failure(CloudRequests.problem(.other("no-space")))) }
                answer.body = .file(mine)
            }
            if asking[name]?.isEmpty == false { return end(name, .success(answer)) }
            // An old state of the Mac is of no use. The answer to a change stays true.
            late[name] = (answer, .now.addingTimeInterval(name.hasPrefix(Self.question + "POST") && answer.status == 200 ? 86_400 : 600))
        case .failed(let name, let problem):
            note("icloud \(Self.kind(name)) failed: \(problem.text)")
            if name.hasPrefix(Self.question) { end(name, .failure(CloudRequests.problem(problem))) } else { uploaded(name, nil, nil, problem == .cancelled ? URLError(.cancelled) : CloudRequests.problem(problem), nil) }
        case .library(let data, let madeAt): await libraryCame(data, madeAt)
        case .stopped(let reason):
            note("icloud stopped: \(reason)")
            Self.freeTask { await self.look() }
        case .note(let text): note("icloud \(text)")
        }
    }

    private static func kind(_ name: String) -> String { name.hasPrefix(question) ? "question" : name.hasPrefix("journal ") ? "log" : SoundUploads.isMine(name) ? "sound" : "pages" }
}

#if targetEnvironment(simulator)
/// An iCloud where nothing ever happens.
private struct NoCloud: CloudLink, CloudKeys {
    func keys() -> [TransferKey] { [] }
    func add(_ key: TransferKey) {}
    func start(_ handler: @escaping @Sendable (CloudEvent) async -> Bool) {}
    func stop() {}
    func account() -> CloudAccount { .ready("nobody") }
    func owner() -> CloudOwner? { nil }
    func setOwner(_ new: CloudOwner, after before: CloudOwner?) -> CloudOwner { new }
    func put(_ name: String, in box: CloudBox, file: URL) {}
    func remove(_ name: String, from box: CloudBox) {}
    func again(_ name: String, from box: CloudBox) {}
    func isThere(_ name: String, in box: CloudBox) -> Bool? { nil }
    func send() {}
    func fetch() {}
    func look() {}
}
#endif

/// Lets `MacClient` ask through iCloud with an ordinary `URLSession`, so that it has one code for both ways.
final class CloudRequests: URLProtocol {
    nonisolated(unsafe) static var ask: (@Sendable (URLRequest, Data) async throws -> CloudAnswer)?
    static let domain = "icloud"
    /// The code of an error is its place here, because `URLSession` surely keeps only the domain and the code.
    static let kinds = ["other", "waits", "no-key", "limit", "stopped", "is-open", "storage-full", "answer-lost", "cancelled"]
    static let waits = NSError(domain: domain, code: 1)

    static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [CloudRequests.self]
        settings.timeoutIntervalForRequest = 900 // `CloudPhone.ask` has the real limits
        settings.urlCache = nil
        return URLSession(configuration: settings)
    }()

    static func problem(_ error: any Error) -> NSError {
        NSError(domain: domain, code: (error as? CloudSendProblem).flatMap { kinds.firstIndex(of: $0.text) } ?? 0)
    }
    static func problem(_ error: CloudSendProblem) -> NSError { problem(error as any Error) }

    private var work: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { work?.cancel() }

    private struct Mine: @unchecked Sendable { let loader: CloudRequests, loop: CFRunLoop }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        // Apple wants the answer on the thread of the question.
        let mine = Mine(loader: self, loop: CFRunLoopGetCurrent()), request = request
        work = Task { [body] in
            let result: Result<CloudAnswer, any Error>
            do {
                guard let ask = Self.ask else { throw Self.problem(.stopped) }
                result = .success(try await ask(request, body))
            } catch { result = .failure(error) }
            guard !Task.isCancelled else { return }
            CFRunLoopPerformBlock(mine.loop, CFRunLoopMode.defaultMode.rawValue) { mine.loader.finish(result) }
            CFRunLoopWakeUp(mine.loop)
        }
    }

    private func finish(_ result: Result<CloudAnswer, any Error>) {
        do {
            let answer = try result.get(), data: Data
            switch answer.body {
            case .data(let body): data = body
            case .file(let file):
                data = try Data(contentsOf: file, options: .mappedIfSafe)
                try? FileManager.default.removeItem(at: file) // the bytes stay while they are used
            }
            var headers = answer.headers
            headers["Content-Length"] = "\(data.count)"
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers) else { throw Self.problem(.other("no-answer")) }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for start in stride(from: 0, to: data.count, by: 1_000_000) { client?.urlProtocol(self, didLoad: data[start..<min(start + 1_000_000, data.count)]) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
