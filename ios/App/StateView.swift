import PendantKit
import SwiftUI

/// Is everything well? The Pendant, the Mac, and how long this app still works.
struct StateView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: LibraryStore
    @ObservedObject var quick: QuickTextMaker
    @ObservedObject var journal: Journal
    @Environment(\.dismiss) private var dismiss
    @State private var showsLink = false
    @State private var asksTrip = false
    @State private var asksTest = false
    @State private var asksCopyTest = false
    @State private var asksClash = false

    var body: some View {
        NavigationStack {
            List {
                if !model.allProblems.isEmpty {
                    Section("Problems") {
                        ForEach(model.allProblems, id: \.self) { Problem(text: $0) }
                        if model.hasClash {
                            Button("Keep both and go on") { asksClash = true }
                                .alert("Two pages have the same number", isPresented: $asksClash) {
                                    Button("Cancel", role: .cancel) {}
                                    Button("Keep both") { model.releaseClash() }
                                } message: { Text("Both stay on this iPhone. After this, the space of the Pendant can be freed again, also for these pages.") }
                        }
                    }
                }
                Section {
                    LabeledContent("Connection", value: model.pendantText)
                    if let battery = model.collector?.client.batteryPercent { LabeledContent("Battery", value: "\(battery)%") }
                    LabeledContent("Last copy", value: model.lastPage.map(ClockTime.text) ?? "none")
                    if let used = model.collector?.client.deviceStatus?.usedPages { LabeledContent("Audio on the Pendant", value: ClockTime.minutes(FreeingGate.audio(inPages: used))) }
                    if let progress = model.collector?.progress {
                        VStack(alignment: .leading) {
                            LabeledContent("Copying", value: progress.text)
                            ProgressView(value: progress.share)
                        }
                    } else {
                        if let last = model.collector?.lastSync {
                            LabeledContent("Last check", value: "\(ClockTime.text(last)), \(model.collector?.lastSyncWasComplete == true ? "complete" : "stopped early")")
                        }
                        Button("Sync now") { model.syncNow() }.disabled(model.step != .collect)
                    }
                    Button("Add Pendant") { model.addPendant() }.disabled((model.step != .addPendant || model.macCollects) && model.step != .collect)
                } header: { Text("Pendant") } footer: {
                    if model.collector?.progress != nil {
                        Text("Keep the Pendant near this iPhone and the app open. If the connection ends, the copy "
                            + (model.showsCheckpoints ? "goes on from about the same place." : "begins again from the oldest audio."))
                    }
                }
                Section("Mac") {
                    LabeledContent("Last contact", value: model.uploader?.lastAnswer.map(ClockTime.text) ?? "none")
                    LabeledContent("Audio waiting", value: model.waitingText)
                    if library.waitingChanges > 0 { LabeledContent("Changes waiting", value: library.waitingChanges.formatted()) }
                    Button(model.hasLink ? "Link again" : "Link with the Mac") { showsLink = true }
                }
                QuickSettings(model: model, quick: quick)
                freeing
                GlassesState(glasses: model.glasses)
                Section {
                    if let end = model.signature?.end { LabeledContent("This app works until", value: end.formatted(.dateTime.day().month(.wide).year())) }
                    NavigationLink("Log") { LogView(model: model, journal: journal) }
                } header: { Text("App") } footer: {
                    if model.signature != nil { Text("Then it must be installed again from the Mac. The recordings stay on this iPhone.") }
                }
            }
            .navigationTitle("State")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $showsLink) { LinkView(model: model) }
        }
        .liveBar(model.live)
        .glassesBar(model.glasses)
    }

    private var freeing: some View {
        Section {
            Toggle("Free the Pendant's space", isOn: .init(get: { model.freeing.isOn }, set: { model.setFreeing($0, by: "the person") }))
                .disabled(!model.freeing.isOn && !model.mayTurnOnFreeing)
            Toggle("Also when the Mac cannot be reached", isOn: .init(get: { model.freeing.alsoWithoutMac }, set: { if $0 { asksTrip = true } else { model.setFreeingWithoutMac(false) } }))
            .disabled(!model.freeing.isOn)
            .alert("Free space without the Mac?", isPresented: $asksTrip) {
                Button("Cancel", role: .cancel) {}
                Button("Turn on", role: .destructive) { model.setFreeingWithoutMac(true) }
            } message: {
                Text("Then this iPhone has the only copy of those recordings until the Mac can be reached again. If you lose the iPhone before that, they are lost.")
            }
            if model.freeing.isOn, let last = model.collector?.client.lastCleanup, !last.isEmpty { Text(PhoneText.of(last)).font(.footnote).foregroundStyle(.secondary) }
            if model.freeTest != nil {
                LabeledContent("Test", value: "waits: \(model.freeTestWaits ?? "it begins soon")")
            } else {
                if let result = model.freeTestResult { Text(result).font(.footnote).foregroundStyle(.secondary) }
                if model.needsFreeTest {
                    Button(model.freeingTestPassed || model.isShownAsStopped || model.freeTestResult != nil ? "Test again" : "Test with \(FreeingTestPlan.usual) pages") { asksTest = true }
                        .disabled(model.step != .collect)
                        .alert("Test the freeing?", isPresented: $asksTest) {
                            Button("Cancel", role: .cancel) {}
                            Button("Test", role: .destructive) {
                                model.setFreeing(false, by: "the test")
                                model.askForFreeTest(FreeingTestPlan.usual, byPerson: true)
                            }
                        } message: {
                            Text("The Pendant then removes its \(FreeingTestPlan.usual) oldest pages, about 8 seconds of audio. The test runs one time, and only when the Mac has confirmed all audio on the Pendant. Both switches are off until you turn them on again.")
                        }
                }
            }
            if model.copyTestAsked != nil {
                LabeledContent("Test during a copy", value: model.copyTestRuns ? "it runs now" : "waits: \(model.copyTestWaits ?? "it begins soon")")
                if !model.copyTestRuns { Button("Do not test") { model.cancelCopyTest() } }
            } else {
                if let result = model.copyTestResult { Text(result).font(.footnote).foregroundStyle(.secondary) }
                if !model.needsFreeTest, !model.checkpointTestPassed {
                    Button("Test during a copy") { asksCopyTest = true }
                        .disabled(model.step != .collect || model.freeTest != nil)
                        .alert("Test during a copy?", isPresented: $asksCopyTest) {
                            Button("Cancel", role: .cancel) {}
                            Button("Test", role: .destructive) { model.askForCopyTest() }
                        } message: {
                            Text("This erases the \(FreeingTestPlan.usual) oldest pages from the Pendant, about 8 seconds of audio. The Mac has them. The Pendant is then read from its oldest audio on, and it must hold 30 minutes of audio or more. If the test goes well, a copy keeps its progress when the connection ends.")
                        }
                }
            }
        } header: { Text("Space") } footer: {
            Text((!model.needsFreeTest ? "" : "The first switch can be turned on only after a test that went well. ") + "The first switch removes from the Pendant only audio that the Mac has confirmed. The second one is for a long trip: when the Mac was not reached for 24 hours and the Pendant holds more than 6 hours of audio, it also removes audio that is only on this iPhone.")
        }
    }
}

