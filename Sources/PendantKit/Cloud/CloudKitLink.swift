#if canImport(CloudKit)
import CloudKit
import Foundation

/// The real iCloud. No test covers it: nothing here runs without Apple's servers and a signed app with the rights
/// (`CloudRights`). It decides nothing about confirmations: that is in the two desks.
///
/// One `CKSyncEngine` for both boxes, because Apple permits one for each database. It gets only the box of this device.
/// The engine sends, and gets what Apple's push tells it. `CloudFetch` asks iCloud itself at each look.
/// Large messages of the iPhone go with a long-lived operation: only for this one does Apple promise that it goes on
/// while the app is stopped.
public actor CloudKitLink: CloudLink, CKSyncEngineDelegate {
    static let recordType = "Transfer"
    /// Larger messages go as a file of their own. A record can have 1 MB.
    static let largestInline = 50_000
    static let bytesInOneBatch = 8_000_000

    private let container: CKContainer
    private let reads: CloudBox
    private let folder: URL
    private let fetcher: CloudFetch
    /// The account, as iCloud said it last.
    private var person: String?
    private var lastSendProblem: String?
    private var engine: CKSyncEngine?
    private var handler: (@Sendable (CloudEvent) async -> Bool)?
    /// What the desk gave and iCloud does not have yet.
    private var files: [CKRecord.ID: URL] = [:]
    /// Long-lived operations that are with Apple's service.
    private var running: [CKRecord.ID: CKModifyRecordsOperation] = [:]
    private var database: CKDatabase { container.privateCloudDatabase }

    /// `folder` keeps the state of the engine.
    public init(container: String, reads: CloudBox, folder: URL) throws {
        self.container = CKContainer(identifier: container)
        (self.reads, self.folder) = (reads, folder)
        fetcher = CloudFetch(file: folder.appendingPathComponent("look-token.json"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    public func account() async -> CloudAccount {
        switch try? await container.accountStatus() {
        case .available:
            guard let name = try? await container.userRecordID().recordName else { return .notReachable }
            person = name
            return .ready(name)
        case .noAccount: return .missing
        case .restricted: return .restricted
        case .temporarilyUnavailable: return .asksForPassword
        default: return .notReachable
        }
    }

    // MARK: The owner

    private static let ownerID = id(.toMac, CloudOwner.name)

    private static func problem(_ error: any Error) -> any Error {
        switch (error as? CKError)?.code {
        case .quotaExceeded: CloudProblem.full
        case .userDeletedZone: CloudProblem.deleted
        default: CloudProblem.other(text(error))
        }
    }

    private func ownerRecord() async throws -> CKRecord? {
        do { return try await database.record(for: Self.ownerID) } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound { return nil }
    }

    /// A note that this app cannot read is an error. It never counts as "nobody".
    private static func owner(_ record: CKRecord) throws -> CloudOwner { try JSONDecoder().decode(CloudOwner.self, from: record["data"] as? Data ?? Data()) }

    public func owner() async throws -> CloudOwner? {
        do { return try await ownerRecord().map(Self.owner) } catch { throw Self.problem(error) }
    }

    public func setOwner(_ new: CloudOwner, after before: CloudOwner?) async throws -> CloudOwner {
        do {
            do { return try await saveOwner(new, after: before) } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
                // The first start of all, or a yes of the person after the deletion.
                for result in try await database.modifyRecordZones(saving: CloudBox.allCases.map { CKRecordZone(zoneID: Self.zone($0)) }, deleting: []).saveResults.values { _ = try result.get() }
                return try await saveOwner(new, after: nil)
            }
        } catch { throw Self.problem(error) }
    }

    private func saveOwner(_ new: CloudOwner, after before: CloudOwner?) async throws -> CloudOwner {
        var there: CKRecord?
        do { there = try await ownerRecord() } catch let error as CKError where error.code == .userDeletedZone {}
        if let there, case let now = try Self.owner(there), now != before { return now }
        let record = there ?? CKRecord(recordType: Self.recordType, recordID: Self.ownerID), data = try JSONEncoder().encode(new)
        (record["data"], record["size"]) = (data as NSData, data.count as NSNumber)
        do {
            // Apple compares the version of the record, so only one of two Macs can be the first.
            _ = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged).saveResults[Self.ownerID]?.get()
            return new
        } catch let error as CKError where error.code == .serverRecordChanged {
            guard let now = try await ownerRecord() else { throw error }
            return try Self.owner(now)
        }
    }

    private var stateURL: URL { folder.appendingPathComponent("engine-state.json") }
    private var zonesURL: URL { folder.appendingPathComponent("zones-made") }
    private var hasZones: Bool { FileManager.default.fileExists(atPath: zonesURL.path) }

    private static func zone(_ box: CloudBox) -> CKRecordZone.ID { CKRecordZone.ID(zoneName: box.rawValue, ownerName: CKCurrentUserDefaultName) }
    private static func id(_ box: CloudBox, _ name: String) -> CKRecord.ID { CKRecord.ID(recordName: name, zoneID: zone(box)) }

    private static func size(_ file: URL) -> Int? { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int }

    private func record(_ id: CKRecord.ID) -> CKRecord? {
        guard let file = files[id], let size = Self.size(file) else { return nil }
        let record = CKRecord(recordType: Self.recordType, recordID: id)
        record["size"] = size as NSNumber
        if size > Self.largestInline { record["file"] = CKAsset(fileURL: file) } else {
            guard let data = try? Data(contentsOf: file) else { return nil }
            record["data"] = data as NSData
        }
        return record
    }

    fileprivate static func came(_ record: CKRecord) -> CloudEvent {
        // Apple cleans the place of the file, so it is read at once.
        let data = record["data"] as? Data ?? (record["file"] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
        let name = record.recordID.recordName
        return data.map { .came(name: name, data: $0, landedAt: record.creationDate) } ?? .cameWithoutFile(name: name)
    }

    // MARK: Start and end

    public func start(_ handler: @escaping @Sendable (CloudEvent) async -> Bool) async {
        self.handler = handler
        let saved = (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        let engine = CKSyncEngine(.init(database: database, stateSerialization: saved, delegate: self))
        self.engine = engine
        makeZones()
        await takeOverLongLived()
    }

    private func makeZones() {
        guard !hasZones else { return }
        engine?.state.add(pendingDatabaseChanges: CloudBox.allCases.map { .saveZone(CKRecordZone(zoneID: Self.zone($0))) })
    }

    /// Ends the link. The engine must be gone before another one starts.
    public func stop() async {
        if let engine { await CloudCallback.enter { await engine.cancelOperations() } }
        (engine, handler, files) = (nil, nil, [:])
        await fetcher.stop()
    }

    /// The only way from here to the desk.
    @discardableResult
    private func tell(_ event: CloudEvent) async -> Bool {
        guard let handler else { return false }
        return await CloudCallback.tell { await handler(event) }
    }

    // MARK: CloudLink

    public func put(_ name: String, in box: CloudBox, file: URL) {
        let id = Self.id(box, name)
        files[id] = file
        makeZones()
        if isLongLived(id) { startLongLived() } else { engine?.state.add(pendingRecordZoneChanges: [.saveRecord(id)]) }
    }

    private func isLongLived(_ id: CKRecord.ID) -> Bool {
        reads == .toPhone && files[id].flatMap(Self.size).map { $0 > Self.largestInline } == true
    }

    public func remove(_ name: String, from box: CloudBox) {
        let id = Self.id(box, name)
        files[id] = nil
        running[id]?.cancel() // when it was too late, the desk hears `saved` and removes it again
        engine?.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
        engine?.state.add(pendingRecordZoneChanges: [.deleteRecord(id)])
    }

    public func again(_ name: String, from box: CloudBox) async {
        let event: CloudEvent?
        do { event = try await Server(database: database, zone: Self.zone(box)).message(name) } catch { return } // the desk asks again
        if case .cameWithoutFile = event { return }
        await tell(event ?? .removed(name: name))
    }

    public func isThere(_ name: String, in box: CloudBox) async -> Bool? {
        let id = Self.id(box, name)
        do {
            // Without the content.
            guard let result = try await database.records(for: [id], desiredKeys: ["size"])[id] else { return nil }
            _ = try result.get()
            return true
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound { return false } catch { return nil }
    }

    public func send() async {
        guard let engine else { return }
        startLongLived()
        await CloudCallback.enter {
            do {
                try await engine.sendChanges()
                await self.sendEnded(nil)
            } catch { await self.sendEnded(Self.text(error)) }
        }
    }

    /// One line for each kind of problem, because the looks are many.
    private func sendEnded(_ problem: String?) async {
        defer { lastSendProblem = problem }
        if let problem, problem != lastSendProblem { await tell(.note("send: \(problem)")) }
    }

    public func fetch() async {
        guard let engine, let person else { return }
        let server = Server(database: database, zone: Self.zone(reads))
        // The desk can end the link in its handler, and that waits for nothing here.
        await CloudCallback.enter { await self.fetcher.run(for: person, at: server) { await self.fetched($0, for: engine) } }
    }

    /// False after a stop, or when the desk could not keep it: then nobody has the message, and it must come again.
    private func fetched(_ event: CloudEvent, for asked: CKSyncEngine) async -> Bool {
        guard engine === asked else { return false }
        var isKept = true
        if case .cleared(let reason) = event { await cleared(reason) } else { isKept = await tell(event) }
        return engine === asked && isKept
    }

    public func look() async {
        await fetch()
        await send()
    }

    /// What `CloudFetch` asks. It never goes through the engine.
    private struct Server: CloudServer {
        let database: CKDatabase, zone: CKRecordZone.ID

        /// Without a limit of the time, one question without a network could hold up all later ones.
        private func ask<Answer: Sendable>(within seconds: TimeInterval, _ work: @Sendable (CKDatabase) async throws -> Answer) async throws -> Answer {
            let settings = CKOperation.Configuration()
            settings.qualityOfService = .userInitiated
            (settings.timeoutIntervalForRequest, settings.timeoutIntervalForResource) = (30, seconds)
            return try await database.configuredWith(configuration: settings, body: work)
        }

        func changes(after token: Data?) async throws -> CloudPage {
            var since: CKServerChangeToken?
            if let token {
                since = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: token)
                guard since != nil else { throw CloudFetchProblem.oldToken }
            }
            do {
                // Without the files.
                let new = try await ask(within: 60) { [since] in try await $0.recordZoneChanges(inZoneWith: zone, since: since, desiredKeys: ["size", "data"], resultsLimit: 100) }
                let items = new.modificationResultsByID.map { id, result -> (Date, CloudPage.Item) in
                    guard let record = try? result.get().record else { return (.distantFuture, .event(.cameWithoutFile(name: id.recordName))) }
                    return (record.creationDate ?? .distantFuture, record["data"] is Data ? .event(CloudKitLink.came(record)) : .large(id.recordName))
                }
                return CloudPage(items: items.sorted { $0.0 < $1.0 }.map(\.1), token: try NSKeyedArchiver.archivedData(withRootObject: new.changeToken, requiringSecureCoding: true), hasMore: new.moreComing)
            } catch { throw problem(error) }
        }

        private func problem(_ error: any Error) -> CloudFetchProblem {
            guard var one = error as? CKError else { return .other(CloudKitLink.text(error)) }
            if one.code == .partialFailure, let inner = one.partialErrorsByItemID?[zone] as? CKError { one = inner }
            return switch one.code {
            case .changeTokenExpired: .oldToken
            case .zoneNotFound: .noBox
            case .userDeletedZone: .deleted
            default: one.retryAfterSeconds.map { .later($0) } ?? .other(CloudKitLink.text(one))
            }
        }

        func message(_ name: String) async throws -> CloudEvent? {
            do {
                return CloudKitLink.came(try await ask(within: 900) { try await $0.record(for: CKRecord.ID(recordName: name, zoneID: zone)) })
            } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound { return nil } catch {
                if case .later(let seconds) = problem(error) { throw CloudFetchProblem.later(seconds) }
                return .cameWithoutFile(name: name)
            }
        }
    }

    // MARK: Long-lived operations

    /// One for each message that has none.
    private func startLongLived() {
        guard engine != nil, hasZones else { return }
        for id in files.keys where isLongLived(id) && running[id] == nil {
            guard let record = record(id) else { continue }
            let operation = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
            operation.savePolicy = .ifServerRecordUnchanged
            operation.configuration.isLongLived = true
            // The default can wait for power and Wi-Fi, and stops in Low Power Mode.
            operation.configuration.qualityOfService = .userInitiated
            follow(operation, id)
            database.add(operation)
        }
    }

    /// After a start of the app: Apple's service went on without us, and tells the result now.
    private func takeOverLongLived() async {
        for operationID in (try? await container.allLongLivedOperationIDs()) ?? [] {
            guard let operation = try? await container.longLivedOperation(for: operationID) as? CKModifyRecordsOperation,
                  let record = operation.recordsToSave?.first else { continue }
            follow(operation, record.recordID)
            container.add(operation)
        }
    }

    private func follow(_ operation: CKModifyRecordsOperation, _ id: CKRecord.ID) {
        running[id] = operation
        operation.perRecordSaveBlock = { [weak self] _, result in Task { await self?.ended(id, result) } }
        operation.modifyRecordsResultBlock = { [weak self] result in
            if case .failure(let error) = result { Task { await self?.ended(id, .failure(error)) } }
        }
    }

    private func ended(_ id: CKRecord.ID, _ result: Result<CKRecord, any Error>) async {
        guard running.removeValue(forKey: id) != nil else { return } // the second message about one end
        switch result {
        case .success(let record): await saved(record)
        case .failure(let error): await failed(id, error)
        }
    }

    private func saved(_ record: CKRecord) async {
        files[record.recordID] = nil
        await tell(.saved(name: record.recordID.recordName, landedAt: record.creationDate))
    }

    /// Nothing is said for errors that end by themselves.
    private func failed(_ id: CKRecord.ID, _ error: any Error) async {
        guard let error = error as? CKError else {
            await tell(.note(Self.text(error)))
            return
        }
        let isInEngine = !isLongLived(id)
        switch error.code {
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated, .operationCancelled, .requestRateLimited, .accountTemporarilyUnavailable:
            // The engine tries again by itself. A long-lived operation starts again at the next `send`.
            if !isInEngine { await tell(.note("upload: \(Self.text(error)), it starts again")) }
        case .zoneNotFound:
            try? FileManager.default.removeItem(at: zonesURL)
            makeZones()
            if isInEngine { engine?.state.add(pendingRecordZoneChanges: [.saveRecord(id)]) }
        case .batchRequestFailed: if isInEngine { engine?.state.add(pendingRecordZoneChanges: [.saveRecord(id)]) }
        case .userDeletedZone: await cleared("The data of this app was deleted in the iCloud settings.")
        default:
            files[id] = nil
            let problem: CloudProblem = switch error.code {
            case .serverRecordChanged: .stillThere
            case .quotaExceeded: .full
            default: .other(Self.text(error))
            }
            await tell(.notSaved(name: id.recordName, problem))
        }
    }

    private func cleared(_ reason: String) async {
        files = [:]
        try? FileManager.default.removeItem(at: zonesURL)
        await fetcher.forget()
        await tell(.cleared(reason))
    }

    fileprivate static func text(_ error: any Error) -> String { (error as? CKError).map { "CKError \($0.code.rawValue)" } ?? "error \((error as NSError).code)" }

    // MARK: CKSyncEngineDelegate

    public func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs([Self.zone(reads)])
        return options
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        var saves: [CKRecord] = [], deletes: [CKRecord.ID] = [], bytes = 0
        for change in syncEngine.state.pendingRecordZoneChanges where context.options.scope.contains(change) {
            switch change {
            case .saveRecord(let id):
                guard let record = record(id) else { // the desk gives it again
                    syncEngine.state.remove(pendingRecordZoneChanges: [change])
                    continue
                }
                let size = (record["size"] as? Int) ?? 0
                guard saves.isEmpty || bytes + size <= Self.bytesInOneBatch else { continue }
                saves.append(record)
                bytes += size
            case .deleteRecord(let id): deletes.append(id)
            @unknown default: continue
            }
            if saves.count + deletes.count >= 100 { break }
        }
        return saves.isEmpty && deletes.isEmpty ? nil : .init(recordsToSave: saves, recordIDsToDelete: deletes)
    }

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        // After a stop nobody stores what comes. So the state may not say that it was fetched: the next start gets it again.
        guard syncEngine === engine else { return }
        switch event {
        case .stateUpdate(let update):
            do { try JSONEncoder().encode(update.stateSerialization).write(to: stateURL, options: .atomic) } catch { await tell(.note("the state of the engine could not be saved")) }
        case .accountChange(let change):
            switch change.changeType {
            // It comes at the first start too. A change of the account emptied the list of the engine.
            case .signIn:
                makeZones()
                syncEngine.state.add(pendingRecordZoneChanges: files.keys.filter { !isLongLived($0) }.map { .saveRecord($0) })
            case .signOut:
                files = [:]
                try? FileManager.default.removeItem(at: zonesURL)
                await fetcher.forget()
                await tell(.signedOut)
            case .switchAccounts: await cleared("Another Apple Account is signed in on this device.")
            @unknown default: break
            }
        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { CloudBox(rawValue: $0.zoneID.zoneName) != nil }) { await cleared("The data of this app was deleted in iCloud.") }
        case .fetchedRecordZoneChanges(let changes):
            for modification in changes.modifications where modification.record.recordID.zoneID == Self.zone(reads) {
                await tell(Self.came(modification.record))
            }
        case .sentDatabaseChanges(let sent):
            if !sent.savedZones.isEmpty {
                try? Data().write(to: zonesURL)
                startLongLived()
            }
            for failure in sent.failedZoneSaves { await tell(.note("a box was not made: \(Self.text(failure.error))")) }
        case .sentRecordZoneChanges(let sent):
            for record in sent.savedRecords { await saved(record) }
            for failure in sent.failedRecordSaves { await failed(failure.record.recordID, failure.error) }
            for id in sent.deletedRecordIDs { await tell(.removed(name: id.recordName)) }
            for (id, error) in sent.failedRecordDeletes where error.code == .unknownItem || error.code == .zoneNotFound { await tell(.removed(name: id.recordName)) }
        default: break
        }
    }
}
#endif
