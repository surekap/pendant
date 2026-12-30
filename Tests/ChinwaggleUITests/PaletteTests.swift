import ChinwaggleUI
import XCTest

final class PaletteTests: XCTestCase {
    func testTheContrastFormula() {
        XCTAssertEqual(Tone.contrast(0x000000, 0xFFFFFF), 21, accuracy: 0.01)
        XCTAssertEqual(Tone.contrast(0x777777, 0x777777), 1, accuracy: 0.01)
    }

    func testMainTextIsReadableOnEachGround() {
        for dark in [false, true] {
            for ground in [Palette.ground, Palette.surface, Palette.raised, Palette.highlight, Palette.tag, Palette.sidebar] {
                XCTAssertGreaterThanOrEqual(Tone.contrast(Palette.ink.value(dark: dark), ground.value(dark: dark)), 7, "dark: \(dark), ground: \(ground)")
            }
            XCTAssertGreaterThanOrEqual(Tone.contrast(Palette.onPrimary.value(dark: dark), Palette.primary.value(dark: dark)), 7)
            XCTAssertGreaterThanOrEqual(Tone.contrast(Palette.onChip.value(dark: dark), Palette.chip.value(dark: dark)), 7)
        }
    }

    func testSecondTextIsReadableOnEachGround() {
        for dark in [false, true] {
            for ground in [Palette.ground, Palette.surface, Palette.raised, Palette.highlight, Palette.tag, Palette.sidebar] {
                XCTAssertGreaterThanOrEqual(Tone.contrast(Palette.softInk.value(dark: dark), ground.value(dark: dark)), 4.5, "dark: \(dark), ground: \(ground)")
            }
        }
    }

    func testSpeakerNamesAreReadableAlsoOnTheLineThatPlays() {
        for dark in [false, true] {
            for speaker in Palette.speakers {
                for ground in [Palette.ground, Palette.surface, Palette.highlight] {
                    XCTAssertGreaterThanOrEqual(Tone.contrast(speaker.value(dark: dark), ground.value(dark: dark)), 4.5, "dark: \(dark), speaker: \(speaker)")
                }
            }
        }
    }

    func testTheFaceOfWagIsReadableOnLime() {
        XCTAssertGreaterThanOrEqual(Tone.contrast(Palette.deepForest.light, Palette.lime.light), 7)
        XCTAssertGreaterThanOrEqual(Tone.contrast(Palette.lime.light, Palette.forest.light), 7)
    }
}
