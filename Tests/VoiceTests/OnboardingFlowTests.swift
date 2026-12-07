import XCTest
@testable import Voice

final class OnboardingFlowTests: XCTestCase {

    // MARK: Steps

    func testStepsRunEngineFirstAndEndWithTryIt() {
        XCTAssertEqual(OnboardingStep.allCases, [.engine, .permissions, .basics, .tryIt])
        XCTAssertEqual(OnboardingStep.engine.next, .permissions)
        XCTAssertNil(OnboardingStep.tryIt.next)
        XCTAssertNil(OnboardingStep.engine.previous)
        XCTAssertEqual(OnboardingStep.tryIt.previous, .basics)
    }

    // MARK: Engine catalog

    func testLocalOptionsAreDistinctDownloadableModels() {
        let models = OnboardingEngineCatalog.localOptions.map(\.model)
        XCTAssertFalse(models.isEmpty)
        XCTAssertEqual(Set(models).count, models.count)
        XCTAssertEqual(OnboardingEngineCatalog.recommendedLocalModel, models.first)
        for option in OnboardingEngineCatalog.localOptions {
            XCTAssertFalse(option.approximateSize.isEmpty, "\(option.model) must say how big the download is")
        }
        XCTAssertEqual(OnboardingEngineCatalog.localOptions.filter(\.isRecommended).count, 1)
    }

    func testCohereIsRecommendedBySizeOfMemoryAndWhisperStaysAChoice() {
        let gib: UInt64 = 1_024 * 1_024 * 1_024
        XCTAssertEqual(LocalModel.recommended(physicalMemory: 16 * gib), .cohereTranscribe2)
        XCTAssertEqual(LocalModel.recommended(physicalMemory: 64 * gib), .cohereTranscribe2)
        XCTAssertEqual(LocalModel.recommended(physicalMemory: 8 * gib), .cohereTranscribe2Nano)

        let big = OnboardingEngineCatalog.localOptions(forPhysicalMemory: 32 * gib)
        XCTAssertEqual(big.map(\.model), [.cohereTranscribe2, .cohereTranscribe2Nano, .whisperLargeV3Turbo])
        XCTAssertEqual(big.map(\.isRecommended), [true, false, false])

        let small = OnboardingEngineCatalog.localOptions(forPhysicalMemory: 8 * gib)
        XCTAssertEqual(small.map(\.model), [.cohereTranscribe2Nano, .cohereTranscribe2, .whisperLargeV3Turbo])
        XCTAssertEqual(small.map(\.isRecommended), [true, false, false])

        XCTAssertEqual(OnboardingEngineCatalog.recommendedLocalModel, LocalModel.recommendedForThisMac)
    }

    func testRetiredStoredModelFallsBackToRecommendedCohere() {
        XCTAssertEqual(
            SettingsStore.initialLocalModel(
                storedRawValue: "retired-model", hasStoredCloudSelection: false, hasCloudKey: false,
                downloadedLocalModel: nil, recommended: .cohereTranscribe2Nano),
            .cohereTranscribe2Nano)
        XCTAssertEqual(
            SettingsStore.initialLocalModel(
                storedRawValue: nil, hasStoredCloudSelection: true, hasCloudKey: false,
                downloadedLocalModel: nil, recommended: .cohereTranscribe2),
            .cohereTranscribe2)
    }

    func testServerCardHiddenUntilServerEngineIsWired() {
        XCTAssertEqual(
            OnboardingEngineCatalog.availableKinds.contains(.server),
            SelfHostedServerSetup.isEngineAvailable
        )
        XCTAssertTrue(OnboardingEngineCatalog.availableKinds.contains(.local))
        XCTAssertTrue(OnboardingEngineCatalog.availableKinds.contains(.cloud))
    }

    func testInitialKindKeepsExistingChoice() {
        XCTAssertEqual(OnboardingEngineCatalog.initialKind(useCloudEngine: true, serverSelected: false), .cloud)
        XCTAssertEqual(OnboardingEngineCatalog.initialKind(useCloudEngine: false, serverSelected: false), .local)
        let serverKind = OnboardingEngineCatalog.initialKind(useCloudEngine: false, serverSelected: true)
        XCTAssertEqual(serverKind, SelfHostedServerSetup.isEngineAvailable ? .server : .local)
    }

