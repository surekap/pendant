import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The colours of the look (design section 6.2). The values match the website and the app icon.
/// Lime is never a text colour on a light ground: its contrast is too low there.
public enum Palette {
    public static let ground = Tone(light: 0xEEF2E6, dark: 0x0F1F10)
    public static let surface = Tone(light: 0xFBFCF9, dark: 0x162A17)
    public static let raised = Tone(light: 0xFFFFFF, dark: 0x1E3520)
    public static let ink = Tone(light: 0x0F1F10, dark: 0xF3F6EE)
    public static let softInk = Tone(light: 0x46554A, dark: 0xA9B2A9)
    public static let line = Tone(light: 0xD3DCCB, dark: 0x2A4230)
    /// The main button and the selected item.
    public static let primary = Tone(light: 0x17351C, dark: 0xC6F19D)
    public static let onPrimary = Tone(light: 0xEEF2E6, dark: 0x0F1F10)
    /// The line that plays, and the selected row.
    public static let highlight = Tone(light: 0xD9F2BE, dark: 0x2B4A22)
    public static let tag = Tone(light: 0xDFE6D4, dark: 0x223A25)
    /// The sidebar of the Mac window.
    public static let sidebar = Tone(light: 0xE4EADA, dark: 0x0B180C)
    /// The status chip.
    public static let chip = Tone(light: 0x17351C, dark: 0x1E3520)
    public static let onChip = Tone(light: 0xEEF2E6, dark: 0xF3F6EE)
    /// Wag, and the ground that Wag sits on. They are the same on a light and a dark screen, as on the icon.
    public static let lime = Tone(light: 0xC6F19D, dark: 0xC6F19D)
    public static let forest = Tone(light: 0x17351C, dark: 0x17351C)
    public static let deepForest = Tone(light: 0x0F1F10, dark: 0x0F1F10)
    /// The names of speakers. "You" is the first one.
    public static let speakers = [
        Tone(light: 0x23683A, dark: 0xA6E58F), Tone(light: 0x2F5E8A, dark: 0x93C4F0), Tone(light: 0x8A4B2F, dark: 0xF0B893),
        Tone(light: 0x6B3F8A, dark: 0xCFB0F0), Tone(light: 0x7A5A12, dark: 0xE9D08A), Tone(light: 0x1F6670, dark: 0x8FDDE6)
    ]
}

extension Tone {
    /// The colour for the screen, which follows light and dark.
    public var color: Color {
        #if canImport(UIKit)
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? Self.platform(dark) : Self.platform(light) })
        #else
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? Self.platform(dark) : Self.platform(light) })
        #endif
    }

    #if canImport(UIKit)
    private static func platform(_ value: UInt32) -> UIColor {
        let all = parts(value)
        return UIColor(red: all.red, green: all.green, blue: all.blue, alpha: 1)
    }
    #else
    private static func platform(_ value: UInt32) -> NSColor {
        let all = parts(value)
        return NSColor(srgbRed: all.red, green: all.green, blue: all.blue, alpha: 1)
    }
    #endif
}

extension Color {
    public static let lookGround = Palette.ground.color
    public static let lookSurface = Palette.surface.color
    public static let lookRaised = Palette.raised.color
    public static let lookInk = Palette.ink.color
    public static let lookSoftInk = Palette.softInk.color
    public static let lookLine = Palette.line.color
    public static let lookPrimary = Palette.primary.color
    public static let lookOnPrimary = Palette.onPrimary.color
    public static let lookHighlight = Palette.highlight.color
    public static let lookTag = Palette.tag.color
    public static let lookSidebar = Palette.sidebar.color
    public static let lookChip = Palette.chip.color
    public static let lookOnChip = Palette.onChip.color
    public static let lookLime = Palette.lime.color
    public static let lookForest = Palette.forest.color
    public static let lookDeepForest = Palette.deepForest.color

    /// The colour of a speaker's name. The same place gives the same colour.
    public static func lookSpeaker(_ place: Int) -> Color { Palette.speakers[((place % Palette.speakers.count) + Palette.speakers.count) % Palette.speakers.count].color }
}
