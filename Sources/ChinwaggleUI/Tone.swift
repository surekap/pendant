import Foundation

/// One colour of the look, as 0xRRGGBB for a light and for a dark screen.
public struct Tone: Equatable, Sendable {
    public let light: UInt32
    public let dark: UInt32

    public init(light: UInt32, dark: UInt32) {
        self.light = light
        self.dark = dark
    }

    public func value(dark isDark: Bool) -> UInt32 { isDark ? dark : light }

    /// The parts of 0xRRGGBB, each from 0 to 1.
    public static func parts(_ value: UInt32) -> (red: Double, green: Double, blue: Double) {
        (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    /// The relative luminance of WCAG 2.
    public static func luminance(_ value: UInt32) -> Double {
        func linear(_ part: Double) -> Double { part <= 0.03928 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4) }
        let all = parts(value)
        return 0.2126 * linear(all.red) + 0.7152 * linear(all.green) + 0.0722 * linear(all.blue)
    }

    /// The contrast of WCAG 2, from 1 to 21. Main text needs 7 or more here, second text 4.5 or more.
    public static func contrast(_ one: UInt32, _ other: UInt32) -> Double {
        let high = max(luminance(one), luminance(other)), low = min(luminance(one), luminance(other))
        return (high + 0.05) / (low + 0.05)
    }
}
