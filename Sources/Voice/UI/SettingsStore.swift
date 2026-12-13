import Foundation
import ServiceManagement
#if canImport(FoundationModels)
import FoundationModels
#endif

/// User-facing setting values, mirroring the underlying enums used by
/// `ActivationController` and `ASREngineSelector`.
enum ActivationKeyOption: String, CaseIterable, Identifiable {
    case fnGlobe = "fnGlobe"
    case rightOption = "rightOption"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fnGlobe: return "fn / Globe"
        case .rightOption: return "Right Option"
        }
    }

    /// Key name used in sentences ("double-tap fn", "double-tap Right Option").
    var shortKeyName: String {
        switch self {
        case .fnGlobe: return "fn"
        case .rightOption: return "Right Option"
        }
    }

    /// Short label shown in the recording HUD key chip.
    var hudLabel: String {
        switch self {
        case .fnGlobe: return "fn"
        case .rightOption: return "⌥"
        }
    }

    var activationKey: ActivationKey {
        switch self {
        case .fnGlobe: return .fnGlobe
        case .rightOption: return .rightOption
        }
    }

    static func from(_ key: ActivationKey) -> ActivationKeyOption {
        switch key {
        case .fnGlobe: return .fnGlobe
        case .rightOption: return .rightOption
        }
    }
}

/// Persists user settings to UserDefaults and applies them live to the
/// running `ActivationController` / `ASREngineSelector` instances owned by
/// the app.
///
/// `@MainActor`-isolated: it's constructed on main (`AppDelegate`) and
/// mutated only via SwiftUI bindings (main thread), and it now needs to call
/// the `@MainActor`-isolated `ModelManager` synchronously from `didSet`.
@MainActor
final class SettingsStore: ObservableObject {

    private enum Keys {
        static let activationKey = "voice.settings.activationKey"
        static let selectedLocalModel = "voice.settings.selectedLocalModel"
        static let selectedCloudModel = "voice.settings.selectedCloudModel"
        static let useCloudEngine = "voice.settings.useCloudEngine"
        static let cleanupEnabled = "voice.settings.cleanupEnabled"
        static let cleanupBackend = "voice.settings.cleanupBackend"
        static let codeAwareMode = "voice.settings.codeAwareMode"
        static let launchAtLogin = "voice.settings.launchAtLogin"
        static let playDictationSound = "voice.settings.playDictationSound"
        static let allowLastResortInputFallback = "voice.settings.allowLastResortInputFallback"
        static let voiceIsolation = "voice.settings.voiceIsolation"
        static let preferredInputDeviceUID = "voice.settings.preferredInputDeviceUID"
        static let excludedInputDeviceUIDs = "voice.settings.excludedInputDeviceUIDs"
        static let useStreaming = "voice.settings.useStreaming"
        static let removeFillerWords = "voice.settings.removeFillerWords"
        static let elevenLabsFilterBackgroundAudio = "voice.settings.elevenLabsFilterBackgroundAudio"
        static let elevenLabsCommitStrategy = "voice.settings.elevenLabsCommitStrategy"
        static let elevenLabsVadThreshold = "voice.settings.elevenLabsVadThreshold"
        static let elevenLabsVadSilenceThresholdSecs = "voice.settings.elevenLabsVadSilenceThresholdSecs"
        static let elevenLabsMinSpeechDurationMs = "voice.settings.elevenLabsMinSpeechDurationMs"
        static let elevenLabsMinSilenceDurationMs = "voice.settings.elevenLabsMinSilenceDurationMs"
        static let geminiVadMode = "voice.settings.geminiVadMode"
        static let geminiStartSensitivity = "voice.settings.geminiStartSensitivity"
        static let geminiEndSensitivity = "voice.settings.geminiEndSensitivity"
        static let geminiPrefixPaddingMs = "voice.settings.geminiPrefixPaddingMs"
        static let geminiSilenceDurationMs = "voice.settings.geminiSilenceDurationMs"
        static let xaiEndpointingMs = "voice.settings.xaiEndpointingMs"
        static let useToggleLock = "voice.settings.useToggleLock"
        static let voiceEditSelectedText = "voice.settings.voiceEditSelectedText"
        static let clipboardHistoryEnabled = "voice.settings.clipboardHistoryEnabled"
        static let smartLeadingSpace = "voice.settings.smartLeadingSpace"
        static let learnFromInlineCorrections = "voice.settings.learnFromInlineCorrections"
        static let selectedLanguage = "voice.settings.selectedLanguage"
        static let speakerGatingEnabled = "voice.settings.speakerGatingEnabled"
        static let speakerGatingSensitivity = "voice.settings.speakerGatingSensitivity"
        static let recordingBudgetMB = "voice.settings.recordingBudgetMB"
    }

    /// Size-budget choices for retained dictation audio (P3 Storage UI).
    static let recordingBudgetOptionsMB: [Int] = [50, 100, 200, 500, 1000]

    /// Common ISO 639-1 codes surfaced in Settings.
    static let supportedLanguages: [(code: String, name: String)] = [
        ("en", "English"),
        ("es", "Spanish"),
        ("fr", "French"),
        ("de", "German"),
        ("it", "Italian"),
        ("pt", "Portuguese"),
        ("nl", "Dutch"),
        ("ja", "Japanese"),
        ("ko", "Korean"),
        ("zh", "Chinese"),
        ("ru", "Russian"),
        ("ar", "Arabic"),
        ("hi", "Hindi"),
    ]

    /// BCP-47 locales for Gemini Live / batch (`languageCodes`). Empty code =
    /// omit the hint so Gemini auto-detects. Regional English variants matter
    /// here — bare `"en"` is not in Google's supported list.
    static let geminiLanguages: [(code: String, name: String)] = [
        ("", "Auto-detect"),
        ("en-US", "English (US)"),
        ("en-GB", "English (UK)"),
        ("en-IN", "English (India)"),
        ("es-US", "Spanish (US)"),
        ("fr-FR", "French"),
        ("de-DE", "German"),
        ("it-IT", "Italian"),
        ("pt-BR", "Portuguese (Brazil)"),
        ("nl-NL", "Dutch"),
        ("ja-JP", "Japanese"),
        ("ko-KR", "Korean"),
        ("cmn-Hans-CN", "Chinese (Simplified)"),
        ("ru-RU", "Russian"),
        ("ar-EG", "Arabic"),
        ("hi-IN", "Hindi"),
    ]

    /// Binding helper: Settings ISO codes → Gemini BCP-47 picker selection.
    nonisolated static func geminiLanguageSelection(from selectedLanguage: String) -> String {
        GeminiLiveOptions.bcp47LanguageCodes(from: selectedLanguage).first ?? ""
    }

