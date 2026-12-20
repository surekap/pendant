import Domain
import Foundation
import PendantKit
import UIKit

/// Sends pages and the log to the Mac with a background session: iOS goes on while the app is suspended or was ended by iOS.
@MainActor
final class Uploader: NSObject {
    /// The name that the test app used. This app is installed over it, and takes over its session.
    static let identifier = "capital.sureka.pendant.phonetest.uploads"
    /// The answer to a bundle has one line for each page.
    private nonisolated static let longestAnswer = 1_000_000
    private static let logPrefix = "journal "
    private static let lastAnswerKey = "Phone.lastAnswer"
    private static let lastLogKey = "Phone.lastLog", lastConfirmedKey = "Phone.lastConfirmed"

    var changed: () -> Void = {}
    var pagesConfirmed: () -> Void = {}
    private(set) var lastAnswer = UserDefaults.standard.object(forKey: lastAnswerKey) as? Date
    /// When the Mac last confirmed a page.
    private(set) var lastConfirmed = UserDefaults.standard.object(forKey: lastConfirmedKey) as? Date
    /// When the newest page came from the Pendant.
    private(set) var newestPage: Date?
    /// The last network error, until an answer comes.
    private(set) var networkProblem: String?
    private(set) var wrongKey = UserDefaults.standard.bool(forKey: "Phone.wrongKey") {
        didSet { UserDefaults.standard.set(wrongKey, forKey: "Phone.wrongKey") }
    }
    /// False while the Pendant IDs differ.
    var isAllowed = false
    /// The Pendant app on the Mac answered one time. Before that, another receiver can be at the address.
    var macIsReady = UserDefaults.standard.bool(forKey: "Phone.macIsReady") {
        didSet { UserDefaults.standard.set(macIsReady, forKey: "Phone.macIsReady") }
    }
    var link: PhoneLinkCode?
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
    /// The bundles with iOS, and the names of their pages.
    private var open: [String: Set<String>] = [:]
    private var inFlight: Set<String> { open.values.reduce(into: []) { $0.formUnion($1) } }
    private let files: BundleFiles
    /// Becomes smaller when the Mac refuses a whole bundle, so that one bad page cannot stop the others.
    private var largest = PageBundle.maximumPages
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

    init(journal: Journal, bundles: URL = Storage.bundles, makeSession: @escaping (Uploader) -> URLSession = { $0.backgroundSession() }) {
        (self.journal, self.files, self.makeSession) = (journal, BundleFiles(folder: bundles), makeSession)
    }

