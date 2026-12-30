import AppKit
import CoreImage.CIFilterBuiltins
import Domain
import PendantKit
import SwiftUI

/// Settings: who collects, and the link with the iPhone.
struct PhoneLinkSection: View {
    @EnvironmentObject private var phone: PhoneLinkController
    @EnvironmentObject private var settings: AppSettingsController
    @State private var asksForNewKey = false
    @State private var asksToRemove = false
    @State private var showsCode = false

    var body: some View {
        Section("iPhone") {
            Picker("Recordings come from", selection: Binding(get: { phone.collector }, set: { phone.setCollector($0) })) {
                Text("This Mac").tag(PendantCollector.mac)
                Text("iPhone").tag(PendantCollector.iPhone)
            }
            Text(phone.collector == .iPhone
                 ? "This Mac does not connect to the Pendant. The iPhone collects the recordings and sends them here."
                 : "The Pendant works with one device at a time. After a change, it needs a new pairing. Its recordings stay on it.")
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent("Transfer routes", value: phone.routes.label)
            LabeledContent("Transcription", value: settings.transcriptionMode.title)
            LabeledContent("Summaries", value: settings.summaryDestination ?? "On this Mac")
            LabeledContent("Rewrites", value: settings.rewriteDestination ?? "On this Mac")
            if phone.cloud.isAvailable { CloudLinkLines(cloud: phone.cloud) }
            if phone.key == nil {
                Button(phone.cloud.isAvailable ? "Link with a Code Instead (Tailscale)" : "Link an iPhone") { phone.makeNewKey(); showsCode = true }
            } else {
                PhoneLinkLines()
                AssistantOfferLines()
                if let code = phone.linkCode {
                    DisclosureGroup("Link code", isExpanded: $showsCode) { PhoneLinkCodeView(text: code.text) }
                }
                HStack {
                    Button("Make a New Key…") { asksForNewKey = true }
                    Button("Remove Tailscale Link…", role: .destructive) { asksToRemove = true }
                }
            }
            if let problem = phone.keyProblem { Text(problem).font(.caption).foregroundStyle(.red) }
            if let warning = AppProfileEnd.warning(end: AppProfileEnd.ofThisApp, now: .now) { Text(warning).font(.caption).foregroundStyle(.red) }
        }
        .confirmationDialog("Make a new key?", isPresented: $asksForNewKey) {
            Button("Make a New Key") { phone.makeNewKey(); showsCode = true }
        } message: {
            Text("Tailscale transfers will pause until you scan the new code.")
        }
        .confirmationDialog("Remove the Tailscale link?", isPresented: $asksToRemove) {
            Button("Remove Tailscale Link", role: .destructive) { phone.removePhone(); showsCode = false }
            if phone.cloud.isOn {
                Button("Stop Both Routes", role: .destructive) { phone.removePhone(stopBoth: true); showsCode = false }
            }
        } message: {
            Text(phone.cloud.isOn
                 ? "Removing the code leaves iCloud connected. Stopping both routes also turns off iCloud on this Mac. Unsent recordings stay on the iPhone."
                 : "The code stops working. Unsent recordings stay on the iPhone.")
        }
    }
}

/// The iCloud link. It sets itself up; the switch is only to turn it off.
private struct CloudLinkLines: View {
    @ObservedObject var cloud: CloudLinkController

    var body: some View {
        Toggle("Connect through iCloud", isOn: Binding(get: { cloud.isOn }, set: { cloud.set($0) }))
        if cloud.isOn {
            Text(cloud.status.text(on: .mac)).foregroundStyle(cloud.status.isProblem && cloud.status != .otherMac ? .red : .primary)
            if cloud.status.asksPerson { Button(cloud.status == .otherMac ? "Use This Mac Instead" : "Use iCloud Again") { cloud.goOn() } }
            if let last = cloud.lastCall { LabeledContent("Last message through iCloud", value: MenuTime.text(last, now: .now)) }
        }
        Text("The recordings go through your own iCloud storage, locked with a key that only your devices have. There is no code to copy.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// How the link is now.
private struct PhoneLinkLines: View {
    @EnvironmentObject private var phone: PhoneLinkController

    var body: some View {
        // So that "today" is right after midnight.
        TimelineView(.everyMinute) { context in
            VStack(spacing: 8) {
                LabeledContent("Link", value: state)
                LabeledContent("Last contact", value: phone.contact.last.map { MenuTime.text($0, now: context.date) } ?? "Not yet")
                LabeledContent("Pages received today", value: phone.contact.pagesToday(now: context.date).formatted())
            }
        }
    }

    private var state: String {
        switch phone.state {
        case .listening: "Ready for the iPhone"
        case .waitingForAddress: "Tailscale is not connected on this Mac"
        case .failed(let reason): "\(reason). Trying again."
        case .stopped: phone.key == nil ? "No iPhone is linked" : "Starting"
        }
    }
}

private struct PhoneLinkCodeView: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Image(nsImage: image).interpolation(.none).resizable().frame(width: 220, height: 220)
                    .padding(12).background(.white) // a camera needs the white edge, also in dark mode
                    .accessibilityLabel("Link code as a QR code")
            }
            Text("Scan this with the Pendant app on the iPhone, or copy the code and paste it there. Anybody on your Tailscale network who has this code can read your recordings.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Copy Link Code") { NSPasteboard.general.copyConcealed(text) }
        }
        .padding(.top, 6)
    }

    private var image: NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}

/// The Pendant page while the iPhone collects.
struct PhoneStateView: View {
    let savedBytes: Int64?
    @EnvironmentObject private var sync: PendantSyncCoordinator

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                FeatureHeader(symbol: "iphone", title: "The iPhone collects", subtitle: "This Mac does not connect to the Pendant")
                GroupBox {
                    VStack(spacing: 8) {
                        PhoneLinkLines()
                        LabeledContent("Saved on this Mac", value: savedBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "—")
                    }.padding(8)
                } label: { Label("iPhone", systemImage: "iphone") }
                if sync.isSyncing {
                    ProgressView("Importing recordings…").controlSize(.small).font(.caption)
                } else if let text = sync.statusText {
                    Text(text).font(.caption).foregroundStyle(.secondary)
                }
                SettingsLink { Text("iPhone Settings…") }
            }
            .frame(maxWidth: 620)
            .padding(36)
        }
        .navigationTitle("Pendant")
    }
}
