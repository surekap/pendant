import SwiftUI
import PendantKit

/// Menu bar commands. Every toolbar action is here too, with a shortcut where one is safe
/// (no bare keys, so typing in notes or search is never hijacked).
struct AppCommands: Commands {
    @ObservedObject var navigation: AppNavigation
    @ObservedObject var client: PendantClient
    @ObservedObject var sync: PendantSyncCoordinator
    @ObservedObject var background: BackgroundSync
    @ObservedObject var library: LibraryController
    @ObservedObject var settings: AppSettingsController
    @ObservedObject var phone: PhoneLinkController
    @FocusedValue(\.recordingActions) private var recording

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Import Audio…") {
                AppModel.shared.openMainWindow?()
                AppModel.shared.files.choose()
            }
            .keyboardShortcut("o")
        }
        CommandGroup(after: .sidebar) {
            Divider()
            Button("Library") { navigation.destination = .library }.keyboardShortcut("1")
            Button("Day") { navigation.destination = .day }.keyboardShortcut("2")
            Button("Speakers") { navigation.destination = .speakers }.keyboardShortcut("3")
            Button("Pendant") { navigation.destination = .pendant }.keyboardShortcut("4")
            Button("Live") { navigation.destination = .live }.keyboardShortcut("6")
            if settings.showMacRecording {
                Button("Record") { navigation.destination = .record }.keyboardShortcut("5")
            }
        }
        CommandMenu("Pendant") {
            Button("Sync Now") { background.syncNow() }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(client.state != .ready || sync.isSyncing)
            Button("Scan for Pendant") { client.scan() }
                .disabled(phone.collector == .iPhone || client.state == .disabled || client.state == .ready
                           || (!client.isWaitingForPendant
                               && (client.state == .connecting || client.state == .discoveringServices)))
        }
        CommandMenu("Recording") {
            Button("Transcribe Again") { recording?.transcribe?() }.disabled(recording?.transcribe == nil)
            Button("Summarize Again") { recording?.summarize?() }.disabled(recording?.summarize == nil)
            Divider()
            Button("Play / Pause") { recording?.togglePlayback?() }
                .keyboardShortcut("p").disabled(recording?.togglePlayback == nil)
            Button("Back 15 Seconds") { recording?.skipBack?() }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option]).disabled(recording?.skipBack == nil)
            Button("Forward 15 Seconds") { recording?.skipForward?() }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option]).disabled(recording?.skipForward == nil)
            Divider()
            Button("Split Recording at Current Position") { recording?.splitAtPlayhead?() }
                .keyboardShortcut("k").disabled(recording?.splitAtPlayhead == nil)
            Button("Merge with Next Conversation") { recording?.mergeWithNext?() }.disabled(recording?.mergeWithNext == nil)
            Divider()
            Button("Copy as Markdown") { recording?.copyMarkdown?() }
                .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(recording?.copyMarkdown == nil)
            Button("Show Audio in Finder") { recording?.showInFinder?() }.disabled(recording?.showInFinder == nil)
            Divider()
            Button("Delete Recording…") { recording?.delete?() }.disabled(recording?.delete == nil)
        }
    }
}
