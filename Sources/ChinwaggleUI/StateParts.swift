import SwiftUI

/// An empty or a waiting state: Wag, one large line and the plain fact. Without Wag it is the plain fact alone.
public struct WagNote: View {
    private let mood: WagMood
    private let saying: Saying
    @AppStorage(WagSwitch.key) private var showsWag = true

    public init(mood: WagMood, saying: Saying) {
        self.mood = mood
        self.saying = saying
    }

    public var body: some View {
        VStack(spacing: Space.s2) {
            if showsWag { Wag(mood: mood, size: 96, seat: true).padding(.bottom, Space.s4) }
            Text(saying.title(showsWag: showsWag)).font(.lookTitle(.card)).foregroundStyle(Color.lookInk)
            if let detail = saying.detail(showsWag: showsWag) { Text(detail).font(.callout).foregroundStyle(Color.lookSoftInk) }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(Space.s8)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// The state of the recorder and the Mac in one line, with Wag. A tap opens the details.
/// VoiceOver reads the text, not the mood.
public struct StatusChip: View {
    private let mood: WagMood
    private let text: String
    private let level: Double?
    private let action: () -> Void
    @AppStorage(WagSwitch.key) private var showsWag = true
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(mood: WagMood, text: String, level: Double? = nil, action: @escaping () -> Void) {
        self.mood = mood
        self.text = text
        self.level = level
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s2) {
                if showsWag { Wag(mood: mood, level: level, size: 28) } else { Circle().fill(Color.lookLime).frame(width: 8, height: 8).padding(.leading, Space.s2) }
                Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(Color.lookOnChip).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
            }
            .padding(.leading, Space.s2)
            .padding(.trailing, Space.s4)
            .padding(.vertical, 6)
            .frame(minHeight: 38)
            .background(Color.lookChip, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text)
        .accessibilityHint("Shows the details")
    }
}
