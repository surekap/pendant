#if canImport(AVFoundation)
import Domain
import Foundation

public extension RecordingInbox {
    /// A file on the Mac itself: the same parts and the same original as from the iPhone. The original goes first and the end
    /// part last. After a stop of the app, the same file completes it.
    nonisolated func add(_ url: URL, plan: ImportPlan) async throws {
        // After an import that was cut off, or another one of the same file: the first time stays, so that no recording has two.
        var plan = plan
        if let first = try await contents(of: plan.id).headers.first, first.number == 0 {
            (plan.start, plan.device) = (first.start.wall, first.deviceName)
            if let from = first.timeFrom { plan.timeFrom = from }
        }
        let final = plan
        let parts = try await Task.detached(priority: .userInitiated) { try final.parts(of: url) }.value
        // The iPhone sent the same file meanwhile, with its own time.
        if let first = try await contents(of: plan.id).headers.first, first.number == 0, first.start.wall != parts[0].header.start.wall { return try await add(url, plan: plan) }
        let bytes = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0, count = (bytes + InboxName.pieceBytes - 1) / InboxName.pieceBytes
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        for index in 0..<count {
            try await put([.piece(recording: plan.id, original: plan.sha256, index: index, count: count)], [try autoreleasepool { try file.read(upToCount: InboxName.pieceBytes) ?? Data() }])
        }
        guard try await wholeOriginals(of: plan.id).contains(plan.sha256) else { throw Problem.notStored }
        for from in stride(from: 0, to: parts.count, by: 100) {
            let some = parts[from..<min(from + 100, parts.count)]
            try await put(some.map { .part(recording: plan.id, number: $0.header.number) }, some.map { try $0.encoded() })
        }
    }

    /// At the start of the app: imports that a stop cut off after the original was here. The person need not do it again.
    nonisolated func finishFiles() async {
        for id in (try? await ids()) ?? [] {
            guard let headers = try? await contents(of: id).headers, let first = headers.first, first.number == 0, headers.last?.end == nil,
                  let original = first.original, (try? await wholeOriginals(of: id))?.contains(original.sha256) == true, ImportPlan.id(of: original.sha256) == id else { continue }
            let named = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\((original.name as NSString).pathExtension)")
            defer { try? FileManager.default.removeItem(at: named) }
            do {
                try await copyOriginal(original.sha256, of: id, to: named)
                try await add(named, plan: ImportPlan(name: original.name, sha256: original.sha256, start: first.start.wall, timeFrom: first.timeFrom ?? .person, device: first.deviceName))
            } catch { continue } // the person can import the file again
        }
    }

    /// A dropped file, after the person said yes. `again`: the person wants a deleted recording back. `importAgain`: for a row
    /// that an older app removed.
    nonisolated func take(_ url: URL, plan: ImportPlan, again: Bool, rows: Set<UUID>, importAgain: (UUID) async throws -> Void) async throws {
        if again { try await removeMark(plan.id) }
        do { try await add(url, plan: plan) } catch {
            if again { _ = try? await mark(plan.id, as: .deleted) } // it did not come back
            throw error
        }
        if try await state(of: plan.id, rows: rows)?.place == RecordingState.Place.notInLibrary { try await importAgain(plan.id) }
    }

    private func put(_ names: [InboxName], _ data: [Data]) throws {
        let answer = store(zip(names, data).map { BundledPage(name: $0.text, sha256: PendantPageLedger.sha256Hex($1), data: $1) }).answer
        for page in answer.pages {
            switch page.problem {
            case nil, PageAnswer.Problem.alreadyHere?: continue
            case PageAnswer.Problem.deleted?, PageAnswer.Problem.textOnly?: throw Problem.isDeleted
            // Another version of the app made it. It stays.
            case PageAnswer.Problem.conflict? where try wholeOriginals(of: names[0].recording).isEmpty == false: continue
            default: throw Problem.notStored
            }
        }
    }
}
#endif
