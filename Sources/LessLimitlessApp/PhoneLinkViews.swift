import AppKit
import CoreImage.CIFilterBuiltins
import Domain
import PendantKit
import SwiftUI

/// Settings: who collects, and the link with the iPhone.
struct PhoneLinkSection: View {
    @EnvironmentObject private var phone: PhoneLinkController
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
            if phone.key == nil {
                Button("Link an iPhone") { phone.makeNewKey(); showsCode = true }
            } else {
                PhoneLinkLines()
                if let code = phone.linkCode {
                    DisclosureGroup("Link code", isExpanded: $showsCode) { PhoneLinkCodeView(text: code.text) }
                }
                HStack {
                    Button("Make a New Key…") { asksForNewKey = true }
                    Button("Remove iPhone…", role: .destructive) { asksToRemove = true }
                }
            }
            if let problem = phone.keyProblem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .confirmationDialog("Make a new key?", isPresented: $asksForNewKey) {
            Button("Make a New Key") { phone.makeNewKey(); showsCode = true }
        } message: {
            Text("The iPhone cannot reach this Mac until you scan the new link code.")
        }
        .confirmationDialog("Remove the iPhone?", isPresented: $asksToRemove) {
            Button("Remove iPhone", role: .destructive) { phone.removePhone(); showsCode = false }
        } message: {
            Text("Its key stops working at once. Recordings that it did not send yet stay on the iPhone.")
        }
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
        case .failed: "The port could not be opened. Trying again."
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
            Button("Copy Link Code") {
                let item = NSPasteboardItem()
                item.setString(text, forType: .string)
                // Programs that keep a history of the clipboard leave this out.
                item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([item])
            }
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
