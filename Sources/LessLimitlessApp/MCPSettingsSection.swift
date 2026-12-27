import AppKit
import Domain
import SwiftUI

struct MCPSettingsSection: View {
    let root: URL
    @State private var access = MCPAccess()
    @State private var restrictToTag = false
    @State private var tag = ""
    @State private var message: String?

    private var helper: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/chinwaggle-mcp").path
    }

    var body: some View {
        Section("AI assistants (MCP)") {
            Toggle("Allow read-only transcript access", isOn: Binding(get: { access.enabled }, set: changeAccess))
                .disabled(!access.enabled && (missingHelper || (restrictToTag && trimmedTag.isEmpty)))
            if access.enabled {
                LabeledContent(
                    "Sharing", value: access.tag.isEmpty ? "All ready transcripts" : "Tagged “\(access.tag)”")
                Text("Turn access off to change the scope. This stops new requests, including from open sessions.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Toggle("Only recordings with a tag", isOn: $restrictToTag)
                if restrictToTag { TextField("Tag", text: $tag, prompt: Text("Project name")) }
            }
            Text(
                "Assistants can search titles and read visible transcript lines with times and speakers, including future matches. Audio and notes stay out. Your AI app may send text to its provider."
            )
            .font(.caption).foregroundStyle(.secondary)
            if missingHelper {
                Text("The MCP helper is missing. Install a Mac build that includes it.").foregroundStyle(.secondary)
            } else {
                HStack {
                    Button("Copy ChatGPT & Codex command") {
                        let quoted = helper.replacingOccurrences(of: "'", with: "'\\''")
                        copy(
                            "codex mcp add chinwaggle -- '\(quoted)' --app",
                            "Paste into Terminal once, then start a new session.")
                    }
                    Button("Copy MCP config") {
                        let config = [
                            "mcpServers": ["chinwaggle": ["command": helper, "args": ["--app"]] as [String: Any]]
                        ]
                        if let data = try? JSONSerialization.data(
                            withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes])
                        {
                            copy(String(decoding: data, as: UTF8.self), "Copied the local server configuration.")
                        }
                    }
                }
            }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { refresh() }
    }

    private var trimmedTag: String { tag.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var missingHelper: Bool { !FileManager.default.isExecutableFile(atPath: helper) }

    private func refresh() {
        access = MCPAccess.load(in: root)
        tag = access.tag
        restrictToTag = !tag.isEmpty
    }

    private func changeAccess(_ enabled: Bool) {
        var next = access
        next.enabled = enabled
        if enabled {
            guard !restrictToTag || !trimmedTag.isEmpty else { return }
            next.tag = restrictToTag ? trimmedTag : ""
        }
        do {
            try next.save(in: root)
            refresh()
            message = nil
        } catch {
            message = "Could not save this permission. Check access to the library folder."
        }
    }

    private func copy(_ value: String, _ confirmation: String) {
        NSPasteboard.general.clearContents()
        message = NSPasteboard.general.setString(value, forType: .string) ? confirmation : "Could not copy."
    }
}