    var waiting: Int { queue?.waiting ?? 0 }
    var bundlesWithIOS: Int { open.count }
    var refused: Int { queue?.refused ?? 0 }
    var oldestWaiting: Date? { queue?.oldestWaiting }
    /// The hash that the Mac gave for this page.
    func confirmedHash(_ identity: PendantPageIdentity) -> String? { queue?.confirmedHash(identity) }
    /// After network errors the next try waits.
    var isPausing: Bool { !pause.isOver(at: .now) }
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
        settings.httpMaximumConnectionsPerHost = BundlePlan.open
        // iOS tries again by itself for so long, also while the app does not run. `SilenceWatch` tells the log meanwhile.
        settings.timeoutIntervalForResource = 86_400
        settings.urlCache = nil
        return URLSession(configuration: settings, delegate: self, delegateQueue: .main)
    }

    private static func isBundle(_ name: UploadName) -> Bool { UUID(uuidString: name.key) != nil }

    private func match(_ open: [String]) {
        var stale: [String] = [] // uploads of single pages, made by the test app
        for text in open where !endedEarly.contains(text) {
            guard !text.hasPrefix(Self.logPrefix) else { logInFlight = true; continue }
            let name = UploadName(text: text)
            guard Self.isBundle(name) else { stale.append(text); continue }
            self.open[name.key] = files.names(name.key)
            groups.found(name.group)
        }
        files.keepOnly(Set(self.open.keys))
        isMatched = true
        endedEarly = []
        noteTally() // answers to uploads of the run before
        journal.note("uploads still with iOS=\(open.count) waiting=\(waiting)")
        let asked = afterCancel
        afterCancel = nil
        if !stale.isEmpty { journal.note("uploads of the test app cancelled=\(stale.count)") }
        if asked != nil || !isAllowed || !stale.isEmpty {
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

    var maySendLog: Bool { link != nil && macIsReady && isAllowed && !wrongKey }
    private var mayHandOver: Bool { isMatched && macIsReady && !isCancelling && isAllowed && !wrongKey }
    private var maySend: Bool { mayHandOver && pause.isOver(at: .now) }
    /// Refused pages are asked again after this time: the Mac can have changed.
    static let refusalsLast: TimeInterval = 6 * 3_600
    private var refusalsSince = Date.now
    /// Pages that were refused alone, one after the other, without a good answer between them.
    private var refusedAlone = 0

    /// Hands waiting pages to iOS, many in one upload. `isLeaving`: iOS may suspend the app after this.
    func send(isLeaving: Bool = false) {
        defer { changed() }
        guard mayHandOver, let session, let link, let ledger else { return }
        // During the pause after an error, iOS gets one upload for later, because nothing else may wake the app again.
        let begin = pause.isOver(at: .now) ? nil : pause.until
        guard begin == nil || (isLeaving && open.isEmpty) else { return }
        if refused > 0, abs(refusalsSince.timeIntervalSinceNow) >= Self.refusalsLast { queue?.forgetRefusals() }
        if refused == 0 { refusalsSince = .now }
        while begin == nil || open.isEmpty, let next = queue?.next(limit: largest, inFlight: inFlight),
              BundlePlan.mayMake(pages: next.count, oldest: next.first?.receivedAt, open: open.count, isLeaving: isLeaving, at: .now) {
            let pages = read(next, from: ledger)
            guard !pages.isEmpty else { continue } // all of them were set aside
            do {
                let bundle = try files.write(pages)
                var request = link.request(link.pages, "POST")
                request.setValue(bundle.sha256, forHTTPHeaderField: "X-SHA256")
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                let group = groups.group(at: .now, inBackground: UIApplication.shared.applicationState == .background)
                let task = session.uploadTask(with: request, fromFile: files.body(bundle.id))
                task.earliestBeginDate = begin
                start(task, name: UploadName(key: bundle.id, group: group).text)
                open[bundle.id] = Set(pages.map(\.name))
                groups.handedOver(group)
                journal.note("bundle given to iOS pages=\(pages.count) open=\(open.count) waiting=\(waiting)\(begin.map { " not-before-seconds=\(Int($0.timeIntervalSinceNow))" } ?? "")")
                somethingCame()
            } catch {
                journal.note("a bundle could not be made: \(ErrorKind.name(error))")
                pause.failed(at: .now)
                return
            }
        }
    }

    /// As many of the pages, from the first one, as fit in one bundle. A page that cannot be read is set aside.
    private func read(_ records: [PendantPageRecord], from ledger: PendantPageLedger) -> [BundledPage] {
        var pages: [BundledPage] = [], bytes = 0
        for record in records {
            let name = PageName.text(for: record.identity)
            guard let data = try? Data(contentsOf: ledger.rawPageURL(for: record.identity)), PageBundle.count(thatFits: [data.count]) == 1 else {
                queue?.setAside(name)
                tally.note("file-not-readable", page: record.identity.pageIndex, group: nil, at: .now)
                somethingCame()
                continue
            }
            bytes += data.count + PageBundle.maximumHeaderBytes
            guard bytes + PageBundle.magic.count <= PageBundle.maximumBytes else { break }
            pages.append(BundledPage(name: name, sha256: record.rawPageHash, data: data))
        }
        return pages
    }

    /// One batch of lines at a time, so that no line goes two times.
    /// `now`: the person asked for it, or the app leaves the screen.
    func sendLog(now: Bool = false) {
        let last = UserDefaults.standard.object(forKey: Self.lastLogKey) as? Date
        guard now || LogPace.maySend(onScreen: UIApplication.shared.applicationState == .active, last: last, at: .now) else { return }
        guard maySend, !logInFlight, let session, let link, let batch = journal.log?.batch() else { return }
        guard (try? Data(batch.text.utf8).write(to: logFile, options: .atomic)) != nil else { return }
        logInFlight = true
        UserDefaults.standard.set(Date.now, forKey: Self.lastLogKey) // also a new start in the background must keep the pause
        start(session.uploadTask(with: link.request(link.log, "POST"), fromFile: logFile),
              name: "\(Self.logPrefix)\(batch.range.upperBound)")
    }

    private func start(_ task: URLSessionUploadTask, name: String) {
        task.taskDescription = name
        task.resume()
    }

    /// The person gave a new address or key, or asked to send now: do not wait for the long pauses of iOS.
    func startAgain(newKey: Bool = false) {
        if newKey { wrongKey = false }
        pause.reset()
        largest = PageBundle.maximumPages
        queue?.forgetRefusals()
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

    /// The person looks at the app and the Mac answers. Uploads that were made in the background can wait a long time, so
    /// they are made again now, when iOS starts them at once.
    func hurry() {
        guard isMatched, groups.hasOld(inBackground: true, at: .now) else { return send() }
        journal.note("uploads from the background are made again")
        cancelAll { self.send() }
    }

    func keyWasRefused() {
        guard !wrongKey else { return }
        wrongKey = true
        journal.note("the Mac refused the key (401): nothing more is sent")
        cancelAll()
    }

    func noteSilence() {
        guard let seconds = silence.check(open: open.count, at: .now) else { return }
        journal.note("uploads without an answer for seconds=\(seconds) with-ios=\(open.count) waiting=\(waiting)")
    }

    func noteTally() {
        groups.lines(at: .now).forEach { journal.note($0) }
        for line in tally.finish(at: .now, open: groups.open) { journal.note("\(line) waiting=\(waiting) refused=\(refused)") }
    }

    func noteWhatIsDue() { if tally.isDue(at: .now) || groups.isDue(at: .now) { noteTally() } }

    private func ended(_ text: String, status: Int?, body: Data?, error: (any Error)?, usedKey: String?, times: TransferTimes?) {
        if !isMatched { endedEarly.insert(text) }
        // An upload of the test app. It went to another receiver, so its answer confirms nothing.
        guard text.hasPrefix(Self.logPrefix) || Self.isBundle(UploadName(text: text)) else { return }
        somethingCame()
        if text.hasPrefix(Self.logPrefix) {
            logEnded(text, status: status, error: error, usedKey: usedKey, times: times)
        } else {
            bundleEnded(UploadName(text: text), status: status, body: body, error: error, usedKey: usedKey, times: times)
        }
    }

    private func failed(_ error: any Error) -> String {
        guard (error as? URLError)?.code != .cancelled else { return ErrorKind.cancelReason(error) }
        networkProblem = ErrorKind.name(error)
        pause.failed(at: .now)
        return ErrorKind.name(error)
    }

    /// A late answer to the key before says nothing about the new one.
    private func refused(usedKey: String?) { if usedKey == link.map({ "Bearer \($0.key)" }) { keyWasRefused() } }

    private func logEnded(_ text: String, status: Int?, error: (any Error)?, usedKey: String?, times: TransferTimes?) {
        logInFlight = false
        if let status {
            answerCame(good: status == 200, at: times?.answered)
            if status == 200, let last = Int(text.dropFirst(Self.logPrefix.count)) { journal.sent(through: last) } else { journal.note("log not sent: http-\(status)") }
            if status == 401 { refused(usedKey: usedKey) }
        } else if let error {
            journal.note("log not sent: \(failed(error))")
        }
        send()
        // A log that was cancelled, or the rest of a long one.
        let isLong = journal.log?.batch().map { $0.text.utf8.count > EventLog.batchLimit / 2 } ?? false
        sendLog(now: status == 200 && isLong)
    }

    private func bundleEnded(_ name: UploadName, status: Int?, body: Data?, error: (any Error)?, usedKey: String?, times: TransferTimes?) {
        // After a new start, the names come from the file.
        let names = open.removeValue(forKey: name.key) ?? files.names(name.key)
        files.remove(name.key)
        if isMatched { groups.ended(name.group) }
        func note(_ kind: String, _ names: some Sequence<String>) {
            for page in names { tally.note(kind, page: Self.number(of: page), group: name.group, times: times, at: .now) }
        }
        if let status {
            answerCame(good: status == 200, at: times?.answered)
            let answer = BundleAnswer(status: status, body: body)
            switch answer.whole {
            case .answered:
                do {
                    let good = try queue?.confirm(answer.confirmed) ?? []
                    note("confirmed", good)
                    // The page has other bytes now, or the Mac stored something else. It is sent again.
                    note("other-hash", Set(answer.confirmed.keys).subtracting(good))
                    for (page, problem) in answer.refused {
                        queue?.setAside(page)
                        note(problem, [page])
                    }
                    note("not-stored", answer.notStored)
                    note("no-answer-for-page", names.subtracting(answer.confirmed.keys).subtracting(answer.refused.keys).subtracting(answer.notStored))
                    if good.isEmpty, answer.refused.isEmpty { pause.failed(at: .now) } else { pause.reset() }
                    refusedAlone = 0
                    if !good.isEmpty {
                        largest = PageBundle.maximumPages
                        lastConfirmed = .now
                        UserDefaults.standard.set(lastConfirmed, forKey: Self.lastConfirmedKey)
                        pagesConfirmed()
                    }
                } catch {
                    journal.note("the list of confirmed pages could not be written: \(ErrorKind.name(error))")
                    pause.failed(at: .now)
                }
            case .refused:
                note("http-\(status)", names)
                if names.count == 1, let page = names.first {
                    queue?.setAside(page)
                    refusedAlone += 1
                    // One bad page can be. When the Mac refuses all, it must not be asked all the time.
                    if refusedAlone > 1 { pause.failed(at: .now) }
                } else {
                    largest = max(1, names.count / 2)
                }
            case .tryAgain:
                note(status == 200 ? "answer-not-readable" : "http-\(status)", names)
                pause.failed(at: .now)
            case .wrongKey:
                note("http-401", names)
                refused(usedKey: usedKey)
            }
        } else if let error {
            note(failed(error), names)
        }
        send()
    }

    /// The page number in the name, for the log.
    private static func number(of name: String) -> Int { PageName.identity(name, pendantID: "")?.pageIndex ?? 0 }

    /// `date` comes from iOS. Without it, the screen shows when the app heard of the answer.
    /// Only a good answer counts as contact with the Mac: the rule for a long trip uses this time.
    private func answerCame(good: Bool, at date: Date? = nil) {
        if good { lastAnswer = max(min(date ?? .now, .now), lastAnswer ?? .distantPast) }
        silence.answerCame()
        networkProblem = nil
        UserDefaults.standard.set(lastAnswer, forKey: Self.lastAnswerKey)
    }

    /// After a good answer to `/hello`: the Mac took the key.
    func macAnswered() {
        if wrongKey { journal.note("the Mac accepts the key again") }
        wrongKey = false
        if !macIsReady { journal.note("the Mac is ready for the first time") }
        macIsReady = true
        answerCame(good: true)
        pause.reset()
    }

    /// iOS may suspend the app as soon as it is told, so the next uploads come first.
    private func eventsFinished() {
        hasAllEvents = true
        if isMatched { finishEvents() }
    }

    private func finishEvents() {
        hasAllEvents = false
        send(isLeaving: true)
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
            if bodies[dataTask.taskIdentifier, default: Data()].count + data.count <= Self.longestAnswer { bodies[dataTask.taskIdentifier, default: Data()].append(data) }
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
