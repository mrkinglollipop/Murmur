import Foundation

// MARK: - Onboarding flow (pure logic, no UI)

/// The four onboarding steps, in order. Engine comes first so a local model
/// download starts right away and keeps running while the person grants
/// permissions and picks their key.
enum OnboardingStep: Int, CaseIterable {
    case engine
    case permissions
    case basics
    case tryIt

    var title: String {
        switch self {
        case .engine:      return "How should Murmur listen?"
        case .permissions: return "Let Murmur hear the key and type for you"
        case .basics:      return "Your key and language"
        case .tryIt:       return "Try it"
        }
    }

    var next: OnboardingStep? { OnboardingStep(rawValue: rawValue + 1) }
    var previous: OnboardingStep? { OnboardingStep(rawValue: rawValue - 1) }
}

/// Where transcription runs, as chosen in the first step.
enum OnboardingEngineKind: String, CaseIterable, Identifiable {
    case local
    case server
    case cloud

    var id: String { rawValue }
}

/// One local model offered in onboarding.
struct OnboardingLocalOption: Identifiable, Equatable {
    let model: LocalModel
    let title: String
    let subtitle: String
    /// Approximate download size, shown before the download starts. The
    /// real size appears from `ModelManager` once the files are on disk.
    let approximateSize: String
    var isRecommended = false

    var id: String { model.rawValue }
}

/// What onboarding offers. One place to change when engines change.
enum OnboardingEngineCatalog {
    /// Cohere Transcribe 2 first (Large on 16 GB or more, else Nano), then
    /// the other Cohere size, then Whisper for anyone who prefers it.
    static func localOptions(forPhysicalMemory physicalMemory: UInt64) -> [OnboardingLocalOption] {
        let large = OnboardingLocalOption(
            model: .cohereTranscribe2,
            title: "Most accurate",
            subtitle: "Cohere Transcribe 2",
            approximateSize: "about 2.6 GB"
        )
        let nano = OnboardingLocalOption(
            model: .cohereTranscribe2Nano,
            title: "Fast",
            subtitle: "Cohere Transcribe 2 Nano",
            approximateSize: "about 0.6 GB"
        )
        let whisper = OnboardingLocalOption(
            model: .whisperLargeV3Turbo,
            title: "Whisper",
            subtitle: LocalModel.whisperLargeV3Turbo.displayName,
            approximateSize: "about 1.6 GB"
        )
        var cohere = LocalModel.recommended(physicalMemory: physicalMemory) == .cohereTranscribe2
            ? [large, nano] : [nano, large]
        cohere[0].isRecommended = true
        return cohere + [whisper]
    }

    static var localOptions: [OnboardingLocalOption] {
        localOptions(forPhysicalMemory: ProcessInfo.processInfo.physicalMemory)
    }

    /// One-time runtime the first Cohere download also installs.
    static let cohereRuntimeNote = "The first Cohere download also sets up a one-time runtime of about 150 MB."

    /// The offered options, plus the person's current model when setup is
    /// replayed on a model the list doesn't offer, so pressing Continue
    /// never switches their engine or starts a download they didn't pick.
    static func options(current: LocalModel) -> [OnboardingLocalOption] {
        guard !localOptions.contains(where: { $0.model == current }) else { return localOptions }
        let currentOption = OnboardingLocalOption(
            model: current,
            title: "Current",
            subtitle: current.displayName,
            approximateSize: "already chosen"
        )
        return [currentOption] + localOptions
    }

    /// The recommended local model: the first option.
    static var recommendedLocalModel: LocalModel { localOptions[0].model }

    static var availableKinds: [OnboardingEngineKind] {
        SelfHostedServerSetup.isEngineAvailable ? [.local, .server, .cloud] : [.local, .cloud]
    }

    /// Starting selection: keep what the person already uses (replayed
    /// onboarding, or a migrated install), else the recommended local model.
    static func initialKind(useCloudEngine: Bool, serverSelected: Bool) -> OnboardingEngineKind {
        if serverSelected, SelfHostedServerSetup.isEngineAvailable { return .server }
        return useCloudEngine ? .cloud : .local
    }

    /// Keep the current model when the person chose it (a replay, or a
    /// downloaded model); a fresh install, which starts on the built-in
    /// Apple fallback, gets the recommended model.
    static func initialLocalModel(current: LocalModel, currentIsChosen: Bool) -> LocalModel {
        if localOptions.contains(where: { $0.model == current }) || currentIsChosen { return current }
        return recommendedLocalModel
    }
}

