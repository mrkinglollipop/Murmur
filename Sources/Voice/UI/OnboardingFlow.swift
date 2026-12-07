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

/// What onboarding offers. One place to change when engines change; the
/// self-hosted server work flips `SelfHostedServerSetup.isEngineAvailable`.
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

/// Address and token for a self-hosted Murmur server (see the server PR's
/// `server/README.md`). Onboarding writes these; the engine reads them.
enum SelfHostedServerSetup {
    /// Off until the server engine is wired into `ASREngineSelector`; while
    /// off, onboarding does not offer the server card, so nobody picks an
    /// engine that would not be used.
    static let isEngineAvailable = false

    static let addressDefaultsKey = "voice.settings.selfHostedAddress"
    static let useServerDefaultsKey = "voice.settings.useSelfHostedServer"
    static let tokenKeychainAccount = "selfHostedServer"

    /// Accepts "mini.local:8787", "http://host:8787/" and similar; defaults
    /// to http (a LAN server). Returns nil for anything that is not a usable
    /// http(s) address.
    static func normalizedBaseURL(_ address: String) -> URL? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    static func healthURL(for baseURL: URL) -> URL {
        baseURL.appendingPathComponent("health")
    }

    /// The token travels in plain text over http.
    static func sendsTokenInClear(_ address: String) -> Bool {
        normalizedBaseURL(address)?.scheme?.lowercased() == "http"
    }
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
        serverAddress: String
    ) -> Bool {
        switch kind {
        case .local:
            return true
        case .cloud:
            // A missing key would silently fall back to local; insist on it.
            return cloudKeyPresent
        case .server:
            return SelfHostedServerSetup.normalizedBaseURL(serverAddress) != nil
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

/// Permissions as onboarding needs them, including the one case the old
/// quit-modal covered: Input Monitoring granted after launch, which only
/// takes effect after a relaunch.
enum OnboardingPermissions {
    static func needsRelaunchForHotkey(inputMonitoringGranted: Bool, hotkeyListening: Bool) -> Bool {
        inputMonitoringGranted && !hotkeyListening
    }
}
