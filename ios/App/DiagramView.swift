import ChinwaggleUI
import LinkPresentation
import PendantKit
import SwiftUI
import UIKit

/// Draws a diagram with the app's own lines and letters. The answer, the whole screen and the shared picture all use this one.
@MainActor
struct DiagramPicture {
    let diagram: Diagram
    let layout: DiagramLayout
    private let words: [NSAttributedString], labels: [NSAttributedString?]
    private let unit: CGFloat
    private static let padding = CGSize(width: 10, height: 7)

    init(_ diagram: Diagram, size: UIContentSizeCategory = .large) {
        let traits = UITraitCollection(preferredContentSizeCategory: size)
        let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits), small = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        let unit = font.pointSize / 15, widest = min(150 * unit, 300), middle = NSMutableParagraphStyle()
        middle.alignment = .center
        func text(_ text: String, _ font: UIFont, _ color: Color) -> NSAttributedString { NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor(color), .paragraphStyle: middle]) }
        let parents = Set(diagram.lines.map(\.from))
        words = diagram.boxes.enumerated().map { place, box in
            let isMain = diagram.kind == .mindMap && (parents.contains(place) || diagram.beginnings.contains(place))
            return text(box, isMain ? .systemFont(ofSize: font.pointSize, weight: .semibold) : font, isMain ? .lookOnPrimary : .lookInk)
        }
        labels = diagram.lines.map { $0.text.map { text($0, small, .lookInk) } }
        func measure(_ text: NSAttributedString, _ width: CGFloat) -> CGSize {
            let size = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).size
            return CGSize(width: ceil(size.width) + 1, height: ceil(size.height) + 1)
        }
        layout = DiagramLayout(diagram, boxes: words.map { let one = measure($0, widest); return CGSize(width: max(one.width, 24 * unit) + Self.padding.width * 2 * unit, height: one.height + Self.padding.height * 2 * unit) },
                               labels: labels.map { $0.map { measure($0, widest * 0.8) } }, unit: unit)
        (self.diagram, self.unit) = (diagram, unit)
    }

    /// Into the context that is open now, in the size of `layout`. The colours follow the traits that are current.
    func draw() {
        let line = UIColor(Color.lookPrimary)
        line.withAlphaComponent(0.65).setStroke()
        line.setFill()
        for way in layout.ways {
            guard let start = way.points.first, let end = way.points.last else { continue }
            let path = UIBezierPath()
            path.lineWidth = 1.5 * unit
            path.lineJoinStyle = .round
            path.move(to: start)
            if way.isCurve {
                let middle = (start.x + end.x) / 2
                path.addCurve(to: end, controlPoint1: CGPoint(x: middle, y: start.y), controlPoint2: CGPoint(x: middle, y: end.y))
                path.stroke()
                continue
            }
            for point in way.points.dropFirst() { path.addLine(to: point) }
            path.stroke()
            let head = UIBezierPath()
            head.move(to: end)
            head.addLine(to: CGPoint(x: end.x - 4 * unit, y: end.y - 7 * unit))
            head.addLine(to: CGPoint(x: end.x + 4 * unit, y: end.y - 7 * unit))
            head.close()
            head.fill()
        }
        for (way, text) in zip(layout.ways, labels) {
            guard let place = way.label, let text else { continue }
            UIColor(Color.lookGround).setFill()
            UIBezierPath(roundedRect: place.insetBy(dx: -3 * unit, dy: 0), cornerRadius: 4 * unit).fill()
            text.draw(with: place, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        for (place, box) in layout.boxes.enumerated() {
            let isMain = words[place].attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == UIColor(Color.lookOnPrimary)
            let isQuestion = diagram.kind == .steps && ["?", "？", "؟"].contains(diagram.boxes[place].suffix(1)), radius = (isQuestion ? min(box.height / 2, 22 * unit) : 9 * unit)
            let shape = UIBezierPath(roundedRect: box, cornerRadius: radius)
            UIColor(isMain ? Color.lookPrimary : .lookSurface).setFill()
            shape.fill()
            if !isMain {
                UIColor(diagram.kind == .steps ? Color.lookPrimary : .lookLine).setStroke()
                shape.lineWidth = 1.2 * unit
                shape.stroke()
            }
            let inside = box.insetBy(dx: Self.padding.width * unit, dy: Self.padding.height * unit)
            words[place].draw(with: inside, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
    }

    /// For other people, so always light and in the usual size. The mark of a draft is a part of the picture.
    static func shared(_ diagram: Diagram, usedDraft: Bool) -> UIImage {
        let one = DiagramPicture(diagram), edge: CGFloat = 20, width = max(one.layout.size.width, 300)
        // On a screen, a wide picture becomes small. Its mark must still be readable.
        let large = max(1, width / 600, one.layout.size.height / 1_600)
        func text(_ text: String, _ font: UIFont, _ color: Color) -> (NSAttributedString, CGFloat) {
            let new = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor(color)])
            return (new, text.isEmpty ? 0 : ceil(new.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height) + 12)
        }
        let title = text(diagram.title, .systemFont(ofSize: 18 * large, weight: .bold), .lookInk), mark = text(usedDraft ? QuickShare.mark : "", .systemFont(ofSize: 13 * large, weight: .semibold), .lookInk)
        let size = CGSize(width: width + edge * 2, height: title.1 + one.layout.size.height + mark.1 + edge * 2), traits = UITraitCollection(userInterfaceStyle: .light)
        let format = UIGraphicsImageRendererFormat()
        // A long diagram must not fill the memory.
        (format.scale, format.opaque) = (min(3, 8_000 / max(size.width, size.height), sqrt(16_000_000 / (size.width * size.height))), true)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            traits.performAsCurrent {
                UIColor(Color.lookGround).setFill()
                context.fill(CGRect(origin: .zero, size: size))
                title.0.draw(with: CGRect(x: edge, y: edge, width: width, height: title.1), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                mark.0.draw(with: CGRect(x: edge, y: size.height - edge - mark.1 + 12, width: width, height: mark.1), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                context.cgContext.translateBy(x: edge + (width - one.layout.size.width) / 2, y: edge + title.1)
                one.draw()
            }
        }
    }
}

/// The drawing in any size, always sharp.
final class DiagramCanvas: UIView {
    private(set) var picture: DiagramPicture
    private var size: UIContentSizeCategory

    init(_ diagram: Diagram, size: UIContentSizeCategory) {
        (picture, self.size) = (DiagramPicture(diagram, size: size), size)
        super.init(frame: CGRect(origin: .zero, size: picture.layout.size))
        (isOpaque, contentMode, backgroundColor) = (false, .redraw, .clear)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: Self, _) in view.setNeedsDisplay() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// True when something is new.
    @discardableResult func show(_ diagram: Diagram, size: UIContentSizeCategory) -> Bool {
        guard diagram != picture.diagram || size != self.size else { return false }
        (picture, self.size) = (DiagramPicture(diagram, size: size), size)
        setNeedsDisplay()
        return true
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), picture.layout.size.width > 0 else { return }
        context.scaleBy(x: bounds.width / picture.layout.size.width, y: bounds.height / picture.layout.size.height)
        picture.draw()
    }
}

/// All of the diagram, as large as the answer has room.
private struct DiagramInAnswer: UIViewRepresentable {
    let diagram: Diagram
    static let highest: CGFloat = 480

    func makeUIView(context: Context) -> DiagramCanvas {
        let view = DiagramCanvas(diagram, size: .large)
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: DiagramCanvas, context: Context) { view.show(diagram, size: .large) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DiagramCanvas, context: Context) -> CGSize? {
        let size = uiView.picture.layout.size, scale = min(1, (proposal.width ?? size.width) / size.width, Self.highest / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}

/// The whole screen, with two fingers or a double tap to zoom.
private struct DiagramZoom: UIViewRepresentable {
    let diagram: Diagram
    let size: UIContentSizeCategory
    let zoom: Zoom

    @MainActor final class Zoom {
        fileprivate weak var view: Scroll?
        func by(_ factor: CGFloat) { if let view { view.setZoomScale(min(view.maximumZoomScale, max(view.minimumZoomScale, view.zoomScale * factor)), animated: true) } }
    }

    func makeUIView(context: Context) -> Scroll {
        let view = Scroll(DiagramCanvas(diagram, size: size))
        zoom.view = view
        return view
    }
    func updateUIView(_ view: Scroll, context: Context) { view.show(diagram, size) }

    final class Scroll: UIScrollView, UIScrollViewDelegate {
        private let canvas: DiagramCanvas
        private var fitted = CGSize.zero

        init(_ canvas: DiagramCanvas) {
            self.canvas = canvas
            super.init(frame: .zero)
            delegate = self
            addSubview(canvas)
            contentSize = canvas.bounds.size
            canvas.accessibilityElements = elements()
            let tap = UITapGestureRecognizer(target: self, action: #selector(twice))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        func show(_ diagram: Diagram, _ size: UIContentSizeCategory) {
            guard canvas.show(diagram, size: size) else { return }
            zoomScale = 1
            canvas.frame = CGRect(origin: .zero, size: canvas.picture.layout.size)
            (contentSize, fitted) = (canvas.bounds.size, .zero)
            canvas.accessibilityElements = elements()
            setNeedsLayout()
        }

        /// Each box, with what comes after it.
        private func elements() -> [UIAccessibilityElement] {
            let diagram = canvas.picture.diagram, order = diagram.kind == .steps ? diagram.layers.flatMap { $0 } : Array(diagram.boxes.indices)
            return order.map { box in
                let one = UIAccessibilityElement(accessibilityContainer: canvas)
                one.accessibilityLabel = diagram.spoken(box)
                one.accessibilityTraits = .staticText
                one.accessibilityFrameInContainerSpace = canvas.picture.layout.boxes[box]
                return one
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = canvas.picture.layout.size
            if bounds.size != fitted, bounds.width > 0, bounds.height > 0 {
                fitted = bounds.size
                let fits = min(1, bounds.width / size.width, bounds.height / size.height)
                (minimumZoomScale, maximumZoomScale) = (fits, 3)
                // Words that nobody can read are no beginning.
                zoomScale = max(fits, 0.6)
                sharpen()
            }
            // A small one is in the middle.
            let new = UIEdgeInsets(top: max(0, (bounds.height - contentSize.height) / 2), left: max(0, (bounds.width - contentSize.width) / 2), bottom: 0, right: 0)
            if new != contentInset { contentInset = new }
        }

        /// Not more dots than the memory can take.
        private func sharpen() {
            let size = canvas.picture.layout.size, dots = min(traitCollection.displayScale * max(1, zoomScale), sqrt(24_000_000 / (size.width * size.height)), 16_000 / max(size.width, size.height))
            guard abs(canvas.contentScaleFactor - dots) > 0.01 else { return }
            canvas.contentScaleFactor = dots
            canvas.setNeedsDisplay()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { setNeedsLayout() }
        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) { sharpen() }

        @objc private func twice(_ tap: UITapGestureRecognizer) {
            if zoomScale > max(minimumZoomScale, 0.6) + 0.01 { return setZoomScale(max(minimumZoomScale, 0.6), animated: true) }
            let place = tap.location(in: canvas), size = CGSize(width: bounds.width / 2, height: bounds.height / 2)
            zoom(to: CGRect(x: place.x - size.width / 2, y: place.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}

/// What the app must know before a picture of an answer goes out.
struct AnswerSharing {
    var usedDraft = false
    /// Why the person should think again. It is asked at the tap, because a mark can be new.
    var notice: @MainActor () -> String? = { nil }
}

/// The only way in which a picture of a diagram goes out: a tap, the notice if there is one, and the share sheet of iOS.
private struct ShareDiagram: View {
    let diagram: Diagram
    let sharing: AnswerSharing
    @State private var notice: String?
    @State private var picture: Picture?
    private struct Picture: Identifiable { let id = UUID(), image: UIImage }

    var body: some View {
        Button("Share picture", systemImage: "square.and.arrow.up") {
            notice = sharing.notice()
            if notice == nil { make() }
        }
        .alert("Share this picture?", isPresented: .init(get: { notice != nil }, set: { if !$0 { notice = nil } }), presenting: notice) { _ in
            Button("Cancel", role: .cancel) {}
            Button("Share") { make() }
        } message: { Text($0) }
        .sheet(item: $picture) { Sheet(image: $0.image).presentationDetents([.medium, .large]) }
    }

    private func make() { picture = Picture(image: DiagramPicture.shared(diagram, usedDraft: sharing.usedDraft)) }

    /// The person sees on the share page what goes out.
    private final class Item: NSObject, UIActivityItemSource {
        private let image: UIImage
        init(_ image: UIImage) { self.image = image }
        func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { image }
        func activityViewController(_ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?) -> Any? { image }
        func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
            let data = LPLinkMetadata()
            (data.title, data.imageProvider) = ("Picture of a diagram", NSItemProvider(object: image))
            return data
        }
    }

    private struct Sheet: UIViewControllerRepresentable {
        let image: UIImage
        func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [Item(image)], applicationActivities: nil) }
        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
}

/// A diagram in an answer.
struct DiagramCard: View {
    let diagram: Diagram
    let sharing: AnswerSharing
    /// Before the end, nobody knows yet if a draft comes into the answer.
    let isComplete: Bool
    @State private var showsText = false
    @State private var isOpen = false
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        // With very large text, or in a very large diagram, a drawing of this width has no words that can be read.
        let whole = DiagramPicture(diagram).layout.size, isTooSmall = size.isAccessibilitySize || whole.width > 1_000 || whole.height > 1_400
        let isText = showsText || isTooSmall
        VStack(alignment: .leading, spacing: Space.s3) {
            if !diagram.title.isEmpty { Text(diagram.title).font(.headline).accessibilityAddTraits(.isHeader) }
            if isText { DiagramList(items: diagram.outline()) } else {
                Button { isOpen = true } label: { DiagramInAnswer(diagram: diagram).allowsHitTesting(false).frame(maxWidth: .infinity).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityElement()
                    .accessibilityLabel("Diagram\(diagram.title.isEmpty ? "" : ": \(diagram.title)"), \(diagram.boxes.count) boxes")
                    .accessibilityHint("Opens it on the whole screen")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { isOpen = true }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s4) { buttons(isTooSmall) }
                VStack(alignment: .leading, spacing: Space.s3) { buttons(isTooSmall) }
            }
            .font(.footnote).buttonStyle(.borderless)
        }
        .padding(Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: Radius.card).stroke(Color.lookLine) }
        .fullScreenCover(isPresented: $isOpen) { DiagramScreen(diagram: diagram, sharing: sharing, isComplete: isComplete) }
    }

    @ViewBuilder private func buttons(_ isTooSmall: Bool) -> some View {
        if isComplete { ShareDiagram(diagram: diagram, sharing: sharing) }
        if isTooSmall { Button("Show the diagram", systemImage: "arrow.up.left.and.arrow.down.right") { isOpen = true } } else {
            Button(showsText ? "Show the diagram" : "Show as text", systemImage: showsText ? "point.3.connected.trianglepath.dotted" : "list.bullet.indent") { showsText.toggle() }
        }
    }
}

/// The same facts as the drawing.
struct DiagramList: View {
    let items: [Diagram.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                    Text(item.mark).monospacedDigit().foregroundStyle(Color.lookSoftInk)
                    Text(verbatim: item.text)
                }
                .padding(.leading, CGFloat(min(item.depth, 6)) * 16)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct DiagramScreen: View {
    let diagram: Diagram
    let sharing: AnswerSharing
    let isComplete: Bool
    @State private var zoom = DiagramZoom.Zoom()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Not in the bar: these are words of the AI, and the bar speaks for the app.
                if !diagram.title.isEmpty { Text(verbatim: diagram.title).font(.headline).lineLimit(2).padding(Space.s3).accessibilityAddTraits(.isHeader) }
                DiagramZoom(diagram: diagram, size: UIContentSizeCategory(size), zoom: zoom)
            }
                .background(Color.lookGround)
                .navigationTitle("Diagram")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom.by(1 / 1.5) }
                        Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom.by(1.5) }
                        Spacer()
                        if isComplete { ShareDiagram(diagram: diagram, sharing: sharing) }
                    }
                }
        }
        .tint(Color.lookPrimary)
    }
}

