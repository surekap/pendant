import ChinwaggleUI
import PendantKit
import SwiftUI

/// A written answer. The app draws it from text only: a picture or a page in it is never loaded. The addresses are below it.
struct AnswerView: View {
    let text: String
    var isComplete = true
    /// The session has words of recordings or of servers. An address could carry them to somebody, so the person sees all of it first.
    var asksFirst = false
    var sharing = AnswerSharing()
    @State private var asked: URL?
    @Environment(\.openURL) private var open

    var body: some View {
        let answer = AnswerLinks(text, isComplete: isComplete)
        VStack(alignment: .leading, spacing: Space.s3) {
            ForEach(Array(AnswerBlock.blocks(of: answer.text, isComplete: isComplete).enumerated()), id: \.offset) { _, block in show(block) }
            if !answer.links.isEmpty {
                VStack(alignment: .leading, spacing: Space.s2) {
                    Text("From the web:").foregroundStyle(Color.lookSoftInk)
                    ForEach(answer.links, id: \.self) { link in
                        Button(link.name) { if asksFirst { asked = link.url } else { open(link.url) } }.buttonStyle(.borderless).accessibilityHint("Opens the page")
                    }
                }
                .font(.footnote)
            }
        }
        .textSelection(.enabled)
        .alert("Open this address?", isPresented: .init(get: { asked != nil }, set: { if !$0 { asked = nil } }), presenting: asked) { url in
            Button("Cancel", role: .cancel) {}
            Button("Open") { open(url) }
        } message: { Text($0.absoluteString) }
    }

    @ViewBuilder private func show(_ block: AnswerBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text)).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline).accessibilityAddTraits(.isHeader)
        case .paragraph(let text): Text(Self.inline(text))
        case .item(let depth, let mark, let text):
            HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                Text(mark).monospacedDigit().foregroundStyle(Color.lookSoftInk)
                Text(Self.inline(text))
            }
            .padding(.leading, CGFloat(depth) * 20)
            .accessibilityElement(children: .combine)
        case .quote(let text):
            Text(Self.inline(text)).foregroundStyle(Color.lookSoftInk).padding(.leading, Space.s3)
                .overlay(alignment: .leading) { Rectangle().fill(Color.lookLine).frame(width: 3) }
        case .code(let text):
            ScrollView(.horizontal) { Text(verbatim: text).font(.footnote.monospaced()).padding(Space.s3) }
                .background(Color.lookSurface, in: RoundedRectangle(cornerRadius: Radius.card))
        case .table(let head, let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: Space.s4, verticalSpacing: Space.s2) {
                    GridRow { ForEach(Array(head.enumerated()), id: \.offset) { _, cell in self.cell(cell).bold() } }
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        Divider()
                        GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, cell in self.cell(cell) } }
                    }
                }
                .padding(Space.s3)
            }
            .background(Color.lookSurface, in: RoundedRectangle(cornerRadius: Radius.card))
        case .line: Divider()
        case .diagram(let one): DiagramCard(diagram: one, sharing: sharing, isComplete: isComplete)
        case .list(let title, let items):
            if !title.isEmpty { Text(verbatim: title).font(.headline).accessibilityAddTraits(.isHeader) }
            if items.isEmpty { Text("The diagram in this answer cannot be shown.").foregroundStyle(Color.lookSoftInk) } else { DiagramList(items: items) }
        case .drawing: Label("Drawing a diagram", systemImage: "point.3.connected.trianglepath.dotted").foregroundStyle(Color.lookSoftInk)
        }
    }

    /// A long cell has several lines.
    private func cell(_ text: String) -> some View { Text(Self.inline(text)).font(.subheadline).frame(maxWidth: 220, alignment: .leading).fixedSize(horizontal: false, vertical: true) }

    /// Bold, italic and code. No text is a link. A picture stays its words: `Text` loads nothing.
    static func inline(_ text: String) -> AttributedString {
        guard var all = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return AttributedString(text) }
        for run in all.runs where run.imageURL != nil || run.link != nil { (all[run.range].imageURL, all[run.range].link) = (nil, nil) }
        return all
    }
}