private struct LogView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var journal: Journal

    var body: some View {
        List {
            Button("Send log to the Mac") { model.sendLog() }.disabled(model.uploader?.maySendLog != true)
            ForEach(journal.recent, id: \.self) { Text($0).font(.caption.monospaced()) }
        }
        .navigationTitle("Log")
    }
}

extension AppModel {
    var pendantText: String {
        guard let client = collector?.client, step == .collect else { return "not added" }
        return switch client.state {
        case .ready: "connected"
        case .bluetoothUnavailable: "Bluetooth is off"
        case .unauthorized: "Bluetooth is not allowed"
        case .disabled: "off"
        default: client.isWaitingForPendant ? "not in range" : "connecting"
        }
    }

    var hasClash: Bool { collector?.client.pageVaultError?.contains("have the same number") ?? false }

    var waitingText: String {
        guard let uploader, ledger != nil else { return "opening" }
        return uploader.waiting == 0 ? "none" : ClockTime.minutes(FreeingGate.audio(inPages: uploader.waiting))
    }

    /// Everything that the person should know, in plain words.
    var allProblems: [String] {
        // For these two, the reason is known here.
        var all = Notice.allCases.filter { problems.contains($0) && $0 != .storedPages && $0 != .freeing }.map(\.text)
        all += timedNotices.filter { $0.value <= .now && $0.key != .bluetoothOff }.keys.sorted { $0.rawValue < $1.rawValue }.map { $0.text(signature: signature) }
        if let shownFreeingProblem { all.append(shownFreeingProblem) }
        if let openingProblem { all.append(openingProblem) }
        if let problem { all.append(problem) }
        if let problem = library.fileProblem { all.append(problem) }
        if step == .waitForFirstUnlock { all.append("The app waits until the iPhone is unlocked.") }
        if macCollects { all.append(step == .collect ? "The Mac also tries to collect from the Pendant. Turn that off in its settings." : "The Mac still collects from the Pendant. Turn that off in its settings first.") }
        if let macProblem, macProblem != .wrongKey { all.append(uploader?.macIsReady == true ? macProblem.text : "The Pendant app on the Mac is not ready yet. This app collects, and tries again by itself.") }
        if let refused = uploader?.refused, refused > 0 { all.append("Pages that the Mac did not take: \(refused). They stay on this iPhone. Sync now tries them again.") }
        if let problem = collector?.client.pageVaultError { all.append(PhoneText.of(problem)) }
        if collector?.client.state == .bluetoothUnavailable, step == .collect { all.append("Bluetooth is off, so nothing is collected.") }
        return all
    }
}