extension Diagram {
    /// One box for VoiceOver: a person who does not see the lines hears where they go.
    func spoken(_ box: Int) -> String {
        let next = children(of: box).map { ($0.text.map { $0 + ": " } ?? "") + boxes[$0.to] }
        if kind == .steps { return boxes[box] + (next.isEmpty ? "" : ". Next: " + next.joined(separator: ", ")) }
        let parent = lines.first { $0.to == box }.map { ". Belongs to \(boxes[$0.from])" } ?? ""
        return boxes[box] + parent + (next.isEmpty ? "" : ". \(next.count) \(next.count == 1 ? "box comes" : "boxes come") from it")
    }
}

extension Assistant {
    /// A later answer can repeat what an earlier one of its session found. So all until this one counts.
    func sharing(of turn: AssistantSession.Turn) -> AnswerSharing {
        let unknown = "This iPhone cannot tell now if a recording that this answer used is Private."
        guard let turns = sessions.lazy.map(\.turns).first(where: { $0.contains { $0.id == turn.id } }), let last = turns.firstIndex(where: { $0.id == turn.id }) else { return AnswerSharing(usedDraft: true) { unknown } }
        let used = turns[...last].flatMap { $0.sources ?? [] }
        return AnswerSharing(usedDraft: turns[...last].contains(where: \.usedDraft)) { [weak self] in
            guard !used.isEmpty else { return nil }
            return switch self?.sources()?.arePrivate(used) {
            case false?: nil
            case true?: "This answer used words of a recording that is Private now."
            default: unknown
            }
        }
    }
}