    /// Maps a stored language (ISO 639-1 or a Gemini BCP-47 tag) back to the
    /// ISO codes the local engines / xAI / ElevenLabs expect. Empty or unknown → `"en"`.
    /// Never persist Gemini Auto-detect (`""`) or `en-GB` into this field —
    /// those values desync the Language picker and are invalid for other engines.
    nonisolated static func isoLanguageCode(from stored: String) -> String {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        let supported = Set(supportedLanguages.map(\.code))
        if supported.contains(trimmed) { return trimmed }
        let fromGeminiTag: [String: String] = [
            "en-US": "en", "en-GB": "en", "en-IN": "en",
            "es-US": "es",
            "fr-FR": "fr",
            "de-DE": "de",
            "it-IT": "it",
            "pt-BR": "pt",
            "nl-NL": "nl",
            "ja-JP": "ja",
            "ko-KR": "ko",
            "cmn-Hans-CN": "zh",
            "ru-RU": "ru",
            "ar-EG": "ar",
            "hi-IN": "hi",
        ]
        if let iso = fromGeminiTag[trimmed] { return iso }
        if let prefix = trimmed.split(separator: "-").first.map(String.init),
           supported.contains(prefix) {
            return prefix
        }
        return "en"
    }

    /// Keychain-backed storage for user-supplied cloud API keys. Not
    /// persisted to UserDefaults — only the boolean toggle and model choice
    /// are; key presence is cached for published UI state.
    private let keychain: KeychainStore
    let defaults: UserDefaults
    private let profileDirectory: URL?
    private let readAPIKey: (String) -> String?
    /// Like `readAPIKey`, but a Keychain failure throws instead of reading as "no key".
    private let readSecret: (String) throws -> String?
    @Published private(set) var apiKeyPresence: [String: Bool] = [:]

    @Published var activationKeyOption: ActivationKeyOption {
        didSet {
            defaults.set(activationKeyOption.rawValue, forKey: Keys.activationKey)
            applyActivationKey()
        }
    }

    /// The active LOCAL model — this is always what actually runs
    /// transcription. Persisted + applied to the live `ASREngineSelector` on
    /// change and on launch.
    @Published var selectedLocalModel: LocalModel {
        didSet {
            defaults.set(selectedLocalModel.rawValue, forKey: Keys.selectedLocalModel)
            applyLocalModel()
            ensureSelectedModelDownloaded()
        }
    }

    /// Which cloud model is selected when cloud mode is active. Persisted
    /// regardless of `useCloudEngine` so the choice survives toggling back
    /// and forth.
    @Published var selectedCloudModel: CloudModel {
        didSet {
            defaults.set(selectedCloudModel.rawValue, forKey: Keys.selectedCloudModel)
            applyCloudSettings()
        }
    }

    /// Local/Cloud engine toggle. `false` (default) keeps transcription on
    /// the local engine path; `true` routes through
    /// `selectedCloudModel`'s provider (falling back to local if no API key
    /// is stored for it — see `ASREngineSelector.transcribeAndLog`).
    @Published var useCloudEngine: Bool {
        didSet {
            defaults.set(useCloudEngine, forKey: Keys.useCloudEngine)
            applyCloudSettings()
            // The server is used only while the engine is Local
            // (`EngineRouteStore`), so its config follows this switch.
            applySelfHostedSettings()
            // Launch skips the local download while Cloud is on, so switching
            // back to Local fetches the selected model if it is missing (e.g.
            // a Whisper choice that moved to Cohere and lost its old files).
            // Only on a real Cloud -> Local change, and only when this Mac's
            // model will actually be used: re-asserting "not Cloud"
            // (onboarding Skip, pairing) must not start a multi-GB download.
            if Self.shouldFetchLocalModel(
                wasCloud: oldValue, isCloud: useCloudEngine,
                route: engineRoute,
                serverFallback: SelfHostedConnection.fallbackEnabled(defaults)) {
                ensureSelectedModelDownloaded()
            }
        }
    }

    /// Where the next dictation goes. Derived from the Local/Cloud switch
    /// and the server card's switch in one place (`EngineRouteStore`).
    var engineRoute: EngineRoute { EngineRouteStore.route(defaults) }

    /// What the menu bar (and Diagnose) say about `engineRoute`.
    func engineRouteStatus() -> EngineRouteStatus {
        let saved = SelfHostedConnection.saved(defaults: defaults, readToken: readSecret)
        let name = saved.map { defaults.string(forKey: MacShare.pairedServerNameKey) ?? $0.baseURL.host ?? "your server Mac" }
        return EngineRouteStatus.make(.init(
            route: engineRoute,
            localModelName: selectedLocalModel.displayName,
            serverName: name,
            serverNeedsRepair: saved?.needsRepair == true,
            serverRefused: saved != nil && SelfHostedConnection.isRefused(defaults),
            serverFallbackToLocal: SelfHostedConnection.fallbackEnabled(defaults),
            cloudProviderName: selectedCloudModel.provider.shortName,
            cloudKeyPresent: hasAPIKey(for: selectedCloudModel.provider)))
    }

    /// Master on/off for the AI cleanup pass (grammar/punctuation/filler-word
    /// removal). Defaults to OFF (2026-07-03: local engine output was
    /// already clean, and cleanup was a serial ~1.6s pass on the fast path —
    /// now opt-in via the Settings toggle rather than on by default).
    @Published var cleanupEnabled: Bool {
        didSet {
            defaults.set(cleanupEnabled, forKey: Keys.cleanupEnabled)
            applyCleanupSettings()
        }
    }

    /// Which backend runs cleanup — on-device (default) or cloud (BYO key).
    @Published var cleanupBackend: CleanupBackend {
        didSet {
            defaults.set(cleanupBackend.rawValue, forKey: Keys.cleanupBackend)
            applyCleanupSettings()
        }
    }

    /// Code-aware cleanup prompt variant — preserves identifiers/symbols and
    /// honors spoken punctuation, for programmers dictating code.
    @Published var codeAwareMode: Bool {
        didSet {
            defaults.set(codeAwareMode, forKey: Keys.codeAwareMode)
            applyCleanupSettings()
        }
    }

