import Domain
import EventKit

/// Copies a task into the Reminders app. One way: ticking it off there does not tick it off here.
@MainActor
enum Reminders {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static func add(_ item: ActionItem, from recording: LibraryRecording?, authorize: () throws -> Void) async throws {
        let store = EKEventStore()
        guard try await store.requestFullAccessToReminders() else {
            throw Failure(errorDescription: "Allow Pendant under System Settings, Privacy & Security, Reminders.")
        }
        guard let list = store.defaultCalendarForNewReminders() else {
            throw Failure(errorDescription: "Reminders has no list to add to.")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list
        reminder.title = item.text
        reminder.notes = recording.map { "From “\($0.title)”, \($0.startedAt.formatted(date: .abbreviated, time: .shortened))" }
        try authorize()
        try store.save(reminder, commit: true)
    }
}
