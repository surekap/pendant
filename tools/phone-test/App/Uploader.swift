import Foundation
import PendantKit
import UIKit

/// Sends pages and the log to the Mac with a background session: iOS goes on while the app is suspended or was ended by iOS.
@MainActor
final class Uploader: NSObject {
    static let identifier = "capital.sureka.pendant.phonetest.uploads"
    /// So many are sent at the same time.
    static let connections = 4
    /// So many wait in the system. If only 4 were there, iOS would have to wake the app after each 4 pages, and it waits
    /// longer each time before it starts uploads that an app made in the background.
    static let handedOver = 200
    private static let logPrefix = "log "
    private static let lastAnswerKey = "PhoneTest.lastAnswer"
    private static let lastLogKey = "PhoneTest.lastLog"

    var changed: () -> Void = {}
    private(set) var lastAnswer = UserDefaults.standard.object(forKey: lastAnswerKey) as? Date
    /// When the newest page came from the Pendant.
    private(set) var newestPage: Date?
    /// The last network error, until an answer comes.
    private(set) var networkProblem: String?
    private(set) var wrongKey = UserDefaults.standard.bool(forKey: "PhoneTest.wrongKey") {
        didSet { UserDefaults.standard.set(wrongKey, forKey: "PhoneTest.wrongKey") }
    }
    /// False while the Pendant IDs differ.
    var isAllowed = false
    var receiver: (address: ReceiverAddress, key: String)?
    /// All events that iOS had for this session were handled, and the next uploads were given to it.
    var eventsHandled: () -> Void = {}
    /// Something came that must get into the log before iOS suspends the app.
    var somethingCame: () -> Void = {}

    private let journal: Journal
    private let logFile = Storage.notes.appendingPathComponent("log-on-its-way.txt")
    private var ledger: PendantPageLedger?
    private var queue: UploadQueue?
    private var session: URLSession?
    /// Uploads of the run before are known only after this. Nothing may be sent earlier, or a page goes two times.
    private var isMatched = false
    private var hasAllEvents = false
    private var inFlight: Set<String> = []
    /// Ended after the system made its list of open uploads, and before `match` read the list.
    private var endedEarly: Set<String> = []
    private var logInFlight = false
    /// Somebody asked to cancel before the uploads of the run before were known. This comes after the cancel.
    private var afterCancel: [@MainActor () -> Void]?
    /// Until iOS gave the list of all uploads, a new one would be cancelled too.
    private var isCancelling = false
    private var bodies: [Int: Data] = [:]
    private var times: [Int: TransferTimes] = [:]
    private var pause = RetryPause()
    private var tally = UploadTally()
    private var groups = UploadGroups()
    private var silence = SilenceWatch()

    private let makeSession: (Uploader) -> URLSession

    init(journal: Journal, makeSession: @escaping (Uploader) -> URLSession = { $0.backgroundSession() }) {
        (self.journal, self.makeSession) = (journal, makeSession)
    }

    var waiting: Int { queue?.waiting ?? 0 }
    var refused: Int { queue?.refused ?? 0 }
    var known: [PendantPageIdentity: String] { queue?.known ?? [:] }

    /// `queue` has all stored pages already. It comes first, because the answers of uploads that ended meanwhile arrive as soon as the session exists.
    func start(ledger: PendantPageLedger, queue: UploadQueue, newestPage: Date?) {
        guard session == nil else { return }
        (self.ledger, self.queue, self.newestPage) = (ledger, queue, newestPage)
        let session = makeSession(self)
        self.session = session
        session.getAllTasks { tasks in
            let open = tasks.filter { $0.state == .running || $0.state == .suspended }.compactMap(\.taskDescription)
            Task { @MainActor in self.match(open) }
        }
    }

    private func backgroundSession() -> URLSession {
        let settings = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        // Counts only for uploads that are made in the foreground. iOS decides when it starts those made in the background.
        settings.isDiscretionary = false
        settings.sessionSendsLaunchEvents = true
        settings.waitsForConnectivity = true
        settings.allowsCellularAccess = true
        settings.allowsExpensiveNetworkAccess = true
        settings.allowsConstrainedNetworkAccess = true
        settings.httpMaximumConnectionsPerHost = Self.connections
        // iOS tries again by itself for so long, also while the app does not run. `SilenceWatch` tells the log meanwhile.
        settings.timeoutIntervalForResource = 86_400
        settings.urlCache = nil
        return URLSession(configuration: settings, delegate: self, delegateQueue: .main)
    }

