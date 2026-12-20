import PendantKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var journal: Journal
    @State private var showsReceiver = false

    var body: some View {
        NavigationStack {
            List {
                if !errors.isEmpty {
                    Section("Problems") {
                        ForEach(errors, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                    }
                }
                Section {
                    LabeledContent("Pendant", value: pendant)
                    LabeledContent("Pages", value: model.ledger == nil ? "opening" : "\(model.storedPages.formatted()) stored, \((model.uploader?.waiting ?? 0).formatted()) waiting for the Mac")
                    LabeledContent("Last page", value: time(model.lastPage))
                    LabeledContent("Last answer from the Mac", value: time(model.uploader?.lastAnswer))
                } footer: {
                    Text(hint)
                }
                Section {
                    Button("Add Pendant") { model.addPendant() }
                        .disabled(model.step != .addPendant && model.step != .collect)
                    Button("Sync now") { model.syncNow() }
                        .disabled(model.step != .collect)
                    Button("Send log") { model.sendLog() }
                        .disabled(model.uploader?.maySendLog != true)
                }
                Section("Log") {
                    ForEach(journal.recent, id: \.self) { Text($0).font(.caption.monospaced()) }
                }
            }
            .navigationTitle("Pendant Test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Receiver") { showsReceiver = true } }
            .sheet(isPresented: $showsReceiver) { ReceiverView(model: model) }
        }
    }

    private func time(_ date: Date?) -> String {
        guard let date else { return "none" }
        let clock = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits).locale(Locale(identifier: "en_GB")))
        return Calendar.current.isDateInToday(date) ? clock : "\(date.formatted(.dateTime.day().month())) \(clock)"
    }

    private var pendant: String {
        guard let client = model.collector?.client, model.step == .collect else { return "not added" }
        let state = switch client.state {
        case .ready: "connected"
        case .bluetoothUnavailable: "Bluetooth is off"
        case .unauthorized: "Bluetooth is not allowed"
        case .disabled: "off"
        default: client.isWaitingForPendant ? "not in range" : "connecting"
        }
        return client.state == .ready ? state + (client.batteryPercent.map { ", battery \($0)%" } ?? "") : state
    }

    private var hint: String {
        switch model.step {
        case .waitForFirstUnlock: "The app waits until the iPhone is unlocked."
        case .getTheID: model.askingTheMac ? "The app asks the Mac for the Pendant ID." : "Press Receiver and give the address and the key of the Mac. Then you can add the Pendant."
        case .stopIDDiffers: "The app has stopped."
        case .addPendant: "The app has the Pendant ID. Now press Add Pendant."
        case .collect: "You can close the app. It collects in the background."
        }
    }

    private var errors: [String] {
        var all = Notice.allCases.filter(model.problems.contains).map(\.text)
        if let problem = model.openingProblem { all.append(problem) }
        if let problem = model.problem { all.append(problem) }
        if let network = model.uploader?.networkProblem, model.problem == nil { all.append("The last upload did not reach the Mac (\(network)). The app tries again.") }
        if let refused = model.uploader?.refused, refused > 0 { all.append("Pages that the Mac refused: \(refused). They stay on this iPhone. The log says why.") }
        if model.collector?.client.pageVaultError != nil { all.append("A page could not be stored on this iPhone. Look at the free space.") }
        return all
    }
}

/// The address and the key of the receiver on the Mac.
struct ReceiverView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var key = ""
    @State private var wrong: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Address") {
                    TextField("100.64.0.1:8765", text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .accessibilityLabel("Address")
                }
                Section {
                    // Not a SecureField: iOS would offer to store the key in Passwords, which other devices can read too.
                    TextField("64 characters", text: $key).accessibilityLabel("Key").privacySensitive()
                } header: {
                    Text("Key")
                } footer: {
                    Text("The receiver on the Mac keeps it in the file receiver.key. Leave this empty to keep the saved key.")
                }
                if let wrong { Text(wrong).foregroundStyle(.red) }
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .navigationTitle("Receiver")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        wrong = model.saveReceiver(address: address, key: key)
                        if wrong == nil { dismiss() }
                    }
                }
            }
            .onAppear { address = model.savedAddress }
        }
    }
}