    func testInitialLocalModelKeepsChosenModelElseRecommended() {
        let offered = OnboardingEngineCatalog.localOptions.last!.model
        XCTAssertEqual(OnboardingEngineCatalog.initialLocalModel(current: offered, currentIsChosen: false), offered)
        let notOffered = LocalModel.allCases.first { model in
            !OnboardingEngineCatalog.localOptions.contains { $0.model == model }
        }!
        XCTAssertEqual(OnboardingEngineCatalog.initialLocalModel(current: notOffered, currentIsChosen: true), notOffered,
                       "replaying setup must not switch someone off their model")
        XCTAssertEqual(OnboardingEngineCatalog.initialLocalModel(current: notOffered, currentIsChosen: false),
                       OnboardingEngineCatalog.recommendedLocalModel)
    }

    func testOptionsShowUnofferedCurrentModelFirst() {
        let offered = OnboardingEngineCatalog.localOptions
        XCTAssertEqual(OnboardingEngineCatalog.options(current: offered[0].model), offered)
        let notOffered = LocalModel.allCases.first { model in
            !offered.contains { $0.model == model }
        }!
        let options = OnboardingEngineCatalog.options(current: notOffered)
        XCTAssertEqual(options.first?.model, notOffered)
        XCTAssertEqual(Array(options.dropFirst()), offered)
    }

    func testHTTPServerAddressIsFlaggedForCleartextToken() {
        XCTAssertTrue(SelfHostedServerSetup.sendsTokenInClear("mini.local:8787"))
        XCTAssertFalse(SelfHostedServerSetup.sendsTokenInClear("https://mini.example.com"))
        XCTAssertFalse(SelfHostedServerSetup.sendsTokenInClear(""))
    }

    // MARK: Server address

    func testServerAddressNormalization() {
        XCTAssertEqual(SelfHostedServerSetup.normalizedBaseURL(" mac-mini.local:8787/ ")?.absoluteString,
                       "http://mac-mini.local:8787")
        XCTAssertEqual(SelfHostedServerSetup.normalizedBaseURL("https://x.example.com")?.scheme, "https")
        XCTAssertNil(SelfHostedServerSetup.normalizedBaseURL("   "))
        XCTAssertNil(SelfHostedServerSetup.normalizedBaseURL("ftp://x"))
        let base = SelfHostedServerSetup.normalizedBaseURL("10.0.0.5:8787")!
        XCTAssertEqual(SelfHostedServerSetup.healthURL(for: base).absoluteString, "http://10.0.0.5:8787/health")
    }

    // MARK: Model status

    func testModelStatusForEachEngine() {
        XCTAssertEqual(OnboardingModelStatus.make(kind: .cloud, isDownloaded: false, state: nil, progress: nil), .notNeeded)
        XCTAssertEqual(OnboardingModelStatus.make(kind: .server, isDownloaded: false, state: .downloading, progress: 0.3), .notNeeded)
        XCTAssertEqual(OnboardingModelStatus.make(kind: .local, isDownloaded: true, state: .downloading, progress: 0.3), .ready)
        XCTAssertEqual(OnboardingModelStatus.make(kind: .local, isDownloaded: false, state: nil, progress: nil), .notStarted)
        XCTAssertEqual(OnboardingModelStatus.make(kind: .local, isDownloaded: false, state: .idle, progress: nil), .notStarted)
        XCTAssertEqual(OnboardingModelStatus.make(kind: .local, isDownloaded: false, state: .downloading, progress: 1.7),
                       .downloading(fraction: 1))
        XCTAssertEqual(OnboardingModelStatus.make(kind: .local, isDownloaded: false, state: .failed("x"), progress: nil),
                       .failed("x"))
    }

