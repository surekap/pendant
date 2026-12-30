import ChinwaggleUI
import SwiftUI
import XCTest

/// Draws the parts of the look. With `LOOK_GALLERY=<folder>` it also writes the pictures there, for a person to look at.
@MainActor
final class GalleryTests: XCTestCase {
    func draw(_ name: String, dark: Bool, width: CGFloat? = 390, @ViewBuilder _ content: () -> some View) throws {
        let view = content().frame(width: width).padding(24).background(Color.lookGround).environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage, name)
        XCTAssertGreaterThan(image.width, 40, name)
        XCTAssertGreaterThan(image.height, 40, name)
        guard let folder = ProcessInfo.processInfo.environment["LOOK_GALLERY"] else { return }
        let file = URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    func testDrawsTheGallery() throws {
        UserDefaults.standard.removeObject(forKey: WagSwitch.key)
        for dark in [false, true] {
            try draw("moods", dark: dark) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 16) {
                    ForEach(WagMood.allCases, id: \.self) { mood in
                        VStack { Wag(mood: mood, size: 52, seat: true); Text(mood.rawValue).font(.caption).foregroundStyle(Color.lookSoftInk) }
                    }
                }
            }
            try draw("glyph", dark: dark, width: nil) {
                HStack(spacing: 16) {
                    WagGlyph().fill(Color.lookInk).frame(width: 19.2, height: 16)
                    WagGlyph().fill(Color.lookInk).frame(width: 96, height: 80)
                }
            }
            try draw("parts", dark: dark) {
                VStack(alignment: .leading, spacing: 20) {
                    StatusChip(mood: .hello, text: "Pendant and Mac connected") {}
                    StatusChip(mood: .macNotReached, text: "The Mac cannot be reached") {}
                    Text("Recordings").font(.lookTitle(.screen)).foregroundStyle(Color.lookInk)
                    WagNote(mood: .listening, saying: .emptyList(fact: "New recordings of the Pendant come here."))
                    WagNote(mood: .macWrites, saying: .macWrites)
                    Button("Show me around") {}.buttonStyle(.lookMain)
                    Button("Skip for now") {}.buttonStyle(.lookQuiet).frame(maxWidth: .infinity)
                }
            }
            try draw("large-text", dark: dark) {
                VStack(alignment: .leading, spacing: 20) {
                    StatusChip(mood: .macWrites, text: "The Mac is writing 1 text") {}
                    WagNote(mood: .listening, saying: .emptyList(fact: "New recordings of the Pendant come here."))
                }
                .environment(\.dynamicTypeSize, .accessibility3)
            }
        }
    }

    func testWithoutWagThePartsShowOnlyTheFacts() throws {
        UserDefaults.standard.set(false, forKey: WagSwitch.key)
        defer { UserDefaults.standard.removeObject(forKey: WagSwitch.key) }
        try draw("no-wag", dark: false) {
            VStack(alignment: .leading, spacing: 20) {
                StatusChip(mood: .hello, text: "Pendant and Mac connected") {}
                WagNote(mood: .listening, saying: .emptyList(fact: "New recordings of the Pendant come here."))
            }
        }
    }
}

extension GalleryTests {
    func testDrawsTheTour() throws {
        UserDefaults.standard.removeObject(forKey: WagSwitch.key)
        let steps = [
            TourStep(id: "welcome", mood: .hello, wagSays: "Hello. I\u{2019}m Wag.", title: "I love a good chinwag.", lines: [
                .init("waveform", "Chinwaggle keeps your conversations and turns them into text you can read and search."),
                .init("hand.wave", "This takes about a minute. You can skip any step and come back to it.")
            ], button: "Show me around"),
            TourStep(plain: "privacy", title: "Where your recordings are", lines: [.init("folder", "On this Mac. The library is a folder on its disk.")])
        ]
        for dark in [false, true] {
            try draw("tour", dark: dark, width: nil) { TourView(steps: steps) { _ in } }
        }
    }
}