/// The self-hosted Murmur server engine (PR #120). Its address, token and
/// on/off live in `SelfHostedConnection`; onboarding embeds the shared
/// `ServerConnectionView` to edit them.
enum SelfHostedServerSetup {
    static let isEngineAvailable = true
}

/// Download state for the chosen engine, reduced to what onboarding shows.
enum OnboardingModelStatus: Equatable {
    /// Server or cloud: nothing to download.
    case notNeeded
    case notStarted
    case downloading(fraction: Double)
    case ready
    case failed(String)

    static func make(
        kind: OnboardingEngineKind,
        isDownloaded: Bool,
        state: ModelDownloadState?,
        progress: Double?
    ) -> OnboardingModelStatus {
        guard kind == .local else { return .notNeeded }
        if isDownloaded { return .ready }
        switch state {
        case .downloading?:
            return .downloading(fraction: min(max(progress ?? 0, 0), 1))
        case .failed(let message)?:
            return .failed(message)
        case .idle?, nil:
            return .notStarted
        }
    }

    /// True once a dictation can actually run with this engine.
    var isUsable: Bool {
        switch self {
        case .notNeeded, .ready: return true
        default: return false
        }
    }

    var percentText: String? {
        guard case .downloading(let fraction) = self else { return nil }
        return "\(Int((fraction * 100).rounded(.down)))%"
    }
}

/// Whether the engine step has what it needs to move on.
enum OnboardingEngineValidation {
    static func canContinue(
        kind: OnboardingEngineKind,
        cloudKeyPresent: Bool,
        serverEnabled: Bool
    ) -> Bool {
        switch kind {
        case .local:
            return true
        case .cloud:
            // A missing key would silently fall back to local; insist on it.
            return cloudKeyPresent
        case .server:
            // ServerConnectionView only turns the server on with a valid address.
            return serverEnabled
        }
    }

    /// What Skip saves: the highlighted card when it works as is, else On
    /// this Mac. Skip never starts a download, so local keeps whichever
    /// model is already selected.
    static func skipKind(selected: OnboardingEngineKind, cloudKeyPresent: Bool, serverEnabled: Bool) -> OnboardingEngineKind {
        canContinue(kind: selected, cloudKeyPresent: cloudKeyPresent, serverEnabled: serverEnabled) ? selected : .local
    }

    /// Grey text beside Skip, naming the engine Skip will save.
    static func skipCaption(_ kind: OnboardingEngineKind) -> String {
        switch kind {
        case .local:  return "uses On this Mac"
        case .server: return "uses My Mac server"
        case .cloud:  return "uses Cloud provider"
        }
    }

    static func primaryButtonTitle(kind: OnboardingEngineKind, status: OnboardingModelStatus) -> String {
        switch (kind, status) {
        case (.local, .notStarted), (.local, .failed):
            return "Download & continue"
        default:
            return "Continue"
        }
    }
}

/// What the Try it step saw after the person last held the key. Recognizing
/// speech is not success: the text must also have been typed into the app.
enum TryItOutcome: Equatable {
    case waiting
    /// Heard and typed into the focused app.
    case inserted
    /// Heard, but the text was not typed (it is on the clipboard or in History only).
    case notInserted
    /// Nothing usable came back.
    case failed

    static func make(newest: HistoryEntry?, baselineID: UUID?) -> TryItOutcome {
        guard let newest, newest.id != baselineID, newest.kind == .dictation else { return .waiting }
        if newest.failed { return .failed }
        return newest.injected && !newest.savedWithoutInsertion ? .inserted : .notInserted
    }
}

/// Permissions as onboarding needs them, including the one case the old
/// quit-modal covered: Input Monitoring granted after launch, which only
/// takes effect after a relaunch.
enum OnboardingPermissions {
    /// What to tell the person about Input Monitoring. macOS can report it as
    /// granted while this process still has no push-to-talk tap (it only takes
    /// effect after a restart), so "granted" alone is not "working".
    enum InputMonitoringStatus: Equatable {
        case notGranted
        case needsRestart
        case active

        static func make(granted: Bool, hotkeyListening: Bool) -> InputMonitoringStatus {
            guard granted else { return .notGranted }
            return hotkeyListening ? .active : .needsRestart
        }
    }

    static func needsRelaunchForHotkey(inputMonitoringGranted: Bool, hotkeyListening: Bool) -> Bool {
        inputMonitoringGranted && !hotkeyListening
    }

    /// Cohere keeps its partial files and resumes; Whisper's partial folder
    /// is removed when Murmur quits, so its download begins again.
    static func restartNotice(downloadResumes: Bool) -> String {
        "macOS applies Input Monitoring after Murmur restarts. The model download "
            + (downloadResumes ? "carries on after the restart." : "starts over after the restart.")
    }
}
