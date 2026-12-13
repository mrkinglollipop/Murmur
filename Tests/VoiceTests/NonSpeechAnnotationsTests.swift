import XCTest
@testable import Voice

final class NonSpeechAnnotationsTests: XCTestCase {

    /// This pure local-ASR cleanup rule must run in the default suite; only
    /// model-backed transcription belongs behind the local-ASR sentinel.
    func testSoundAnnotationStrippingLeavesRealSpeechIntact() {
        XCTAssertEqual(NonSpeechAnnotations.stripRecognizedTags("[Music] hello there"), "hello there")
        XCTAssertEqual(NonSpeechAnnotations.stripRecognizedTags("*sighs* fix the parser"), "fix the parser")
        XCTAssertEqual(NonSpeechAnnotations.stripRecognizedTags("no annotations here"), "no annotations here")
    }

    func testCaptionCleanupPreservesContentAndCode() {
        XCTAssertEqual(NonSpeechAnnotations.stripRecognizedTags("Keep [chapter three] and *important words* intact."),
                       "Keep [chapter three] and *important words* intact.")
        XCTAssertEqual(NonSpeechAnnotations.stripRecognizedTags("Use `items[coughing]` and `*sighs*` literally."),
                       "Use `items[coughing]` and `*sighs*` literally.")
        XCTAssertEqual(NonSpeechAnnotations.stripRecognizedTags("*sighs* Keep these words [music]."), "Keep these words.")
    }

    func testStripsRecognizedRoundAndSquareCaptions() {
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("Please [sniffs] send (coughing) the report."),
            "Please send the report."
        )
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("[LAUGHS] Start after (clears throat)."),
            "Start after."
        )
    }

    func testStripsOnlyRecognizedLabels() {
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("Keep (for coughing) and [chapter 3] exactly."),
            "Keep (for coughing) and [chapter 3] exactly."
        )
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("Coughing is a word; so is laughter."),
            "Coughing is a word; so is laughter."
        )
    }

    func testPreservesAmbiguousCodeAndNestedAsides() {
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("items[coughing] remains; `items[coughing]` too."),
            "items[coughing] remains; `items[coughing]` too."
        )
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("Run `echo [coughs] now` unchanged."),
            "Run `echo [coughs] now` unchanged."
        )
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("Keep ((coughing)) as a nested aside."),
            "Keep ((coughing)) as a nested aside."
        )
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("Keep (he was (coughing) earlier) intact."),
            "Keep (he was (coughing) earlier) intact."
        )
    }

    func testKeepsParagraphBreaksAndMakesAudioOnlyCaptionEmpty() {
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("First paragraph.\n\nSecond [sighs] paragraph."),
            "First paragraph.\n\nSecond paragraph."
        )
        XCTAssertEqual(NonSpeechAnnotations.stripRecognizedTags("  [breathing]  \n"), "")
    }

    func testPreservesMatchingBacktickSpansAndExitsThemCorrectly() {
        for code in ["``echo [coughs] now``", "```text\nan `example` [coughs] now\n```"] {
            XCTAssertEqual(NonSpeechAnnotations.stripRecognizedTags(code), code)
        }
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("``(open`` [coughs] end."),
            "``(open`` end."
        )
    }

    func testCleansOnlyWhitespaceAdjacentToRemovedCaptionPunctuation() {
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("Hello [coughing] , world."),
            "Hello, world."
        )
        XCTAssertEqual(
            NonSpeechAnnotations.stripRecognizedTags("[sniffles] Hello."),
            "Hello."
        )
    }

    func testPipelinePreprocessUsesSharedSoundTagGuardWithoutCleanup() {
        XCTAssertEqual(
            TranscriptionPipeline.preprocessBeforeCleanup("alpha [coughs] beta", codeAware: false),
            "alpha beta"
        )
    }
}
