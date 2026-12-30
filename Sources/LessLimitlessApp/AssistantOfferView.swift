import PendantKit
import SwiftUI

/// Settings: which servers and skills of this Mac the assistant on the iPhone can get. Nothing is ticked at first.
struct AssistantOfferLines: View {
    nonisolated static let key = "Pendant.assistantOffer"
    nonisolated static var chosen: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }

    @State private var isShown = false
    var body: some View {
        Button("Tools and Skills for the iPhone…") { isShown = true }
            .sheet(isPresented: $isShown) { AssistantOfferSheet() }
    }
}

private struct AssistantOfferSheet: View {
    @State private var found: AssistantOfferSource.Found?
    @State private var chosen = AssistantOfferLines.chosen
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                Text("Choose what the assistant on the iPhone can get from Claude Code on this Mac. Then open Tools and skills on the iPhone, and tap “Get from the Mac”. Only names, addresses and the texts of the skills go there. No key goes there: you sign in at each server on the iPhone.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let found {
                Section("Servers") {
                    if found.servers.isEmpty { Text("No remote server was found.").foregroundStyle(.secondary) }
                    ForEach(found.servers) { server in
                        Toggle(isOn: tick(server.id)) { Text(server.name); Text(server.address) }
                    }
                    if !found.left.isEmpty { Text("Not offered, because the address can have a key in it or is not safe: \(found.left.formatted())").font(.caption).foregroundStyle(.secondary) }
                }
                Section("Skills") {
                    if found.skills.isEmpty { Text("No skill was found.").foregroundStyle(.secondary) }
                    ForEach(found.skills) { one in
                        Toggle(isOn: tick(one.id)) {
                            Text(one.skill.name)
                            Text(one.skill.needsProgram ? "Some steps need a program and work only on the Mac." : one.skill.description).lineLimit(2)
                        }
                    }
                }
            } else { ProgressView() }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 560)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .task { found = await Task.detached { AssistantOfferSource().find() }.value }
    }

    private func tick(_ id: String) -> Binding<Bool> {
        Binding { chosen.contains(id) } set: { isOn in
            if isOn { chosen.insert(id) } else { chosen.remove(id) }
            UserDefaults.standard.set(chosen.sorted(), forKey: AssistantOfferLines.key)
        }
    }
}
