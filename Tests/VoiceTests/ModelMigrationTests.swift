import XCTest
@testable import Voice

/// Whisper (WhisperKit) was removed in 2026-12. These cover the two things
/// that removal must do for existing installs: move a saved Whisper choice to
/// the recommended Cohere size, and delete only the old Whisper model files.
final class ModelMigrationTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-whisper-removal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
    }

    // MARK: - Saved selection

    func testRetiredWhisperRawValuesNoLongerDecode() {
        XCTAssertEqual(LocalModel.retiredWhisperRawValues.count, 4)
        for raw in LocalModel.retiredWhisperRawValues {
            XCTAssertNil(LocalModel(rawValue: raw), raw)
        }
        XCTAssertFalse(LocalModel.allCases.contains { $0.rawValue.lowercased().contains("whisper") })
    }

    func testDefaultIsTheRecommendedCohereSize() {
        XCTAssertEqual(LocalModel.default, LocalModel.recommendedForThisMac)
        XCTAssertEqual(LocalModel.default.engineID, .cohere)
    }

    func testInitialLocalModelMapsEveryRetiredWhisperValueToRecommended() {
        for raw in LocalModel.retiredWhisperRawValues {
            for recommended in [LocalModel.cohereTranscribe2, .cohereTranscribe2Nano] {
                XCTAssertEqual(
                    SettingsStore.initialLocalModel(
                        storedRawValue: raw,
                        hasStoredCloudSelection: false,
                        hasCloudKey: false,
                        downloadedLocalModel: .parakeetTDT06BV3,
                        recommended: recommended
                    ),
                    recommended,
                    raw
                )
            }
        }
    }

    @MainActor
    func testSavedWhisperSelectionMovesToRecommendedCohereOnceAndPersists() throws {
        let profile = root.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let previous = RecordingRetention.recordingsDirectoryOverride
        RecordingRetention.recordingsDirectoryOverride = profile
        defer { RecordingRetention.recordingsDirectoryOverride = previous }

        for raw in LocalModel.retiredWhisperRawValues.sorted() {
            let suite = "murmur-whisper-migration-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(raw, forKey: "voice.settings.selectedLocalModel")

            let store = SettingsStore(defaults: defaults, profileDirectory: profile,
                                      apiKeyLookup: { _ in nil }, downloadedLocalModelLookup: { nil })
            XCTAssertEqual(store.selectedLocalModel, LocalModel.recommendedForThisMac, raw)
            XCTAssertEqual(defaults.string(forKey: "voice.settings.selectedLocalModel"),
                           LocalModel.recommendedForThisMac.rawValue, "the old value must be replaced: \(raw)")

            let relaunched = SettingsStore(defaults: defaults, profileDirectory: profile,
                                           apiKeyLookup: { _ in nil }, downloadedLocalModelLookup: { nil })
            XCTAssertEqual(relaunched.selectedLocalModel, LocalModel.recommendedForThisMac, raw)
        }
    }

    @MainActor
    func testValidSavedSelectionIsLeftAlone() throws {
        let profile = root.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let previous = RecordingRetention.recordingsDirectoryOverride
        RecordingRetention.recordingsDirectoryOverride = profile
        defer { RecordingRetention.recordingsDirectoryOverride = previous }

        for model in LocalModel.allCases {
            let suite = "murmur-whisper-migration-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(model.rawValue, forKey: "voice.settings.selectedLocalModel")
            let store = SettingsStore(defaults: defaults, profileDirectory: profile,
                                      apiKeyLookup: { _ in nil }, downloadedLocalModelLookup: { nil })
            XCTAssertEqual(store.selectedLocalModel, model)
            XCTAssertEqual(defaults.string(forKey: "voice.settings.selectedLocalModel"), model.rawValue)
        }
    }

    // MARK: - Old model files

    private var models: URL { root.appendingPathComponent("Models", isDirectory: true) }
    private var vendor: URL { models.appendingPathComponent("models/argmaxinc", isDirectory: true) }
    private var whisperRepo: URL { vendor.appendingPathComponent("whisperkit-coreml", isDirectory: true) }
    private var marker: URL { vendor.appendingPathComponent(".whisperkit-coreml-migration-complete") }

    private func writeFile(_ url: URL, _ text: String = "bytes") throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    func testCleanupRemovesWhisperFilesAndEmptyParents() throws {
        try writeFile(whisperRepo.appendingPathComponent("openai_whisper-large-v3_turbo/AudioEncoder.mlmodelc/weights/weight.bin"))
        try writeFile(whisperRepo.appendingPathComponent("openai_whisper-base/config.json"), "{}")
        try writeFile(marker, "1\n")

        XCTAssertGreaterThan(ModelManager.removeLegacyWhisperModels(in: models), 0)

        XCTAssertFalse(exists(whisperRepo))
        XCTAssertFalse(exists(marker))
        XCTAssertFalse(exists(models), "an emptied Models folder is removed")
        XCTAssertTrue(exists(root))
    }

    func testCleanupLeavesEverythingElseAlone() throws {
        try writeFile(whisperRepo.appendingPathComponent("openai_whisper-base/weights.bin"))
        let siblingVendorRepo = vendor.appendingPathComponent("other-repo/keep.bin")
        let siblingOwner = models.appendingPathComponent("models/openai/whisper-keep/keep.bin")
        let modelsRootFile = models.appendingPathComponent("keep.txt")
        let cohere = root.appendingPathComponent("Cohere/hub/models--mlx-community--cohere-transcribe-2.0-8bit/keep.bin")
        let parakeet = root.appendingPathComponent(".cache/huggingface/hub/models--mlx-community--parakeet-tdt-0.6b-v3/keep.bin")
        for file in [siblingVendorRepo, siblingOwner, modelsRootFile, cohere, parakeet] { try writeFile(file) }

        XCTAssertEqual(ModelManager.removeLegacyWhisperModels(in: models), 1)

        XCTAssertFalse(exists(whisperRepo))
        for file in [siblingVendorRepo, siblingOwner, modelsRootFile, cohere, parakeet] {
            XCTAssertEqual(try Data(contentsOf: file), Data("bytes".utf8), file.path)
        }
    }

    func testCleanupUnlinksASymlinkedRepoWithoutTouchingItsTarget() throws {
        let outside = root.appendingPathComponent("outside/whisper", isDirectory: true)
        let outsideFile = outside.appendingPathComponent("openai_whisper-base/weights.bin")
        try writeFile(outsideFile)
        try FileManager.default.createDirectory(at: vendor, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: whisperRepo, withDestinationURL: outside)

        ModelManager.removeLegacyWhisperModels(in: models)

        XCTAssertFalse(exists(whisperRepo))
        XCTAssertTrue(exists(outsideFile), "the link's target must survive")
    }

    func testCleanupNeverFollowsSymlinksInsideTheRepo() throws {
        let outsideFile = root.appendingPathComponent("outside/precious.txt")
        try writeFile(outsideFile)
        try writeFile(whisperRepo.appendingPathComponent("openai_whisper-base/weights.bin"))
        try FileManager.default.createSymbolicLink(
            at: whisperRepo.appendingPathComponent("openai_whisper-base/link-to-outside"),
            withDestinationURL: outsideFile.deletingLastPathComponent()
        )

        ModelManager.removeLegacyWhisperModels(in: models)

        XCTAssertFalse(exists(whisperRepo))
        XCTAssertTrue(exists(outsideFile))
    }

    func testCleanupStopsAtASymlinkedParent() throws {
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        let target = elsewhere.appendingPathComponent("argmaxinc/whisperkit-coreml/openai_whisper-base/weights.bin")
        try writeFile(target)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: models.appendingPathComponent("models"), withDestinationURL: elsewhere
        )

        XCTAssertEqual(ModelManager.removeLegacyWhisperModels(in: models), 0)
        XCTAssertTrue(exists(target))
    }

    func testCleanupIsANoOpWhenNothingIsThereAndCreatesNothing() {
        XCTAssertEqual(ModelManager.removeLegacyWhisperModels(in: models), 0)
        XCTAssertFalse(exists(models))
    }

    func testCleanupIsIdempotent() throws {
        try writeFile(whisperRepo.appendingPathComponent("openai_whisper-base/weights.bin"))
        try writeFile(models.appendingPathComponent("keep.txt"))
        XCTAssertEqual(ModelManager.removeLegacyWhisperModels(in: models), 3)
        XCTAssertEqual(ModelManager.removeLegacyWhisperModels(in: models), 0)
        XCTAssertTrue(exists(models.appendingPathComponent("keep.txt")))
    }
}
