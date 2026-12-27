import XCTest
@testable import PendantKit

final class LivePlanTests: XCTestCase {
    private func locales(_ spoken: [String]) -> [String] { LivePlan.recognizers(for: spoken).map(\.locale) }

    func testOneModelDoesEnglishAndTheIndianLanguages() {
        XCTAssertEqual(LivePlan.recognizers(for: ["en", "hi", "te"]), [LiveRecognizer(locale: "mul-IN", languages: ["en", "hi", "te"])])
        XCTAssertEqual(locales(["ta"]), ["mul-IN"])
    }

    func testEnglishAloneHasItsOwn() {
        XCTAssertEqual(locales(["en"]), ["en-IN"])
        XCTAssertEqual(locales([]), ["en-IN"], "nothing chosen")
    }

    func testOtherLanguagesGetTheirOwn() {
        XCTAssertEqual(locales(["en", "hi", "fr"]), ["mul-IN", "fr-FR"])
        XCTAssertEqual(locales(["de", "fr"]), ["de-DE", "fr-FR"], "no English when nobody speaks it")
    }

    func testFiveAtMost() {
        XCTAssertEqual(locales(["en", "hi", "fr", "de", "es", "it", "pt"]), ["mul-IN", "fr-FR", "de-DE", "es-ES", "it-IT"])
    }

    func testALanguageThatAppleDoesNotOffer() {
        XCTAssertEqual(locales(["en", "sv"]), ["en-IN"])
        XCTAssertEqual(LivePlan.onlyInTheFinalTranscript(["en", "sv", "sa", "hi"]), ["sv", "sa"])
        XCTAssertEqual(locales(["sv"]), [], "English would be wrong for all of it")
    }

    /// macOS 26 does not have the shared Indian model.
    func testAMacWithoutTheSharedModel() {
        let old: Set = ["en-IN", "hi-IN", "fr-FR"]
        XCTAssertEqual(LivePlan.recognizers(for: ["en", "hi", "te", "fr"], offered: old).map(\.locale), ["en-IN", "hi-IN", "fr-FR"])
        XCTAssertEqual(LivePlan.onlyInTheFinalTranscript(["en", "hi", "te"], offered: old), ["te"])
        XCTAssertEqual(LivePlan.recognizers(for: ["en"], offered: []), [])
    }
}
