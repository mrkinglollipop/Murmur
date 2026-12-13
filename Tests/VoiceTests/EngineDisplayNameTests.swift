import XCTest
@testable import Voice

final class EngineDisplayNameTests: XCTestCase {

    func testKnownStoredIDsMapToDisplayNames() {
        XCTAssertEqual(
            EngineDisplayName.displayName(for: "parakeet"),
            LocalModel.parakeetTDT06BV3.displayName
        )
        XCTAssertEqual(
            EngineDisplayName.displayName(for: "cloud:elevenlabs-streaming"),
            "\(CloudProvider.elevenLabs.displayName) (streaming)"
        )
        XCTAssertEqual(
            EngineDisplayName.displayName(for: "cloud:gemini-streaming"),
            "\(CloudProvider.gemini.displayName) (streaming)"
        )
        XCTAssertEqual(
            EngineDisplayName.displayName(for: "cloud:gemini"),
            CloudProvider.gemini.displayName
        )
        XCTAssertEqual(
            EngineDisplayName.displayName(for: "cloud:elevenLabs"),
            CloudProvider.elevenLabs.displayName
        )
        XCTAssertEqual(
            EngineDisplayName.displayName(for: "cloud:xai-streaming"),
            "\(CloudProvider.xai.displayName) (streaming)"
        )
    }

    /// Whisper was removed (2026-12); History it wrote must still read sensibly.
    func testLegacyWhisperHistoryTagsStillRender() {
        for tag in ["whisperKit:streaming",
                    "whisperKit:openai_whisper-large-v3_turbo",
                    "whisperKit:openai_whisper-large-v3",
                    "whisperKit:distil-whisper_distil-large-v3",
                    "whisperKit:openai_whisper-base",
                    "whisperKit:"] {
            XCTAssertEqual(EngineDisplayName.displayName(for: tag), "Whisper (legacy)", tag)
        }
        XCTAssertEqual(EngineDisplayName.legacyWhisperName, "Whisper (legacy)")
    }
}