    private func match(_ open: [String]) {
        for text in open where !endedEarly.contains(text) {
            guard !text.hasPrefix(Self.logPrefix) else { logInFlight = true; continue }
            let name = UploadName(text: text)
            inFlight.insert(name.key)
            groups.found(name.group)
        }
        isMatched = true
        endedEarly = []
        noteTally() // answers to uploads of the run before
        journal.note("uploads still with iOS=\(open.count) waiting=\(waiting)")
        let asked = afterCancel
        afterCancel = nil
        if asked != nil || !isAllowed {
            cancelAll {
                asked?.forEach { $0() }
                self.goOn()
            }
        } else {
            goOn()
        }
    }

    private func goOn() {
        send()
        if hasAllEvents { finishEvents() }
    }

    /// Gives back the pages that are new.
    func add(_ records: [PendantPageRecord]) -> [PendantPageRecord] {
        let new = queue?.add(records) ?? []
        if let newest = new.map(\.receivedAt).max() { newestPage = max(newest, newestPage ?? newest) }
        return new
    }

    var maySendLog: Bool { receiver != nil && isAllowed && !wrongKey }
    private var maySend: Bool { isMatched && !isCancelling && isAllowed && !wrongKey && pause.isOver(at: .now) }

    /// Hands waiting pages to iOS.
    func send() {
        defer { changed() }
        guard maySend, let session, let receiver, let ledger, let queue else { return }
        for page in queue.next(limit: Self.handedOver - inFlight.count, inFlight: inFlight) {
            let key = page.identity.stableKey
            guard let file = try? ledger.rawPageURL(for: page.identity), FileManager.default.isReadableFile(atPath: file.path) else {
                self.queue?.setAside(key)
                tally.note("file-not-readable", page: page.identity.pageIndex, group: nil, at: .now)
                somethingCame()
                continue
            }
            var request = request(receiver.address.page(page.identity), "PUT", receiver.key)
            request.setValue(page.rawPageHash, forHTTPHeaderField: "X-SHA256")
            let group = groups.group(at: .now, inBackground: UIApplication.shared.applicationState == .background)
            start(session.uploadTask(with: request, fromFile: file), name: UploadName(key: key, group: group).text)
            inFlight.insert(key)
            groups.handedOver(group)
            somethingCame()
        }
    }

    /// One batch of lines at a time, so that no line goes two times.
    /// `now`: the person asked for it, or the app leaves the screen.
    func sendLog(now: Bool = false) {
        let last = UserDefaults.standard.object(forKey: Self.lastLogKey) as? Date
        guard now || LogPace.maySend(onScreen: UIApplication.shared.applicationState == .active, last: last, at: .now) else { return }
        guard maySend, !logInFlight, let session, let receiver, let batch = journal.log?.batch() else { return }
        guard (try? Data(batch.text.utf8).write(to: logFile, options: .atomic)) != nil else { return }
        logInFlight = true
        UserDefaults.standard.set(Date.now, forKey: Self.lastLogKey) // also a new start in the background must keep the pause
        start(session.uploadTask(with: request(receiver.address.log, "POST", receiver.key), fromFile: logFile),
              name: "\(Self.logPrefix)\(batch.range.upperBound)")
    }

    private func request(_ url: URL, _ method: String, _ key: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func start(_ task: URLSessionUploadTask, name: String) {
        task.taskDescription = name
        task.resume()
    }

    /// The person gave a new address or key, or asked to send now: do not wait for the long pauses of iOS.
    func startAgain(newKey: Bool = false) {
        if newKey { wrongKey = false }
        pause.reset()
        // New uploads only after the cancel, or it would take them too.
        cancelAll {
            self.send()
            self.sendLog(now: true)
        }
    }

    /// The uploads end with `cancelled`, and their pages are sent again if that is allowed. Before the uploads of the run
    /// before are known, this waits for them: they can have an old address.
    func cancelAll(then next: @escaping @MainActor () -> Void = {}) {
        guard isMatched, let session else {
            afterCancel = (afterCancel ?? []) + [next]
            return
        }
        isCancelling = true
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
            Task { @MainActor in
                self.isCancelling = false
                next()
            }
        }
    }

    func keyWasRefused() {
        guard !wrongKey else { return }
        wrongKey = true
        journal.note("the Mac refused the key (401): nothing more is sent")
        cancelAll()
    }

    func noteSilence() {
        guard let seconds = silence.check(open: inFlight.count, at: .now) else { return }
        journal.note("uploads without an answer for seconds=\(seconds) with-ios=\(inFlight.count) waiting=\(waiting)")
    }

    func noteTally() {
        groups.lines(at: .now).forEach { journal.note($0) }
        for line in tally.finish(at: .now, open: groups.open) { journal.note("\(line) waiting=\(waiting) refused=\(refused)") }
    }

    func noteWhatIsDue() { if tally.isDue(at: .now) || groups.isDue(at: .now) { noteTally() } }