    /// Registers/unregisters the app as a login item via `SMAppService`
    /// (macOS 13+ public API — no helper-app bundle needed). Defaults to off.
    @Published var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Keys.launchAtLogin)
            applyLaunchAtLogin()
        }
    }

    /// Plays a short system sound at dictation start/stop when on. Playback is
    /// gated in `AudioRecorder` via `playDictationSoundProvider`.
    @Published var playDictationSound: Bool {
        didSet {
            defaults.set(playDictationSound, forKey: Keys.playDictationSound)
        }
    }

    /// When off (default), Continuity iPhone and virtual mics (Jump Desktop)
    /// are never a fallback — only an explicit System Settings Sound Input
    /// default can bind them. Wired into `AudioRecorder` via
    /// `allowLastResortInputFallbackProvider`.
    @Published var allowLastResortInputFallback: Bool {
        didSet {
            defaults.set(
                allowLastResortInputFallback,
                forKey: Keys.allowLastResortInputFallback
            )
        }
    }

    /// Apple voice processing on the built-in mic. Off by default until a
    /// real hold confirms the multichannel voice-processing tap carries
    /// speech on channel 0. Wired into `AudioRecorder` via
    /// `voiceIsolationProvider`; takes effect on the next hold.
    @Published var voiceIsolation: Bool {
        didSet {
            defaults.set(voiceIsolation, forKey: Keys.voiceIsolation)
        }
    }

    /// Nil means Automatic. A CoreAudio UID is stable across launches; an
    /// `AudioDeviceID` is not and must never be persisted.
    @Published var preferredInputDeviceUID: String? {
        didSet {
            if let preferredInputDeviceUID, !preferredInputDeviceUID.isEmpty {
                defaults.set(preferredInputDeviceUID, forKey: Keys.preferredInputDeviceUID)
            } else {
                defaults.removeObject(forKey: Keys.preferredInputDeviceUID)
            }
        }
    }

    /// Microphone UIDs the user never wants Automatic or an explicit choice
    /// to select. Exclusions are applied in `AudioRecorder` before picking.
    @Published var excludedInputDeviceUIDs: Set<String> {
        didSet {
            defaults.set(excludedInputDeviceUIDs.sorted(), forKey: Keys.excludedInputDeviceUIDs)
        }
    }

    /// When on (default), the xAI Grok cloud path transcribes live over a
    /// WebSocket DURING the key-hold, so text is ready almost instantly at
    /// release instead of after a post-release batch pass. Only the xAI
    /// provider exposes a streaming socket — every other cloud provider (and
    /// the local engines) ignore this flag and use their batch/file path.
    /// Exposed as a toggle so streaming can be A/B'd against the batch path.
    @Published var useStreaming: Bool {
        didSet {
            defaults.set(useStreaming, forKey: Keys.useStreaming)
            applyCloudSettings()
        }
    }

    /// Applies conservative local hesitation cleanup without a model request.
    /// Gemini also uses its existing smart mode; ElevenLabs remains verbatim
    /// because provider disfluency removal can swallow deliberate corrections.
    /// Cohere only: keep the model in memory between dictations (off by
    /// default; otherwise it is released right after each use).
    @Published var cohereKeepModelLoaded: Bool = VoiceDefaults.shared.bool(forKey: CohereWorker.keepLoadedDefaultsKey) {
        didSet {
            defaults.set(cohereKeepModelLoaded, forKey: CohereWorker.keepLoadedDefaultsKey)
            Task { await CohereWorker.shared.keepLoadedSettingChanged() }
            if cohereKeepModelLoaded, selectedLocalModel.engineID == .cohere {
                asrEngineSelector?.prewarmSelectedModelIfLocal()
            }
        }
    }

    @Published var removeFillerWords: Bool {
        didSet {
            defaults.set(removeFillerWords, forKey: Keys.removeFillerWords)
            applyCloudSettings()
        }
    }

    /// ElevenLabs Scribe RT: suppress other talkers / ambient false activations.
    /// Off by default (previous hardcoded socket). Independent of local
    /// "Focus on my voice" speaker gating.
    @Published var elevenLabsFilterBackgroundAudio: Bool {
        didSet {
            defaults.set(
                elevenLabsFilterBackgroundAudio,
                forKey: Keys.elevenLabsFilterBackgroundAudio
            )
            applyCloudSettings()
        }
    }

    @Published var elevenLabsCommitStrategy: ElevenLabsCommitStrategy {
        didSet {
            defaults.set(
                elevenLabsCommitStrategy.rawValue,
                forKey: Keys.elevenLabsCommitStrategy
            )
            applyCloudSettings()
        }
    }

    @Published var elevenLabsVadThreshold: Double {
        didSet {
            let clamped = ElevenLabsRealtimeOptions.clamp(
                elevenLabsVadThreshold,
                to: ElevenLabsRealtimeOptions.vadThresholdRange
            )
            if clamped != elevenLabsVadThreshold {
                elevenLabsVadThreshold = clamped
                return
            }
            defaults.set(elevenLabsVadThreshold, forKey: Keys.elevenLabsVadThreshold)
            applyCloudSettings()
        }
    }

    @Published var elevenLabsVadSilenceThresholdSecs: Double {
        didSet {
            let clamped = ElevenLabsRealtimeOptions.clamp(
                elevenLabsVadSilenceThresholdSecs,
                to: ElevenLabsRealtimeOptions.vadSilenceRange
            )
            if clamped != elevenLabsVadSilenceThresholdSecs {
                elevenLabsVadSilenceThresholdSecs = clamped
                return
            }
            defaults.set(
                elevenLabsVadSilenceThresholdSecs,
                forKey: Keys.elevenLabsVadSilenceThresholdSecs
            )
            applyCloudSettings()
        }
    }

    @Published var elevenLabsMinSpeechDurationMs: Int {
        didSet {
            let clamped = ElevenLabsRealtimeOptions.clamp(
                elevenLabsMinSpeechDurationMs,
                to: ElevenLabsRealtimeOptions.minSpeechMsRange
            )
            if clamped != elevenLabsMinSpeechDurationMs {
                elevenLabsMinSpeechDurationMs = clamped
                return
            }
            defaults.set(
                elevenLabsMinSpeechDurationMs,
                forKey: Keys.elevenLabsMinSpeechDurationMs
            )
            applyCloudSettings()
        }
    }

    @Published var elevenLabsMinSilenceDurationMs: Int {
        didSet {
            let clamped = ElevenLabsRealtimeOptions.clamp(
                elevenLabsMinSilenceDurationMs,
                to: ElevenLabsRealtimeOptions.minSilenceMsRange
            )
            if clamped != elevenLabsMinSilenceDurationMs {
                elevenLabsMinSilenceDurationMs = clamped
                return
            }
            defaults.set(
                elevenLabsMinSilenceDurationMs,
                forKey: Keys.elevenLabsMinSilenceDurationMs
            )
            applyCloudSettings()
        }
    }

    /// xAI Grok streaming silence window before a new utterance (ms).
    @Published var xaiEndpointingMs: Int {
        didSet {
            let clamped = XAIStreamingTranscriber.clampEndpointingMs(xaiEndpointingMs)
            if clamped != xaiEndpointingMs {
                xaiEndpointingMs = clamped
                return
            }
            defaults.set(xaiEndpointingMs, forKey: Keys.xaiEndpointingMs)
            applyCloudSettings()
        }
    }

    var elevenLabsRealtimeOptions: ElevenLabsRealtimeOptions {
        ElevenLabsRealtimeOptions(
            filterBackgroundAudio: elevenLabsFilterBackgroundAudio,
            commitStrategy: elevenLabsCommitStrategy,
            vadThreshold: elevenLabsVadThreshold,
            vadSilenceThresholdSecs: elevenLabsVadSilenceThresholdSecs,
            minSpeechDurationMs: elevenLabsMinSpeechDurationMs,
            minSilenceDurationMs: elevenLabsMinSilenceDurationMs
        )
    }

    @Published var geminiVadMode: GeminiVadMode {
        didSet {
            defaults.set(geminiVadMode.rawValue, forKey: Keys.geminiVadMode)
            applyCloudSettings()
        }
    }

    @Published var geminiStartSensitivity: GeminiStartSensitivity {
        didSet {
            defaults.set(geminiStartSensitivity.rawValue, forKey: Keys.geminiStartSensitivity)
            applyCloudSettings()
        }
    }

    @Published var geminiEndSensitivity: GeminiEndSensitivity {
        didSet {
            defaults.set(geminiEndSensitivity.rawValue, forKey: Keys.geminiEndSensitivity)
            applyCloudSettings()
        }
    }

    @Published var geminiPrefixPaddingMs: Int {
        didSet {
            let clamped = GeminiLiveOptions.clamp(geminiPrefixPaddingMs, to: GeminiLiveOptions.prefixPaddingRange)
            if clamped != geminiPrefixPaddingMs {
                geminiPrefixPaddingMs = clamped
                return
            }
            defaults.set(geminiPrefixPaddingMs, forKey: Keys.geminiPrefixPaddingMs)
            applyCloudSettings()
        }
    }

    @Published var geminiSilenceDurationMs: Int {
        didSet {
            let clamped = GeminiLiveOptions.clamp(geminiSilenceDurationMs, to: GeminiLiveOptions.silenceDurationRange)
            if clamped != geminiSilenceDurationMs {
                geminiSilenceDurationMs = clamped
                return
            }
            defaults.set(geminiSilenceDurationMs, forKey: Keys.geminiSilenceDurationMs)
            applyCloudSettings()
        }
    }

    var geminiLiveOptions: GeminiLiveOptions {
        GeminiLiveOptions(
            vadMode: geminiVadMode,
            startSensitivity: geminiStartSensitivity,
            endSensitivity: geminiEndSensitivity,
            prefixPaddingMs: geminiPrefixPaddingMs,
            silenceDurationMs: geminiSilenceDurationMs
        ).clamped()
    }

    /// When enabled, double-tap fn within 400ms toggles locked recording mode
    /// (recording continues after release until tapped again).
    @Published var useToggleLock: Bool {
        didSet {
            defaults.set(useToggleLock, forKey: Keys.useToggleLock)
        }
    }

    /// Clipboard history capture. Opt-in: off by default, and while off nothing
    /// is watched, recorded, or decrypted. Already-saved history is untouched.
    @Published var clipboardHistoryEnabled: Bool {
        didSet {
            defaults.set(clipboardHistoryEnabled, forKey: Keys.clipboardHistoryEnabled)
        }
    }

    /// Holds with a readable selection become an edit instruction unless Shift
    /// is held. The preference applies to the next hold.
    @Published var voiceEditSelectedText: Bool {
        didSet {
            defaults.set(voiceEditSelectedText, forKey: Keys.voiceEditSelectedText)
        }
    }

    /// Prepends a leading space before injection when caret context warrants it,
    /// so dictated text doesn't glue to the character before the caret.
    @Published var smartLeadingSpace: Bool {
        didSet {
            defaults.set(smartLeadingSpace, forKey: Keys.smartLeadingSpace)
            applyCleanupSettings()
        }
    }

    /// When on, watch for inline spelling fixes after inject and auto-learn them.
    @Published var learnFromInlineCorrections: Bool {
        didSet {
            guard !isHydrating else { return }
            defaults.set(learnFromInlineCorrections, forKey: Keys.learnFromInlineCorrections)
            applyLearnFromInlineCorrections()
        }
    }

    /// ISO 639-1 language code for ASR backends (default `"en"`).
    @Published var selectedLanguage: String {
        didSet {
            let iso = Self.isoLanguageCode(from: selectedLanguage)
            if iso != selectedLanguage {
                selectedLanguage = iso
                return
            }
            defaults.set(selectedLanguage, forKey: Keys.selectedLanguage)
            applyLanguage()
        }
    }

    /// When on, attenuates audio that doesn't match the enrolled speaker
    /// profile before transcription. Requires a stored profile (session B UI).
    @Published var speakerGatingEnabled: Bool {
        didSet {
            defaults.set(speakerGatingEnabled, forKey: Keys.speakerGatingEnabled)
            applySpeakerGatingSettings()
        }
    }

    /// Cosine-similarity threshold band for speaker gating (session B UI).
    @Published var speakerGatingSensitivity: VoiceGateSensitivity {
        didSet {
            defaults.set(speakerGatingSensitivity.rawValue, forKey: Keys.speakerGatingSensitivity)
            applySpeakerGatingSettings()
        }
    }

    /// Cached voice-profile load for Settings UI. Disk writes during enrollment
    /// are not observable; publish an explicit refresh so the Focus toggle and
    /// Enroll CTA update without requiring an app relaunch.
    @Published private(set) var enrolledVoiceProfile: VoiceProfile?

    /// Ephemeral speaker-gate telemetry for the most recent recording session.
    @Published private(set) var voiceGateTelemetry: VoiceGateTelemetrySnapshot = .empty

    /// Max megabytes of retained dictation audio under Application Support.
    /// Oldest unprotected files are pruned when the budget is exceeded.
    @Published var recordingBudgetMB: Int {
        didSet {
            guard !isHydrating else { return }
            let clamped = Self.clampBudgetMB(recordingBudgetMB)
            if clamped != recordingBudgetMB {
                recordingBudgetMB = clamped
                return
            }
            defaults.set(recordingBudgetMB, forKey: Keys.recordingBudgetMB)
            applyRecordingBudget()
        }
    }

    /// Live usage stats for the Storage section (refreshed on appear / after prune/export).
    @Published private(set) var recordingUsageBytes: Int64 = 0
    @Published private(set) var recordingFileCount: Int = 0

    /// Weak references to the live app components so setting changes apply
    /// immediately without relaunch. Wired in by `AppDelegate` after both
    /// objects exist.
    weak var activationController: ActivationController?
    weak var asrEngineSelector: ASREngineSelector?

    /// Fired after cloud settings (selected model, key lookup) reach the live
    /// selector, so the menu bar / HUD can re-evaluate the provider notice.
    var onCloudSettingsApplied: (() -> Void)?

    /// Service used by `checkProvider(_:)`; injectable for tests.
    var checkServiceProvider: (CloudModel) -> any CloudTranscriptionService = { CloudTranscriberFactory.service(for: $0) }
    weak var audioRecorder: AudioRecorder? {
        didSet { wireVoiceGateTelemetryPublisher() }
    }

    /// Injected by `AppDelegate`; tests never enumerate live CoreAudio state.
    var microphoneDeviceProvider: (() -> [MicrophoneDevice])?

    var microphoneDevices: [MicrophoneDevice] {
        microphoneDeviceProvider?() ?? []
    }

    func isInputDeviceExcluded(_ uid: String) -> Bool {
        excludedInputDeviceUIDs.contains(uid)
    }

    func setInputDeviceExcluded(_ uid: String, excluded: Bool) {
        if excluded {
            excludedInputDeviceUIDs.insert(uid)
        } else {
            excludedInputDeviceUIDs.remove(uid)
        }
    }

    /// Optional history store for prune protect-list + export transcripts.
    weak var historyStore: HistoryStore?

    /// Inline correction watcher — toggle applies here without relaunch.
    weak var correctionWatcher: CorrectionWatcher?

    /// Owns per-model download/storage state (see `ModelManager`). Wired in
    /// by `AppDelegate` alongside the other live components; also exposed to
    /// `SettingsView` so its management list can observe progress directly.
    var modelManager: ModelManager?

    /// Suppresses side-effecting didSets while hydrating from UserDefaults so
    /// init cannot prune with a nil `historyStore` (empty protect list).
    private var isHydrating = true

    init(defaults: UserDefaults = VoiceDefaults.shared, profileDirectory: URL? = nil,
         keychain: KeychainStore = KeychainStore(),
         apiKeyLookup: ((String) -> String?)? = nil,
         downloadedLocalModelLookup: () -> LocalModel? = ModelManager.firstDownloadedModel) {
        self.keychain = keychain
        self.defaults = defaults
        self.profileDirectory = profileDirectory
        let apiKeyReader = apiKeyLookup ?? { keychain.key(for: $0) }
        self.readAPIKey = apiKeyReader
        if let apiKeyLookup {
            self.readSecret = { apiKeyLookup($0) }
        } else {
            self.readSecret = { try keychain.readKey(for: $0) }
        }

        if let raw = defaults.string(forKey: Keys.activationKey),
           let option = ActivationKeyOption(rawValue: raw) {
            activationKeyOption = option
        } else {
            activationKeyOption = .fnGlobe
        }

        if let storedLocalModelRawValue = defaults.string(forKey: Keys.selectedLocalModel) {
            // Existing local selections win without consulting Keychain or the
            // filesystem; this is migration logic, not a reason to touch user
            // state during hydration.
            let resolvedLocalModel = Self.initialLocalModel(
                storedRawValue: storedLocalModelRawValue,
                hasStoredCloudSelection: false,
                hasCloudKey: false,
                downloadedLocalModel: nil
            )
            selectedLocalModel = resolvedLocalModel
            // A removed model (Whisper, 2026-12) no longer decodes and resolved
            // to the recommended Cohere size: save that once so the old value
            // is gone for good (didSet does not run during init).
            if resolvedLocalModel.rawValue != storedLocalModelRawValue {
                defaults.set(resolvedLocalModel.rawValue, forKey: Keys.selectedLocalModel)
            }
        } else {
            let hasCloudKey = CloudProvider.allCases.contains { provider in
                guard let key = apiKeyReader(provider.keychainAccount) else { return false }
                return !key.isEmpty
            }
            let hasStoredCloudSelection = defaults.object(forKey: Keys.useCloudEngine) != nil
                || defaults.string(forKey: Keys.selectedCloudModel) != nil
            let resolvedLocalModel = Self.initialLocalModel(
                storedRawValue: nil,
                hasStoredCloudSelection: hasStoredCloudSelection,
                hasCloudKey: hasCloudKey,
                downloadedLocalModel: downloadedLocalModelLookup()
            )
            selectedLocalModel = resolvedLocalModel
            defaults.set(resolvedLocalModel.rawValue, forKey: Keys.selectedLocalModel)
        }

        // A previously-stored (or the static `.default`) selection may point
        // at a model that's since been retired from the picker (plan 013 —
        // AssemblyAI/Deepgram/Groq/OpenAI stay compiled as scaffolding but
        // are no longer offered). Presenting or using a hidden model would
        // be worse than falling back, so correct it to xAI and persist that
        // correction immediately.
        let storedCloudModel: CloudModel
        if let raw = defaults.string(forKey: Keys.selectedCloudModel),
           let model = CloudModel(rawValue: raw) {
            storedCloudModel = model
        } else {
            storedCloudModel = .default
        }
        let resolvedCloudModel = CloudModel.selectableOrFallback(storedCloudModel)
        selectedCloudModel = resolvedCloudModel
        if resolvedCloudModel != storedCloudModel {
            defaults.set(resolvedCloudModel.rawValue, forKey: Keys.selectedCloudModel)
        }

        useCloudEngine = defaults.bool(forKey: Keys.useCloudEngine)

        if defaults.object(forKey: Keys.cleanupEnabled) != nil {
            cleanupEnabled = defaults.bool(forKey: Keys.cleanupEnabled)
        } else {
            cleanupEnabled = false
        }

        if let raw = defaults.string(forKey: Keys.cleanupBackend),
           let backend = CleanupBackend(rawValue: raw) {
            cleanupBackend = backend
        } else {
            cleanupBackend = .onDevice
        }

        codeAwareMode = defaults.bool(forKey: Keys.codeAwareMode)

        // Reflect the actual SMAppService registration status rather than
        // trusting the persisted flag blindly — the user (or macOS) may have
        // toggled this outside the app via System Settings → Login Items.
        launchAtLogin = SMAppService.mainApp.status == .enabled

        if defaults.object(forKey: Keys.playDictationSound) != nil {
            playDictationSound = defaults.bool(forKey: Keys.playDictationSound)
        } else {
            playDictationSound = false
        }

        if defaults.object(forKey: Keys.allowLastResortInputFallback) != nil {
            allowLastResortInputFallback = defaults.bool(forKey: Keys.allowLastResortInputFallback)
        } else {
            allowLastResortInputFallback = false
        }

        if defaults.object(forKey: Keys.voiceIsolation) != nil {
            voiceIsolation = defaults.bool(forKey: Keys.voiceIsolation)
        } else {
            voiceIsolation = false
        }

        preferredInputDeviceUID = defaults.string(forKey: Keys.preferredInputDeviceUID)
        excludedInputDeviceUIDs = Set(defaults.stringArray(forKey: Keys.excludedInputDeviceUIDs) ?? [])

        if defaults.object(forKey: Keys.useStreaming) != nil {
            useStreaming = defaults.bool(forKey: Keys.useStreaming)
        } else {
            useStreaming = true
        }

        if defaults.object(forKey: Keys.removeFillerWords) != nil {
            removeFillerWords = defaults.bool(forKey: Keys.removeFillerWords)
        } else {
            removeFillerWords = true
        }

        elevenLabsFilterBackgroundAudio = defaults.bool(forKey: Keys.elevenLabsFilterBackgroundAudio)

        if let raw = defaults.string(forKey: Keys.elevenLabsCommitStrategy),
           let strategy = ElevenLabsCommitStrategy(rawValue: raw) {
            elevenLabsCommitStrategy = strategy
        } else {
            elevenLabsCommitStrategy = .manual
        }

        if defaults.object(forKey: Keys.elevenLabsVadThreshold) != nil {
            elevenLabsVadThreshold = ElevenLabsRealtimeOptions.clamp(
                defaults.double(forKey: Keys.elevenLabsVadThreshold),
                to: ElevenLabsRealtimeOptions.vadThresholdRange
            )
        } else {
            elevenLabsVadThreshold = ElevenLabsRealtimeOptions.defaults.vadThreshold
        }

        if defaults.object(forKey: Keys.elevenLabsVadSilenceThresholdSecs) != nil {
            elevenLabsVadSilenceThresholdSecs = ElevenLabsRealtimeOptions.clamp(
                defaults.double(forKey: Keys.elevenLabsVadSilenceThresholdSecs),
                to: ElevenLabsRealtimeOptions.vadSilenceRange
            )
        } else {
            elevenLabsVadSilenceThresholdSecs = ElevenLabsRealtimeOptions.defaults.vadSilenceThresholdSecs
        }

        if defaults.object(forKey: Keys.elevenLabsMinSpeechDurationMs) != nil {
            elevenLabsMinSpeechDurationMs = ElevenLabsRealtimeOptions.clamp(
                defaults.integer(forKey: Keys.elevenLabsMinSpeechDurationMs),
                to: ElevenLabsRealtimeOptions.minSpeechMsRange
            )
        } else {
            elevenLabsMinSpeechDurationMs = ElevenLabsRealtimeOptions.defaults.minSpeechDurationMs
        }

        if defaults.object(forKey: Keys.elevenLabsMinSilenceDurationMs) != nil {
            elevenLabsMinSilenceDurationMs = ElevenLabsRealtimeOptions.clamp(
                defaults.integer(forKey: Keys.elevenLabsMinSilenceDurationMs),
                to: ElevenLabsRealtimeOptions.minSilenceMsRange
            )
        } else {
            elevenLabsMinSilenceDurationMs = ElevenLabsRealtimeOptions.defaults.minSilenceDurationMs
        }

        if let raw = defaults.string(forKey: Keys.geminiVadMode),
           let mode = GeminiVadMode(rawValue: raw) {
            geminiVadMode = mode
        } else {
            geminiVadMode = .manual
        }

        if let raw = defaults.string(forKey: Keys.geminiStartSensitivity),
           let sensitivity = GeminiStartSensitivity(rawValue: raw) {
            geminiStartSensitivity = sensitivity
        } else {
            geminiStartSensitivity = .high
        }

        if let raw = defaults.string(forKey: Keys.geminiEndSensitivity),
           let sensitivity = GeminiEndSensitivity(rawValue: raw) {
            geminiEndSensitivity = sensitivity
        } else {
            geminiEndSensitivity = .high
        }

        if defaults.object(forKey: Keys.geminiPrefixPaddingMs) != nil {
            geminiPrefixPaddingMs = GeminiLiveOptions.clamp(
                defaults.integer(forKey: Keys.geminiPrefixPaddingMs),
                to: GeminiLiveOptions.prefixPaddingRange
            )
        } else {
            geminiPrefixPaddingMs = GeminiLiveOptions.defaults.prefixPaddingMs
        }

        if defaults.object(forKey: Keys.geminiSilenceDurationMs) != nil {
            geminiSilenceDurationMs = GeminiLiveOptions.clamp(
                defaults.integer(forKey: Keys.geminiSilenceDurationMs),
                to: GeminiLiveOptions.silenceDurationRange
            )
        } else {
            geminiSilenceDurationMs = GeminiLiveOptions.defaults.silenceDurationMs
        }

        if defaults.object(forKey: Keys.xaiEndpointingMs) != nil {
            xaiEndpointingMs = XAIStreamingTranscriber.clampEndpointingMs(
                defaults.integer(forKey: Keys.xaiEndpointingMs)
            )
        } else {
            xaiEndpointingMs = XAIStreamingTranscriber.defaultEndpointingMs
        }

        useToggleLock = defaults.bool(forKey: Keys.useToggleLock)
        clipboardHistoryEnabled = defaults.bool(forKey: Keys.clipboardHistoryEnabled)

        if defaults.object(forKey: Keys.voiceEditSelectedText) != nil {
            voiceEditSelectedText = defaults.bool(forKey: Keys.voiceEditSelectedText)
        } else {
            voiceEditSelectedText = true
        }

        if defaults.object(forKey: Keys.smartLeadingSpace) != nil {
            smartLeadingSpace = defaults.bool(forKey: Keys.smartLeadingSpace)
        } else {
            smartLeadingSpace = true
        }

        if defaults.object(forKey: Keys.learnFromInlineCorrections) != nil {
            learnFromInlineCorrections = defaults.bool(forKey: Keys.learnFromInlineCorrections)
        } else {
            learnFromInlineCorrections = true
        }

        if let lang = defaults.string(forKey: Keys.selectedLanguage), !lang.isEmpty {
            let iso = Self.isoLanguageCode(from: lang)
            selectedLanguage = iso
            if iso != lang {
                defaults.set(iso, forKey: Keys.selectedLanguage)
            }
        } else {
            selectedLanguage = "en"
        }

        speakerGatingEnabled = defaults.bool(forKey: Keys.speakerGatingEnabled)

        if let raw = defaults.string(forKey: Keys.speakerGatingSensitivity),
           let sensitivity = VoiceGateSensitivity(rawValue: raw) {
            speakerGatingSensitivity = sensitivity
        } else {
            speakerGatingSensitivity = .medium
        }

        enrolledVoiceProfile = VoiceProfileStore(directoryURL: profileDirectory).load()

        if defaults.object(forKey: Keys.recordingBudgetMB) != nil {
            recordingBudgetMB = Self.clampBudgetMB(defaults.integer(forKey: Keys.recordingBudgetMB))
        } else {
            recordingBudgetMB = RecordingRetention.defaultBudgetMB
        }

        refreshRecordingUsage()
        isHydrating = false
        refreshKeyPresence()
    }

    /// Call once after `activationController` / `asrEngineSelector` are set,
    /// to push the persisted settings onto the freshly-constructed live
    /// objects (they otherwise start with their own hardcoded defaults).
    func applyOnLaunch() {
        applyActivationKey(restartTap: false)
        applyLanguage()
        // Cloud settings first: the local-model step decides whether to
        // prewarm from the selector's cloud state.
        applyCloudSettings()
        applyLocalModel()
        // Never download a multi-GB local model silently for someone using
        // cloud dictation; they opt in from Settings or onboarding.
        if !useCloudEngine { ensureSelectedModelDownloaded() }
        applyCleanupSettings()
        applyLearnFromInlineCorrections()
        refreshEnrolledVoiceProfile(autoEnableGatingIfPresent: false)
        applySpeakerGatingSettings()
        applyRecordingBudget()
        refreshRecordingUsage()
    }

    /// Bytes currently allowed for retained recordings.
    var recordingBudgetBytes: Int64 {
        Int64(recordingBudgetMB) * 1024 * 1024
    }

    static func clampBudgetMB(_ value: Int) -> Int {
        if recordingBudgetOptionsMB.contains(value) { return value }
        // Nearest option for any hand-edited defaults value.
        return recordingBudgetOptionsMB.min(by: { abs($0 - value) < abs($1 - value) })
            ?? RecordingRetention.defaultBudgetMB
    }

    func refreshRecordingUsage() {
        recordingUsageBytes = RecordingRetention.usageBytes()
        recordingFileCount = RecordingRetention.fileCount()
    }

    func applyRecordingBudget() {
        let keep = historyStore?.protectedAudioPaths() ?? []
        RecordingRetention.pruneNow(
            keepPaths: keep,
            maxCount: RecordingRetention.runawayFileCeiling,
            maxBytes: recordingBudgetBytes
        )
        historyStore?.clearMissingAudioPaths()
        refreshRecordingUsage()
    }

    /// Re-read `voice-profile.json`. When `autoEnableGatingIfPresent` is true
    /// and a profile exists, turn Focus on my voice on so a finished enrollment
    /// is immediately usable (toggle used to stay disabled until relaunch).
    func refreshEnrolledVoiceProfile(autoEnableGatingIfPresent: Bool) {
        let profile = VoiceProfileStore(directoryURL: profileDirectory).load()
        enrolledVoiceProfile = profile
        guard autoEnableGatingIfPresent, profile != nil else {
            applySpeakerGatingSettings()
            return
        }
        if !speakerGatingEnabled {
            speakerGatingEnabled = true
        } else {
            applySpeakerGatingSettings()
        }
    }

    func clearEnrolledVoiceProfile() {
        enrolledVoiceProfile = nil
        if speakerGatingEnabled {
            speakerGatingEnabled = false
        }
    }

    /// The local model is always kept current on the selector — it's the
    /// active engine when cloud mode is off, and the fallback engine when
    /// cloud mode is on but no key is available.
    /// Re-reads the saved Murmur server connection (address, token, on/off) and
    /// pushes it onto the selector. Call after onboarding or Settings change it.
    func applySelfHostedSettings() {
        asrEngineSelector?.selfHostedConfig = currentSelfHostedConfig()
        // Captures no main-actor state: makeEngine may run off the main thread.
        asrEngineSelector?.reloadSelfHostedConfig = { [defaults, readSecret] in
            SelfHostedConnection.current(defaults: defaults, readToken: readSecret)
        }
        asrEngineSelector?.savedSelfHostedConfig = { [defaults, readSecret] in
            SelfHostedConnection.saved(defaults: defaults, readToken: readSecret)
        }
        asrEngineSelector?.selfHostedFallbackToLocal = SelfHostedConnection.fallbackEnabled(defaults)
        NotificationCenter.default.post(name: .murmurEngineRouteChanged, object: nil)
    }

    /// Reads the pairing key with the throwing reader, so an unreadable key
    /// is told apart from "no key" (see `SelfHostedConnection.current`).
    private func currentSelfHostedConfig() -> SelfHostedConfig? {
        SelfHostedConnection.current(defaults: defaults, readToken: readSecret)
    }

    private func applyLocalModel() {
        applySelfHostedSettings()
        asrEngineSelector?.selectedModel = selectedLocalModel
        // Cohere loads on demand; only prewarm when the user opted into
        // keeping it loaded.
        if selectedLocalModel.engineID == .cohere, cohereKeepModelLoaded {
            asrEngineSelector?.prewarmSelectedModelIfLocal()
        }
    }

    /// Pushes the cloud engine choice + Keychain lookup closure onto the
    /// live `ASREngineSelector`. `cloudModel` is nil when `useCloudEngine` is
    /// false, which keeps the selector on its local-only path.
    private func applyCloudSettings() {
        guard let asrEngineSelector else { return }
        asrEngineSelector.cloudModel = useCloudEngine ? selectedCloudModel : nil
        asrEngineSelector.apiKeyProvider = { [readAPIKey] provider in
            readAPIKey(provider.keychainAccount)
        }
        asrEngineSelector.xaiStreamingEnabled = useStreaming
        asrEngineSelector.removeFillerWordsEnabled = removeFillerWords
        asrEngineSelector.elevenLabsRealtimeOptions = elevenLabsRealtimeOptions
        asrEngineSelector.geminiLiveOptions = geminiLiveOptions
        asrEngineSelector.xaiEndpointingMs = xaiEndpointingMs
        onCloudSettingsApplied?()
    }

    /// Pushes the cleanup toggle, code-aware flag, and a freshly-built
    /// cleanup service onto the live `ASREngineSelector`. Rebuilding the
    /// service on every settings change is cheap (both backends are
    /// stateless constructions) and keeps it in sync with backend/key
    /// changes without extra invalidation bookkeeping.
    private func applyCleanupSettings() {
        guard let asrEngineSelector else { return }
        asrEngineSelector.cleanupEnabled = cleanupEnabled
        asrEngineSelector.codeAware = codeAwareMode
        asrEngineSelector.smartLeadingSpaceEnabled = smartLeadingSpace
        asrEngineSelector.cleanupService = CleanupFactory.service(
            backend: cleanupBackend,
            openAIKey: readAPIKey(Self.cleanupKeyAccount),
            xaiKey: readAPIKey(CloudProvider.xai.keychainAccount)
        )
    }

    private func applyLearnFromInlineCorrections() {
        correctionWatcher?.isEnabled = learnFromInlineCorrections
    }

    private func applyLanguage() {
        let language = Self.isoLanguageCode(from: selectedLanguage)
        asrEngineSelector?.selectedLanguage = language
        modelManager?.updateAppleSpeechLanguage(language)
        if selectedLocalModel == .appleSpeech {
            modelManager?.downloadIfNeeded(.appleSpeech)
        }
    }

    private func applySpeakerGatingSettings() {
        audioRecorder?.updateSpeakerGating(
            enabled: speakerGatingEnabled,
            sensitivity: speakerGatingSensitivity
        )
    }

    private func wireVoiceGateTelemetryPublisher() {
        audioRecorder?.voiceGateTelemetryPublisher = { [weak self] snapshot in
            self?.voiceGateTelemetry = snapshot
        }
    }

    /// Formats retained-audio usage for the Storage UI.
    static func formatByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }

    /// Keychain account the cleanup cloud (OpenAI) key is stored under —
    /// distinct from the cloud-ASR provider accounts in `CloudProvider`.
    private static let cleanupKeyAccount = "cleanup-openai"

    /// Re-reads only presence flags. Views consume this published cache and
    /// never synchronously query Keychain from their body.
    func refreshKeyPresence() {
        var presence = Dictionary(uniqueKeysWithValues: CloudProvider.allCases.map {
            ($0.keychainAccount, !(readAPIKey($0.keychainAccount) ?? "").isEmpty)
        })
        presence[Self.cleanupKeyAccount] = !(readAPIKey(Self.cleanupKeyAccount) ?? "").isEmpty
        apiKeyPresence = presence
    }

    var hasXAIKey: Bool {
        apiKeyPresence[CloudProvider.xai.keychainAccount] == true
    }

    var hasCleanupKey: Bool {
        apiKeyPresence[Self.cleanupKeyAccount] == true
    }

    /// Saves the cleanup cloud API key and republishes cleanup settings so a
    /// live cloud-backend session picks it up immediately.
    /// Returns `false` if the Keychain write failed (input should stay in UI).
    @discardableResult
    func saveCleanupKey(_ value: String) -> Bool {
        guard keychain.setKey(value, for: Self.cleanupKeyAccount) else { return false }
        applyCleanupSettings()
        refreshKeyPresence()
        return true
    }

    /// Removes the stored cleanup cloud API key.
    func removeCleanupKey() {
        keychain.deleteKey(for: Self.cleanupKeyAccount)
        applyCleanupSettings()
        refreshKeyPresence()
    }

    /// The raw cleanup cloud API key, if any — used by `TransformRunner` via
    /// `AppDelegate`'s transform-credentials wiring, which reuses cleanup's Keychain
    /// account rather than a separate one (a Transform run shares cleanup's
    /// backend-selection logic).
    func cleanupKeyValue() -> String? {
        readAPIKey(Self.cleanupKeyAccount)
    }

    /// Backend choice + keys for a Transform run, resolved fresh so a Settings
    /// change applies to the very next run. Wired into `ASREngineSelector`,
    /// `HotkeyController`, and `TransformsView` as a single provider closure.
    func transformCredentials() -> TransformCredentials {
        TransformCredentials(
            backend: cleanupBackend,
            openAIKey: readAPIKey(Self.cleanupKeyAccount),
            xaiKey: readAPIKey(CloudProvider.xai.keychainAccount)
        )
    }

    /// Whether the on-device cleanup model is currently usable on this
    /// machine (macOS 26+ with Apple Intelligence enabled/downloaded). The
    /// View uses this to warn when On-device is selected but unavailable.
    var onDeviceCleanupAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        } else {
            return false
        }
        #else
        return false
        #endif
    }

    // MARK: - API key management (Keychain-backed)

    /// Saves `value` as the API key for `provider` and republishes cloud
    /// settings so a live `useCloudEngine` session picks it up immediately.
    /// Returns `false` if the Keychain write failed (input should stay in UI).
    @discardableResult
    func saveAPIKey(_ value: String, for provider: CloudProvider) -> Bool {
        guard keychain.setKey(value, for: provider.keychainAccount) else { return false }
        // A fresh key earns a fresh try: forget any refusal recorded for the old one.
        providerHealth.keySaved(for: provider)
        // Refresh presence first: applyCloudSettings rebuilds the menu's engine
        // line, which reads this cache.
        refreshKeyPresence()
        applyCloudSettings()
        if provider == .xai {
            applyCleanupSettings()
        }
        return true
    }

    /// Removes the stored API key for `provider`.
    func removeAPIKey(for provider: CloudProvider) {
        keychain.deleteKey(for: provider.keychainAccount)
        refreshKeyPresence()
        applyCloudSettings()
        if provider == .xai {
            applyCleanupSettings()
        }
    }

    // MARK: - Provider health (plan 034)

    /// The live health record (the selector's, so tests and the app agree).
    var providerHealth: ProviderHealthStore { asrEngineSelector?.providerHealth ?? .shared }

    /// The notice for `provider` while it refuses (billing/auth), else nil.
    func refusalNotice(for provider: CloudProvider) -> ProviderNotice? {
        guard let notice = providerHealth.notice(for: provider), notice.kind.isRefusal else { return nil }
        return notice
    }

    enum ProviderCheckResult: Equatable {
        case ok
        case rejected(CloudFailureKind)
        case noKey
        case failed(String)
    }

    /// "Check now": one 1 s silent clip to the provider's batch endpoint. A 2xx
    /// (even with an empty transcript) clears the notice; a refusal updates it.
    /// Reads the key into a local, never logs or returns it.
    func checkProvider(_ provider: CloudProvider) async -> ProviderCheckResult {
        guard let key = readAPIKey(provider.keychainAccount), !key.isEmpty else { return .noKey }
        guard let model = CloudModel.selectable.first(where: { $0.provider == provider })
                ?? CloudModel.allCases.first(where: { $0.provider == provider }) else {
            return .failed("No model for \(provider.displayName)")
        }
        let clip = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-check-\(UUID().uuidString).wav")
        guard (try? Self.silentWAV(seconds: 1).write(to: clip, options: .atomic)) != nil else {
            return .failed("Couldn't write test clip")
        }
        defer { try? FileManager.default.removeItem(at: clip) }
        let health = providerHealth
        do {
            _ = try await checkServiceProvider(model).transcribe(
                audioURL: clip, apiKey: key, model: model,
                language: Self.isoLanguageCode(from: selectedLanguage))
            health.recordSuccess(provider)
            return .ok
        } catch let error as CloudTranscriptionError where error.isEmptyTranscript {
            health.recordSuccess(provider)
            return .ok
        } catch {
            let kind = CloudFailureClassifier.kind(of: error)
            if kind == .transient {
                return .failed(StreamingCoordinator.startFailureDescription(error))
            }
            health.recordFailure(provider, error: error)
            return .rejected(kind)
        }
    }

    /// 16 kHz mono 16-bit PCM WAV of silence.
    static func silentWAV(seconds: Int) -> Data {
        let sampleRate = 16_000
        let dataBytes = sampleRate * seconds * 2
        var data = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        data.append(Data(count: dataBytes))
        return data
    }

    /// Whether a non-empty API key is currently stored for `provider`.
    func hasAPIKey(for provider: CloudProvider) -> Bool {
        apiKeyPresence[provider.keychainAccount] == true
    }

    /// Kicks off a download for the currently-selected local model if it
    /// isn't present on disk yet — this is the selection→download wiring:
    /// picking a model in Settings (or launching with one already selected)
    /// triggers acquisition through `ModelManager` (progress + failure
    /// recovery), rather than the old behavior of silently downloading on
    /// first transcription. No-op for the Parakeet sidecar model and for
    /// models already downloaded.
    /// The model dictation would switch to if the selected local model were
    /// deleted now, or nil when no other local model is downloaded.
    func replacementIfDeleting(
        _ model: LocalModel,
        lookup: (LocalModel) -> LocalModel? = ModelManager.firstDownloadedModelOtherThan
    ) -> LocalModel? {
        guard selectedLocalModel == model else { return nil }
        return lookup(model)
    }

    /// Call right after deleting `model`: when it was the selected local model,
    /// moves the selection to another downloaded one so dictation keeps working.
    /// Returns the model switched to, or nil when nothing needed (or was
    /// possible) to switch.
    @discardableResult
    func switchAwayFromDeleted(
        _ model: LocalModel,
        lookup: (LocalModel) -> LocalModel? = ModelManager.firstDownloadedModelOtherThan
    ) -> LocalModel? {
        guard let replacement = replacementIfDeleting(model, lookup: lookup) else { return nil }
        selectedLocalModel = replacement
        return replacement
    }

    /// Whether a Local/Cloud switch change should fetch the selected local
    /// model: only a true Cloud -> Local change, and only when this Mac's
    /// model is the route or the server's fallback.
    nonisolated static func shouldFetchLocalModel(
        wasCloud: Bool, isCloud: Bool, route: EngineRoute, serverFallback: Bool
    ) -> Bool {
        guard wasCloud, !isCloud else { return false }
        switch route {
        case .thisMac: return true
        case .myMac: return serverFallback
        case .cloud: return false
        }
    }

    private func ensureSelectedModelDownloaded() {
        guard let modelManager else { return }
        modelManager.downloadIfNeeded(selectedLocalModel)
    }

    /// Preserves an existing local selection or the actual cached model.
    /// Without prior cloud setup or a usable cache, fall back to Apple until
    /// onboarding picks (and downloads) the recommended Cohere model.
    nonisolated static func initialLocalModel(
        storedRawValue: String?,
        hasStoredCloudSelection: Bool,
        hasCloudKey: Bool,
        downloadedLocalModel: LocalModel?,
        recommended: LocalModel = LocalModel.recommendedForThisMac
    ) -> LocalModel {
        if let storedRawValue {
            return LocalModel(rawValue: storedRawValue) ?? recommended
        }
        if let downloadedLocalModel { return downloadedLocalModel }
        if !hasStoredCloudSelection && !hasCloudKey {
            return .appleSpeech
        }
        return recommended
    }

    /// Registers/unregisters `SMAppService.mainApp` to match `launchAtLogin`.
    /// Both calls can throw (e.g. no Info.plist login-item entry, or the user
    /// denies it in System Settings) — failures are logged and the published
    /// flag is reverted to the actual post-attempt status rather than lying
    /// about what happened.
    private func applyLaunchAtLogin() {
        do {
            if launchAtLogin {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            vlog("SMAppService.mainApp register/unregister failed: \(error.localizedDescription)")
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    /// Applies the activation key to the live `ActivationController`. When
    /// `restartTap` is true (default — a live setting change) the tap is
    /// stopped and restarted so the change takes effect immediately without
    /// relaunching the app.
    private func applyActivationKey(restartTap: Bool = true) {
        guard let controller = activationController else { return }
        controller.activationKey = activationKeyOption.activationKey
        if restartTap {
            controller.stop()
            controller.start()
        }
    }
}