    func testOnlyReadyOrNotNeededIsUsable() {
        XCTAssertTrue(OnboardingModelStatus.notNeeded.isUsable)
        XCTAssertTrue(OnboardingModelStatus.ready.isUsable)
        XCTAssertFalse(OnboardingModelStatus.notStarted.isUsable)
        XCTAssertFalse(OnboardingModelStatus.downloading(fraction: 0.99).isUsable)
        XCTAssertFalse(OnboardingModelStatus.failed("x").isUsable)
        XCTAssertEqual(OnboardingModelStatus.downloading(fraction: 0.429).percentText, "42%")
        XCTAssertNil(OnboardingModelStatus.ready.percentText)
    }

    // MARK: Engine validation

    func testCloudNeedsAKeyAndServerNeedsAnAddress() {
        XCTAssertTrue(OnboardingEngineValidation.canContinue(kind: .local, cloudKeyPresent: false, serverAddress: ""))
        XCTAssertFalse(OnboardingEngineValidation.canContinue(kind: .cloud, cloudKeyPresent: false, serverAddress: ""))
        XCTAssertTrue(OnboardingEngineValidation.canContinue(kind: .cloud, cloudKeyPresent: true, serverAddress: ""))
        XCTAssertFalse(OnboardingEngineValidation.canContinue(kind: .server, cloudKeyPresent: true, serverAddress: " "))
        XCTAssertTrue(OnboardingEngineValidation.canContinue(kind: .server, cloudKeyPresent: false, serverAddress: "mini.local:8787"))
    }

    func testPrimaryButtonSaysDownloadOnlyWhenADownloadWillStart() {
        XCTAssertEqual(OnboardingEngineValidation.primaryButtonTitle(kind: .local, status: .notStarted), "Download & continue")
        XCTAssertEqual(OnboardingEngineValidation.primaryButtonTitle(kind: .local, status: .failed("x")), "Download & continue")
        XCTAssertEqual(OnboardingEngineValidation.primaryButtonTitle(kind: .local, status: .ready), "Continue")
        XCTAssertEqual(OnboardingEngineValidation.primaryButtonTitle(kind: .local, status: .downloading(fraction: 0.2)), "Continue")
        XCTAssertEqual(OnboardingEngineValidation.primaryButtonTitle(kind: .cloud, status: .notNeeded), "Continue")
    }

    // MARK: Permissions

    func testRelaunchOfferedOnlyWhenGrantedButTapMissing() {
        XCTAssertTrue(OnboardingPermissions.needsRelaunchForHotkey(inputMonitoringGranted: true, hotkeyListening: false))
        XCTAssertFalse(OnboardingPermissions.needsRelaunchForHotkey(inputMonitoringGranted: true, hotkeyListening: true))
        XCTAssertFalse(OnboardingPermissions.needsRelaunchForHotkey(inputMonitoringGranted: false, hotkeyListening: false))
    }

    func testResumeStepRoundTrips() {
        OnboardingStore.clearResumeStep()
        XCTAssertNil(OnboardingStore.resumeStep)
        OnboardingStore.setResumeStep(.permissions)
        XCTAssertEqual(OnboardingStore.resumeStep, .permissions)
        OnboardingStore.clearResumeStep()
        XCTAssertNil(OnboardingStore.resumeStep)
    }

    // MARK: Menu-bar download line

    func testMenuShowsDownloadingModelInWholePercents() {
        XCTAssertNil(AppDelegate.modelDownloadMenuTitle(progress: [:], state: [:]))
        XCTAssertNil(AppDelegate.modelDownloadMenuTitle(
            progress: [.whisperBase: 0.5], state: [.whisperBase: .idle]))
        XCTAssertEqual(
            AppDelegate.modelDownloadMenuTitle(progress: [.whisperBase: 0.426], state: [.whisperBase: .downloading]),
            "Downloading \(LocalModel.whisperBase.displayName) · 42%"
        )
    }

    // MARK: Dictionary banner copy

    func testPendingBannerTitlePluralizes() {
        XCTAssertEqual(PendingSuggestionsCopy.title(count: 1), "1 word learned from your corrections")
        XCTAssertEqual(PendingSuggestionsCopy.title(count: 3), "3 words learned from your corrections")
    }
}