    private func ended(_ text: String, status: Int?, body: Data?, error: (any Error)?, usedKey: String?, times: TransferTimes?) {
        let isLog = text.hasPrefix(Self.logPrefix)
        let name = UploadName(text: text)
        let page = isLog ? nil : queue?.record(name.key)
        if isLog { logInFlight = false } else { inFlight.remove(name.key) }
        if !isMatched { endedEarly.insert(text) } else if !isLog { groups.ended(name.group) }
        somethingCame()
        func note(_ kind: String) {
            if isLog { if kind != "confirmed" { journal.note("log not sent: \(kind)") } } else { tally.note(kind, page: page?.identity.pageIndex ?? 0, group: name.group, times: times, at: .now) }
        }

        if let status {
            answerCame(at: times?.answered)
            let answer: UploadAnswer
            if isLog {
                answer = UploadAnswer(status: status, sameHash: true)
                if answer == .confirmed, let last = Int(text.dropFirst(Self.logPrefix.count)) { journal.sent(through: last) }
            } else {
                let hash = body.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }?["sha256"]
                do {
                    answer = try queue?.answered(key: name.key, status: status, sha256: hash) ?? .tryAgain
                } catch {
                    journal.note("the list of confirmed pages could not be written: \(ErrorKind.name(error))")
                    answer = .tryAgain
                }
            }
            switch answer {
            case .confirmed: note("confirmed"); pause.reset()
            case .refused: note("http-\(status)")
            case .tryAgain: note(status == 200 ? "wrong-hash" : "http-\(status)"); pause.failed(at: .now)
            case .wrongKey:
                note("http-401")
                // A late answer to the key before says nothing about the new one.
                if usedKey == receiver.map({ "Bearer \($0.key)" }) { keyWasRefused() }
            }
        } else if let error {
            if (error as? URLError)?.code == .cancelled {
                note(ErrorKind.cancelReason(error))
            } else {
                note(ErrorKind.name(error))
                networkProblem = ErrorKind.name(error)
                pause.failed(at: .now)
            }
        }
        send()
        if isLog { // a log that was cancelled, or the rest of a long one
            let isLong = journal.log?.batch().map { $0.text.utf8.count > EventLog.batchLimit / 2 } ?? false
            sendLog(now: status == 200 && isLong)
        }
    }

    /// `date` comes from iOS. Without it, the screen shows when the app heard of the answer.
    private func answerCame(at date: Date? = nil) {
        lastAnswer = max(date ?? .now, lastAnswer ?? .distantPast)
        silence.answerCame()
        networkProblem = nil
        UserDefaults.standard.set(lastAnswer, forKey: Self.lastAnswerKey)
    }

    /// After a good answer to `/hello`: the Mac took the key.
    func macAnswered() {
        if wrongKey { journal.note("the Mac accepts the key again") }
        wrongKey = false
        answerCame()
        pause.reset()
    }

    /// iOS may suspend the app as soon as it is told, so the next uploads come first.
    private func eventsFinished() {
        hasAllEvents = true
        if isMatched { finishEvents() }
    }

    private func finishEvents() {
        hasAllEvents = false
        send()
        sendLog()
        noteTally()
        journal.note("iOS gave all upload events")
        eventsHandled()
    }
}

/// The session calls these on the main queue.
extension Uploader: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated {
            // An answer of the receiver is short.
            if bodies[dataTask.taskIdentifier, default: Data()].count + data.count <= 4_096 { bodies[dataTask.taskIdentifier, default: Data()].append(data) }
        }
    }

    /// Comes before the end of the upload.
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let found = TransferTimes(metrics.transactionMetrics.map { ($0.requestStartDate, $0.responseEndDate) })
        MainActor.assumeIsolated { times[task.taskIdentifier] = found }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        MainActor.assumeIsolated {
            let body = bodies.removeValue(forKey: task.taskIdentifier)
            let times = times.removeValue(forKey: task.taskIdentifier)
            guard let name = task.taskDescription else { return }
            // With an error, an answer may be only a part of one.
            ended(name, status: error == nil ? (task.response as? HTTPURLResponse)?.statusCode : nil, body: body, error: error,
                  usedKey: task.originalRequest?.value(forHTTPHeaderField: "Authorization"), times: times)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated { eventsFinished() }
    }
}

/// Asks the Mac for its Pendant ID. Only while the person looks at the app, so no background session.
enum MacHello {
    enum Answer { case id(String), wrongKey, problem(String) }

    static func ask(_ address: ReceiverAddress, key: String) async -> Answer {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: settings)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: address.hello)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 { return .wrongKey }
            guard status == 200, let id = try? JSONDecoder().decode([String: String].self, from: data)["pendantID"] else { return .problem("http-\(status)") }
            return .id(id)
        } catch {
            return .problem(ErrorKind.name(error))
        }
    }
}
