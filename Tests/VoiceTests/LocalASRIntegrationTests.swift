import AVFoundation
import XCTest
@testable import Voice

/// End-to-end check that the **local** transcription path actually produces
/// text — the path shipped to users who never configure a cloud key.
///
/// Skipped unless the sentinel file `/tmp/.murmur-run-local-asr` exists, because
/// it loads a real multi-gigabyte Cohere Transcribe 2 model from
/// `Application Support/Voice/Cohere` and decodes audio — far too slow for the
/// normal suite:
///
///     touch /tmp/.murmur-run-local-asr
///     xcodebuild test -scheme VoiceTests -destination 'platform=macOS' \
///       CODE_SIGNING_ALLOWED=NO -only-testing:VoiceTests/LocalASRIntegrationTests
///     rm /tmp/.murmur-run-local-asr
///
/// A sentinel file rather than an environment variable on purpose: `xcodebuild`
/// does not forward the invoking shell's environment to the test runner process,
/// and the `TEST_RUNNER_`-prefixed form did not reach it either, so an env gate
/// silently skips instead of running.
///
/// The fixture is synthesised with macOS `say`, so the test never touches the
/// user's retained dictation audio and the expected transcript is known up
/// front. Model files are read, never written.
final class LocalASRIntegrationTests: XCTestCase {

    static let sentinelPath = "/tmp/.murmur-run-local-asr"

    private static let spokenText =
        "The quick brown fox jumps over the lazy dog near the riverbank."

    private var fixtureURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: Self.sentinelPath),
            "Create \(Self.sentinelPath) to run the local ASR integration check."
        )
        fixtureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-local-asr-\(UUID().uuidString).caf")
        try Self.synthesizeSpeech(Self.spokenText, to: fixtureURL)
    }

    override func tearDown() {
        if let fixtureURL {
            try? FileManager.default.removeItem(at: fixtureURL)
        }
        super.tearDown()
    }

    /// The default local model (the Cohere size recommended for this Mac)
    /// must be installed, loadable, and produce a transcript matching known input.
    func testDefaultLocalModelTranscribesKnownSpeech() async throws {
        let model = LocalModel.default
        XCTAssertEqual(model.engineID, .cohere)
        try XCTSkipUnless(
            CohereRuntime.isReady(model).ready,
            "\(model.displayName) is not downloaded — nothing to verify."
        )
        try await assertTranscribesKnownSpeech(model)
    }

    /// The other downloaded Cohere size must also transcribe correctly — users
    /// pick either in Settings. Models not on disk are skipped.
    func testOtherDownloadedCohereModelTranscribesKnownSpeech() async throws {
        let others = LocalModel.allCases.filter {
            $0 != LocalModel.default && $0.engineID == .cohere && CohereRuntime.isReady($0).ready
        }
        try XCTSkipIf(others.isEmpty, "no other Cohere model downloaded — nothing further to verify")
        for model in others {
            try await assertTranscribesKnownSpeech(model)
        }
    }

    private func assertTranscribesKnownSpeech(_ model: LocalModel) async throws {
        let engine = CohereEngine(model: model, language: "en")
        let transcript = try await engine.transcribe(audioURL: fixtureURL)
        let lowered = transcript.lowercased()
        XCTAssertFalse(
            transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "\(model.displayName) returned an empty transcript"
        )
        // Loose containment, not equality: the model punctuates and
        // capitalises on its own, and an exact string would make this a flake.
        for phrase in ["quick brown fox", "lazy dog"] {
            XCTAssertTrue(
                lowered.contains(phrase),
                "\(model.displayName): expected \(phrase.debugDescription) in transcript (got \(transcript.count) chars)"
            )
        }
    }

    // MARK: - Fixture

    /// Renders `text` to a CAF via macOS `say`. 16 kHz mono matches what the
    /// ASR path consumes and keeps the fixture small.
    private static func synthesizeSpeech(_ text: String, to url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = [
            "-o", url.path,
            "--data-format=LEF32@16000",
            text,
        ]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("`say` could not produce a fixture (exit \(process.terminationStatus)).")
        }
    }
}
