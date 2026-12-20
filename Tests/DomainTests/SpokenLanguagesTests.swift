import XCTest
@testable import Domain

final class SpokenLanguagesTests: XCTestCase {
    private func line(_ start: TimeInterval, _ end: TimeInterval, _ language: String?, _ text: String = "x", speaker: String? = nil) -> TranscriptSegment {
        TranscriptSegment(startTime: start, endTime: end, text: text, speaker: speaker, language: language)
    }

    func testTheLanguageWithTheMostSpeechComesFirst() {
        let lines = [line(0, 5, "en"), line(5, 9, "hi"), line(9, 12, "hi"), line(12, 13, nil)]
        XCTAssertEqual(lines.languages(fallback: "ta"), ["hi", "en", "ta"])
        XCTAssertEqual(lines.languages(fallback: nil), ["hi", "en"])
        XCTAssertEqual(lines.languages(fallback: "hi"), ["hi", "en"])
        XCTAssertEqual([line(0, 2, "fr"), line(2, 4, "de")].languages(fallback: nil), ["fr", "de"], "equal: the first one heard")
    }

    func testALineKeepsItsLanguageInTheLibraryFileAndAnOldOneLoads() throws {
        let saved = try JSONEncoder().encode(line(0, 1, "te"))
        XCTAssertEqual(try JSONDecoder().decode(TranscriptSegment.self, from: saved).language, "te")
        let old = Data(#"{"id":"6F9619FF-8B86-D011-B42D-00CF4FC964FF","startTime":0,"endTime":1,"text":"hej"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(TranscriptSegment.self, from: old).language)
    }

    func testCutsShiftsRepeatsSpeakersAndMovedPagesKeepTheLanguage() {
        let lines = [line(0, 5, "en"), line(10, 15, "hi")]
        XCTAssertEqual(lines.cut(at: [TranscriptCut(time: 8, audioOffset: 8)]).map { $0.map(\.language) }, [["en"], ["hi"]])
        XCTAssertEqual(lines.shifted(by: 3).map(\.language), ["en", "hi"])
        XCTAssertEqual([line(0, 1, "hi"), line(1, 2, "hi"), line(2, 3, "hi")].collapsingHallucinatedRepeats().map(\.language), ["hi"])
        XCTAssertEqual(lines.assigningSpeakers([SpeakerSpan(id: "a", start: 0, end: 15)]).map(\.language), ["en", "hi"])
        let day = Date(timeIntervalSince1970: 0)
        let old = [ClockAnchor(audioOffset: 0, wallTime: day.addingTimeInterval(100))]
        let new = [ClockAnchor(audioOffset: 0, wallTime: day), ClockAnchor(audioOffset: 50, wallTime: day.addingTimeInterval(100))]
        let moved = ClockAnchor.move(lines, from: old, to: new)
        XCTAssertEqual(moved.map(\.startTime), [50, 60])
        XCTAssertEqual(moved.map(\.language), ["en", "hi"])
    }

    private func recording(_ language: String?, _ lines: [TranscriptSegment]) -> LibraryRecording {
        LibraryRecording(title: "t", source: .pendant(deviceName: "p"), transcriptSegments: lines, language: language)
    }

    /// An old Swedish recording gets longer and the new part is mostly Hindi: the old lines stay Swedish.
    func testAnIncrementalRunKeepsTheLanguageOfOldLinesAndAddsTheNewOnes() {
        var old = recording("sv", [line(0, 10, nil), line(10, 20, nil)])
        old.setTranscript(old.marked.adding([line(20, 50, "hi"), line(50, 55, "en")], from: 20, spans: nil), heard: "hi")
        XCTAssertEqual(old.transcriptSegments.map(\.language), ["sv", "sv", "hi", "en"])
        XCTAssertEqual(old.language, "hi")
        XCTAssertEqual(old.languages, ["hi", "sv", "en"])
    }

    func testAMergeKeepsTheLanguageOfEachRecording() {
        let first = recording("sv", [line(0, 5, nil)]), second = recording("en", [line(0, 9, nil), line(9, 10, "hi")])
        var merged = first
        merged.setTranscript(.joined([(first.marked, 0), (second.marked, 100)]), heard: nil)
        XCTAssertEqual(merged.transcriptSegments.map(\.language), ["sv", "en", "hi"])
        XCTAssertEqual(merged.language, "en")
    }

    func testACutPieceHasItsOwnMainLanguage() {
        let whole = recording("en", [line(0, 50, "en"), line(50, 60, "hi")])
        var piece = recording(nil, [])
        piece.setTranscript(whole.marked.cut(at: [TranscriptCut(time: 50, audioOffset: 50)])[1], heard: whole.language)
        XCTAssertEqual(piece.language, "hi")
        piece.setTranscript(MarkedTranscript(), heard: whole.language)
        XCTAssertEqual(piece.language, "en", "no lines: what is known of the whole")
    }

    func testHiddenLinesDoNotCountForWhatIsShown() {
        var one = recording("en", [line(0, 5, "en"), line(5, 60, "nn")])
        one.hiddenSegmentIDs = [one.transcriptSegments[1].id]
        XCTAssertEqual(one.languages, ["en"])
        XCTAssertEqual(recording("sv", []).languages, ["sv"])
        XCTAssertEqual(recording(nil, []).languages, [])
    }

    func testTranslationIsOfferedWhenAnyLineIsNotEnglish() {
        XCTAssertTrue(recording("en", [line(0, 50, "en"), line(50, 51, "ta")]).hasLinesToTranslate)
        XCTAssertFalse(recording("en", [line(0, 50, "en"), line(50, 51, nil)]).hasLinesToTranslate)
        XCTAssertTrue(recording(nil, [line(0, 50, nil)]).hasLinesToTranslate, "not known")
        XCTAssertFalse(recording("sv", []).hasLinesToTranslate, "nothing to translate")
    }

    func testTheChoiceInSettings() {
        for mac in [[], ["hi-IN"], ["ja-JP"]] { XCTAssertEqual(SpokenLanguages.valid(["sv", "en", "xx"], mac: mac), ["en", "sv"]) }
        for saved in [nil, [], ["xx"]] { XCTAssertEqual(SpokenLanguages.valid(saved, mac: ["fr-FR", "en-US"]), ["en", "fr"]) }
        XCTAssertEqual(SpokenLanguages.setting("sv", true, in: []), ["sv"])
        XCTAssertEqual(SpokenLanguages.setting("sv", false, in: []), [])
        XCTAssertEqual(SpokenLanguages.setting("sv", true, in: ["en"]), ["en", "sv"])
        XCTAssertEqual(SpokenLanguages.setting("en", false, in: ["en", "sv"]), ["sv"])
        XCTAssertEqual(SpokenLanguages.setting("sv", false, in: ["sv"]), ["sv"], "at least one stays")
        XCTAssertEqual(Set(SpokenLanguages.choices).count, SpokenLanguages.choices.count)
        for code in SpokenLanguages.choices { XCTAssertNotEqual(SpokenLanguages.name(code), code) }
    }

    func testWithoutASavedListTheLanguagesOfTheMacAreUsed() {
        func mac(_ languages: String...) -> [String] { SpokenLanguages.valid(nil, mac: languages) }
        XCTAssertEqual(mac("en-IN", "hi-IN"), ["en", "hi"])
        XCTAssertEqual(mac("hi-IN", "en-IN"), ["en", "hi"], "the order of the choices")
        XCTAssertEqual(mac("en-IN", "en"), ["en"])
        XCTAssertEqual(mac("nb-NO"), ["no"])
        XCTAssertEqual(mac("nn-NO", "nb-NO", "no"), ["no"])
        XCTAssertEqual(mac("pt-BR"), ["pt"])
        XCTAssertEqual(mac("sr-Latn-RS"), ["sr"])
    }

    /// With only the known part of the list, an unsure Japanese piece would be forced into English.
    func testAMacWithALanguageThatIsNotOfferedGivesNoChoice() {
        XCTAssertEqual(SpokenLanguages.valid(nil, mac: ["ja-JP", "en-US"]), [])
        XCTAssertEqual(SpokenLanguages.valid(nil, mac: ["en-US", "zh-Hans-CN"]), [])
        XCTAssertEqual(SpokenLanguages.valid(nil, mac: []), [])
    }

    func testAJobHasNoLanguagesUntilItGetsThem() {
        let file = URL(fileURLWithPath: "/x")
        XCTAssertEqual(LocalTranscriptionJob(executableURL: file, audioURL: file, arguments: []).spokenLanguages, [])
    }

    /// The service names one language, and nobody said which others are spoken: a line in another script can be real.
    func testAnOnlineTranscriptKeepsEveryScriptWhenNoLanguagesAreChosen() {
        let lines = ["Good morning", "नमस्ते", "おはよう"].map { line(0, 1, nil, $0) }
        XCTAssertEqual(lines.droppingWrongScriptGibberish(heard: "en", spoken: []), lines)
        XCTAssertEqual(lines.droppingWrongScriptGibberish(heard: nil, spoken: ["en"]), lines)
        XCTAssertEqual(lines.droppingWrongScriptGibberish(heard: "en", spoken: ["hi"]).map(\.text), ["Good morning", "नमस्ते"])
        XCTAssertEqual(lines.labelled(heard: "en", spoken: []).map(\.language), ["en", nil, nil])
        XCTAssertEqual(lines.labelled(heard: "ja", spoken: []).map(\.language), [nil, nil, "ja"])
    }

    func testNamesForPrompts() {
        XCTAssertNil(SpokenLanguages.prompt([]))
        XCTAssertEqual(SpokenLanguages.prompt(["sv"]), "The transcript is in Swedish.")
        XCTAssertEqual(SpokenLanguages.prompt(["hi", "en", "ta"]), "The transcript is in several languages: Hindi, English and Tamil. Most of it is in Hindi.")
    }

    func testTheScriptFilterKnowsIndianScriptsAndKeepsTheEnglishInThem() {
        func kept(_ text: String, _ language: String) -> Bool { ![line(0, 1, nil, text)].droppingWrongScriptGibberish(language: language).isEmpty }
        XCTAssertTrue(kept("நாளை", "ta"))
        XCTAssertFalse(kept("రేపు", "ta"))
        XCTAssertFalse(kept("නැත", "te"), "Sinhala")
        XCTAssertTrue(kept("Okay, next week.", "hi"), "an English sentence inside Hindi speech")
        XCTAssertFalse(kept("Привет", "hi"))
        XCTAssertFalse(kept("नमस्ते", "en"))
    }

    /// An online service names one language for a whole recording.
    func testLinesInOtherScriptsOfTheUsersLanguagesAreKeptAndNamed() {
        let spoken = ["en", "hi", "ta", "te", "fr", "de"]
        let lines = ["Good morning", "नमस्ते", "நாளை", "Привет"].map { line(0, 1, nil, $0) }
        let kept = lines.droppingWrongScriptGibberish(languages: ["en"] + spoken)
        XCTAssertEqual(kept.map(\.text), ["Good morning", "नमस्ते", "நாளை"])
        XCTAssertEqual(lines.labelled(heard: "en", spoken: spoken).map(\.language), ["en", "hi", "ta", nil])
        XCTAssertEqual(lines.labelled(heard: "mr", spoken: spoken).map(\.language), ["en", "mr", "ta", nil])
        XCTAssertEqual(lines.droppingWrongScriptGibberish(languages: []), lines)
    }

    func testNumbersAndBothSerbianScriptsAreKept() {
        func kept(_ text: String, _ language: String) -> Bool { ![line(0, 1, nil, text)].droppingWrongScriptGibberish(language: language).isEmpty }
        XCTAssertTrue(kept("2026.", "hi"))
        XCTAssertTrue(kept("10:30", "ru"))
        XCTAssertTrue(kept("Dobar dan", "sr"))
        XCTAssertTrue(kept("Добар дан", "sr"))
        XCTAssertFalse(kept("नमस्ते 10", "sr"))
        XCTAssertEqual([line(0, 1, nil, "42")].labelled(heard: "hi", spoken: ["en"]).map(\.language), ["hi"])
    }

    func testStockTextOfSubtitleFilesIsDroppedInEveryOfferedLanguage() {
        let invented = ["Sous-titrage ST' 501", "Sous-titres réalisés par la communauté d'Amara.org", "Merci d'avoir regardé cette vidéo !",
                        "Untertitelung des ZDF, 2020", "Untertitel im Auftrag des ZDF", "WDR mediagroup GmbH im Auftrag des WDR", "Vielen Dank fürs Zuschauen.",
                        "Subtítulos realizados por la comunidad de Amara.org", "¡Gracias por ver el video!", "Sottotitoli creati dalla comunità Amara.org",
                        "Legendas pela comunidade Amara.org", "Obrigado por assistir!", "Ondertiteld door de Amara.org gemeenschap", "Bedankt voor het kijken!",
                        "Undertekster af Nicolai Winther", "Teksting av Nicolai Winther", "Napisy stworzone przez społeczność Amara.org", "Titulky vytvořil JohnyX",
                        "Субтитры сделал DimaTorzok", "Спасибо за просмотр!", "Дякую за перегляд!", "Altyazı M.K.", "İzlediğiniz için teşekkür ederim.",
                        "Υπότιτλοι AUTHORWAVE", "Thank you for watching!", "Thanks for watching.", "देखने के लिए धन्यवाद", "பார்த்ததற்கு நன்றி"]
        for text in invented { XCTAssertEqual([line(0, 1, nil, text)].droppingKnownHallucinations(), [], text) }
        let said = ["Les sous-titres sont trop petits.", "Die Untertitel fehlen noch.", "Untertitel brauchen wir auch.", "Merci d'avoir regardé le contrat.", "Merci.", "Vielen Dank.",
                    "Gracias por ver a mi madre.", "Thank you for watching the kids.", "धन्यवाद", "Dziękuję za uwagę.", "Subtitles would help here."]
        for text in said { XCTAssertEqual([line(0, 1, nil, text)].droppingKnownHallucinations().count, 1, text) }
    }

    /// A stock phrase is the whole line. Real sentences start with the same words, and lost speech is worse than an invented line.
    func testSentencesThatStartLikeAStockPhraseStay() {
        let said = ["Wir haben im Auftrag des ZDF eine Studie gemacht und morgen kommt das Ergebnis.", "Untertitel der Broschüre ist zu lang.",
                    "Untertitel der Funktion fehlt noch.", "Vielen Dank fürs Zuschauen heute, und jetzt reden wir über das Budget.",
                    "Sous-titrage français, il faut l'activer.", "Sous-titrage standard ou non ?", "देखने के लिए धन्यवाद, अब बजट की बात करते हैं।",
                    "பார்த்ததற்கு நன்றி, நாளை பேசலாம்.", "Captions by Friday, please.", "Captions by Friday.", "Subtitles by next week would be fine.",
                    "Textning behövs på filmen.", "Undertexterna är fel.", "Undertext saknas i filmen.", "Översättning tar för lång tid.", "Tack till elever och personal för en bra dag, nu tar vi budgeten.",
                    "Tack för att ni tittade på förslaget.", "Thanks for watching the dog.", "Thank you for watching, now let us talk about the budget.",
                    "Open www.example.com and log in.", "We can use amara.org for the captions.", "Subtítulos por favor.", "Gracias por ver el video, ahora hablemos del presupuesto.",
                    "Sottotitoli a cura di chi?", "Legendas por favor.", "Obrigado por assistir à reunião.", "Bedankt voor het kijken naar het voorstel.",
                    "Undertekster av god kvalitet er viktig.", "Tak for at du så på det.", "Dziękuję za oglądanie mieszkania.", "Děkuji za sledování projektu.",
                    "Köszönöm, hogy megnézte a szerződést.", "Субтитры сделал мой брат.", "Спасибо за просмотр договора.", "Υπότιτλοι χρειάζονται.", "Altyazı lazım.",
                    "İzlediğiniz için teşekkür ederim, şimdi bütçeye geçelim.", "చూసినందుకు ధన్యవాదాలు, రేపు మాట్లాడుదాం.", "Merci d'avoir regardé, on passe au budget.", "Sous-titres par défaut.",
                    "Captions by Friday. Thanks.", "Captions by Friday. Okay. Good.", "Sous-titres par Paul. Merci.", "Textning av Anna. Tack."]
        for text in said { XCTAssertEqual([line(0, 1, nil, text)].droppingKnownHallucinations().count, 1, text) }
        let invented = ["www.btistudios.com", "Subtitles by the Amara.org community", "Sous-titrage Société Radio-Canada", "Sous-titrage MFP.", "Untertitelung des ZDF für funk, 2017",
                        "Untertitel der Amara.org-Community", "Sottotitoli e revisione a cura di QTSS", "Tack för att ni tittade!", "Undertexter från Amara.org-gemenskapen"]
        for text in invented { XCTAssertEqual([line(0, 1, nil, text)].droppingKnownHallucinations(), [], text) }
    }
}
