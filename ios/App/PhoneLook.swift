import ChinwaggleUI
import SwiftUI
import UIKit

/// The new look on the iPhone: the colour of the controls and the serif titles of the navigation bar.
struct PhoneLook: ViewModifier {
    init() {
        // Before the first navigation bar exists. The system serif, as `Font.lookTitle`.
        func serif(_ style: UIFont.TextStyle, bold: Bool) -> UIFont {
            let base = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style)
            let descriptor = base.withDesign(.serif)?.withSymbolicTraits(bold ? .traitBold : []) ?? base
            return UIFont(descriptor: descriptor, size: 0)
        }
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: serif(.largeTitle, bold: true)]
        UINavigationBar.appearance().titleTextAttributes = [.font: serif(.headline, bold: true)]
    }

    func body(content: Content) -> some View {
        #if targetEnvironment(simulator)
        content.tint(Color.lookPrimary).task { await MadeUpScroll.run() }
        #else
        content.tint(Color.lookPrimary)
        #endif
    }
}

/// A list in the new look: the ground, and rows on the surface colour. A row with its own background keeps it.
struct LookList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        List { Group { content }.listRowBackground(Color.lookSurface) }
            .scrollContentBackground(.hidden)
            .background(Color.lookGround)
    }
}

/// A form in the new look: the ground, rows on the surface colour, and the colour of the controls (a sheet is its own window).
struct LookForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Form { Group { content }.listRowBackground(Color.lookSurface) }
            .scrollContentBackground(.hidden)
            .background(Color.lookGround)
            .tint(Color.lookPrimary)
    }
}

/// The title of a day in the list.
struct DayTitle: View {
    let text: String
    var body: some View {
        Text(text).font(.system(.title3, design: .serif).weight(.semibold)).foregroundStyle(Color.lookInk).textCase(nil).accessibilityAddTraits(.isHeader)
    }
}

/// The state of the recorder and the Mac at the top of the list. A tap opens the State screen.
struct PhoneStatusChip: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: LibraryStore
    let open: () -> Void

    var body: some View {
        let status = PhoneStatus.pick(problems: model.allProblems.count, hasLink: model.hasLink, macReached: (library.problem ?? model.macProblem) == nil,
                                      pendantReady: model.collector?.client.state == .ready, macCollects: model.macCollects)
        HStack(spacing: 6) {
            StatusChip(mood: status.mood, text: status.text, action: open)
            // A problem keeps its warning sign, also without Wag.
            if status.isProblem { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true) }
        }
        .fixedSize() // the navigation bar would cut the text away
    }
}

#if targetEnvironment(simulator)
/// `-madeUpScroll end`: the list on top goes to its end after a moment, for a picture of the lower part. Nobody scrolls in the simulator.
@MainActor
enum MadeUpScroll {
    static func run() async {
        guard UserDefaults.standard.string(forKey: "madeUpScroll") == "end" else { return }
        try? await Task.sleep(for: .seconds(3))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        guard let list = top.flatMap({ find(in: $0.view) }) else { return }
        // A list knows its true height only after it drew the rows, so one jump does not reach the end.
        for _ in 0..<4 {
            list.layoutIfNeeded()
            list.setContentOffset(CGPoint(x: 0, y: max(-list.adjustedContentInset.top, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)), animated: false)
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    private static func find(in view: UIView) -> UIScrollView? {
        if let list = view as? UICollectionView ?? view as? UITableView { return list }
        for part in view.subviews { if let list = find(in: part) { return list } }
        return nil
    }
}
#endif
