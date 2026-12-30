import SwiftUI

/// The one main action of a screen.
public struct MainButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduce
    private let wide: Bool

    /// `wide`: as wide as its place, for the iPhone.
    public init(wide: Bool = true) { self.wide = wide }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Color.lookOnPrimary)
            .padding(.vertical, wide ? 16 : 9)
            .padding(.horizontal, Space.s6)
            .frame(maxWidth: wide ? .infinity : nil)
            .background(Color.lookPrimary, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.4)
            .scaleEffect(configuration.isPressed && !reduce ? 0.97 : 1)
            .animation(LookMotion.change(.small, reduce: reduce), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

/// "Skip for now" and other second actions.
public struct QuietButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(Color.lookSoftInk)
            .padding(.vertical, Space.s3)
            .padding(.horizontal, Space.s4)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == MainButtonStyle {
    public static var lookMain: MainButtonStyle { MainButtonStyle() }
    public static var lookMainCompact: MainButtonStyle { MainButtonStyle(wide: false) }
}

extension ButtonStyle where Self == QuietButtonStyle {
    public static var lookQuiet: QuietButtonStyle { QuietButtonStyle() }
}
