import ChinwaggleUI
import PendantKit
import SwiftUI

/// All about the glasses on one page.
struct GlassesPage: View {
    @ObservedObject var glasses: Glasses
    @ObservedObject var live: Live

    init(app: AppModel) { (glasses, live) = (app.glasses, app.live) }

    var body: some View {
        LookList {
            Section {
                if let headset = glasses.headset {
                    LabeledContent("Name", value: headset.name)
                    LabeledContent("State", value: state)
                    Button("Choose another one") { glasses.forgetHeadset() }.disabled(glasses.isOn)
                } else {
                    Text("Connect your glasses in Settings > Bluetooth, and put them on. Your first personal note asks which headset they are.")
                }
            } footer: { if glasses.headset != nil { Text("After \u{201C}Choose another one\u{201D}, the next personal note asks which headset are your glasses.") } }
            GlassesSection(glasses: glasses) { EmptyView() }
            if glasses.headset != nil {
                Section {
                    Button("Show live text", systemImage: "dot.radiowaves.left.and.right") {
                        live.choose(LiveDevice.glassesID)
                        live.start()
                    }
                    .disabled(live.isBusy)
                } footer: { Text("The text of what you say, while you speak. The sound is also saved as a personal note.") }
            }
            Section { NavigationLink("Microphone test") { GlassesTestPage(glasses: glasses) } }
        }
        .navigationTitle("Glasses")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var state: String { glasses.isOn ? Glasses.text(glasses.state, isSilent: glasses.isSilent, wasHeard: glasses.wasHeard) : "chosen" }
}

private struct GlassesTestPage: View {
    @ObservedObject var glasses: Glasses
    @AppStorage(Glasses.callModeKey) private var isCallMode = false

    var body: some View {
        LookList {
            Section {
                Toggle("Record as in a phone call", isOn: $isCallMode).disabled(glasses.isOn)
            } footer: {
                Text("Try this if a personal note is silent. Other audio may sound quieter during recording.")
            }
        }
        .navigationTitle("Microphone test")
        .navigationBarTitleDisplayMode(.inline)
    }
}
