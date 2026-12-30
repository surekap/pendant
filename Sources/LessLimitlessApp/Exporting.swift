import AppKit
import CoreTransferable
import Domain
import PendantKit
import UniformTypeIdentifiers

/// ShareLink can request the payload long after the menu was opened.
struct SharedRecording: Transferable {
    let row: LibraryRecording
    let access: RecordingAccess

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .utf8PlainText) { item in
            try item.access.require([item.row])
            return Data(item.row.markdown().utf8)
        }
    }
}

/// Putting text where the user can send or keep it.
@MainActor
enum Exporting {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Asks where to save, as Markdown or plain text. `text` is given `true` for plain text.
    static func save(name: String, text: (_ plain: Bool) throws -> String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText]
        panel.showsContentTypes = true
        panel.nameFieldStringValue = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try text(url.pathExtension.lowercased() == "txt").write(to: url, atomically: true, encoding: .utf8) }
        catch { NSAlert(error: error).runModal() }
    }
}
