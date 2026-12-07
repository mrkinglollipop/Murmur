import Foundation

// MARK: - Local ASR Model

/// The on-device speech-recognition models the user can select, ordered
/// best-first (used as the `CaseIterable` / picker order).
///
/// Each case owns both "which engine family" (WhisperKit, the Parakeet MLX
/// sidecar, or the Cohere MLX worker) and, for WhisperKit cases, the exact model repo identifier passed
/// to `WhisperKit(model:)`. WhisperKit resolves these against its Hugging
/// Face model repo (argmaxinc/whisperkit-coreml) and downloads on first use.
///
/// WhisperKit model IDs verified against the argmaxinc/WhisperKit README's
/// documented naming convention (`openai_whisper-<size>`, with `-v3` /
/// `-v3-turbo` / distil variants published under the same repo). Stored as a
/// plain `String` (not baked into fixed logic) specifically so a wrong ID is
/// a one-line fix here rather than a structural change.
enum LocalModel: String, CaseIterable, Identifiable, Codable {
    case appleSpeech          = "appleSpeech"
    case whisperLargeV3Turbo = "whisperLargeV3Turbo"
    case cohereTranscribe2   = "cohereTranscribe2"
    case cohereTranscribe2Nano = "cohereTranscribe2Nano"
    case parakeetTDT06BV3    = "parakeetTDT06BV3"
    case whisperLargeV3      = "whisperLargeV3"
    case distilWhisperLargeV3 = "distilWhisperLargeV3"
    case whisperBase         = "whisperBase"

    var id: String { rawValue }

    /// WhisperKit baseline (integration tests and the engine selector's
    /// placeholder). The model a new install gets is `recommendedForThisMac`.
    static let `default`: LocalModel = .whisperLargeV3Turbo

    /// Cohere Transcribe 2 is the default local engine: Large on Macs with
    /// 16 GB of memory or more, Nano below that.
    static func recommended(physicalMemory: UInt64) -> LocalModel {
        // 15,500 MiB (about 15.1 GiB), so a 16 GB Mac that reports a little
        // under 16 GiB still counts.
        physicalMemory >= 15_500 * 1_024 * 1_024 ? .cohereTranscribe2 : .cohereTranscribe2Nano
    }

    static var recommendedForThisMac: LocalModel {
        recommended(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }

    var displayName: String {
        switch self {
        case .appleSpeech:           return "Apple (built in)"
        case .whisperLargeV3Turbo:  return "Whisper large-v3-turbo"
        case .cohereTranscribe2:    return "Cohere Transcribe 2 (MLX)"
        case .cohereTranscribe2Nano: return "Cohere Transcribe 2 Nano (MLX)"
        case .parakeetTDT06BV3:     return "Parakeet TDT 0.6B v3"
        case .whisperLargeV3:       return "Whisper large-v3"
        case .distilWhisperLargeV3: return "distil-whisper large-v3"
        case .whisperBase:          return "Whisper base (fast/small)"
        }
    }

    /// Which engine family backs this model.
    var engineID: ASREngineID {
        switch self {
        case .appleSpeech:
            return .appleSpeech
        case .parakeetTDT06BV3:
            return .parakeet
        case .cohereTranscribe2, .cohereTranscribe2Nano:
            return .cohere
        default:
            return .whisperKit
        }
    }

    /// WhisperKit model repo identifier (per argmaxinc/WhisperKit's
    /// documented `openai_whisper-*` / distil naming). `nil` for the
    /// Parakeet case, which doesn't go through WhisperKit at all.
    var whisperKitModelID: String? {
        switch self {
        // NOTE: turbo uses an underscore before "turbo" in this repo
        // (`openai_whisper-large-v3_turbo`), unlike the other `-v3` variants.
        // Using the hyphen form makes WhisperKit's glob miss and fall back to
        // an ambiguous `*openai*` match, producing a doubled-prefix error.
        case .whisperLargeV3Turbo:  return "openai_whisper-large-v3_turbo"
        case .whisperLargeV3:       return "openai_whisper-large-v3"
        case .distilWhisperLargeV3: return "distil-whisper_distil-large-v3"
        case .whisperBase:          return "openai_whisper-base"
        case .parakeetTDT06BV3:     return nil
        case .appleSpeech:           return nil
        case .cohereTranscribe2, .cohereTranscribe2Nano: return nil
        }
    }

    /// Hugging Face repo the MLX worker loads for the Cohere models (`nil`
    /// for every other engine). 8-bit affine conversions published by
    /// mlx-community on 2026-12-07: their card reports transcripts identical
    /// to the transformers reference on 54/56 clips, same as the bf16 weights,
    /// at roughly 60% of the disk and memory. Stored as a plain string so a
    /// repo rename is a one-line fix here.
    var cohereRepoID: String? {
        switch self {
        case .cohereTranscribe2:     return "mlx-community/cohere-transcribe-2.0-8bit"
        case .cohereTranscribe2Nano: return "mlx-community/cohere-transcribe-2.0-nano-8bit"
        default:                     return nil
        }
    }

    /// Exact Hugging Face commit the app downloads and will load. Bump
    /// deliberately (and re-check the model) rather than following `main`.
    var cohereRevision: String {
        switch self {
        case .cohereTranscribe2:     return "062c60e1cbad7fdb2591235b569fb8ba6b709f8b"
        case .cohereTranscribe2Nano: return "a672c2ff33b580749bd81473b4526a1a0b021e9f"
        default:                     return ""
        }
    }

    /// Upstream model name, used in the stored history engine tag
    /// (`cohere:<name>`) so history keeps meaning if the quantized repo changes.
    var cohereModelName: String? {
        switch self {
        case .cohereTranscribe2:     return "cohere-transcribe-2.0"
        case .cohereTranscribe2Nano: return "cohere-transcribe-2.0-nano"
        default:                     return nil
        }
    }
}

// MARK: - Cloud ASR Model

/// Cloud transcription providers shown in Settings. Selectable cases are
/// xAI Grok Voice Transcribe 2.0, ElevenLabs Scribe v2 Realtime, and Gemini 3.5 Transcribe
/// Live; retired providers remain for Keychain/factory compatibility but are
/// hidden from the picker. Batch uploads are wired via `CloudTranscriber`;
/// streaming via `XAIStreamingTranscriber`, `ElevenLabsRealtimeTranscriber`,
/// and `GeminiLiveTranscriber`.
enum CloudModel: String, CaseIterable, Identifiable, Codable {
    /// Retained as scaffolding, not user-selectable: deprecated `speech_model`
    /// param returns HTTP 400 on every request (confirmed 2026-07-09).
    case assemblyAIUniversal3   = "assemblyAIUniversal3"
    /// Retained as scaffolding, not user-selectable: unused (0 of 772
    /// dictations) and scored least-accurate in the bake-off.
    case deepgramNova3          = "deepgramNova3"
    /// Retained as scaffolding, not user-selectable. OpenAI API key is still
    /// used by cleanup and transforms (separate Keychain account).
    case openAIGPT4oTranscribe  = "openAIGPT4oTranscribe"
    /// Retained as scaffolding, not user-selectable: unused (0 of 772
    /// dictations) and the stored key is dead (401 at credential level).
    case groqWhisperLargeV3Turbo = "groqWhisperLargeV3Turbo"
    case xaiGrokSTT             = "xaiGrokSTT"
    case elevenLabsScribeV2Realtime = "elevenLabsScribeV2Realtime"
    case gemini35TranscribeLive = "gemini35TranscribeLive"
    case museVoiceTranscribeLive = "museVoiceTranscribeLive"

    var id: String { rawValue }

    /// First selectable cloud model — matches Settings picker default.
    static let `default`: CloudModel = .xaiGrokSTT

    /// Cloud models offered in the Settings picker. AssemblyAI, Deepgram,
    /// Groq, and OpenAI are excluded (see doc comments on each case above)
    /// but their service classes, `CloudProvider` cases, and
    /// `CloudTranscriberFactory` mapping stay compiled and working — this
    /// is a visibility change only (plan 013).
    static var selectable: [CloudModel] {
        [.xaiGrokSTT, .elevenLabsScribeV2Realtime, .gemini35TranscribeLive, .museVoiceTranscribeLive]
    }

    /// Sanitizes a (possibly stale) persisted selection: a model that's
    /// still `selectable` passes through unchanged; a retired model (e.g. a
    /// previously-chosen Deepgram/AssemblyAI/Groq/OpenAI selection) falls
    /// back to xAI so the app never presents or uses a hidden model.
    static func selectableOrFallback(_ model: CloudModel) -> CloudModel {
        selectable.contains(model) ? model : .xaiGrokSTT
    }

    var displayName: String {
        switch self {
        case .assemblyAIUniversal3:    return "AssemblyAI Universal-3"
        case .deepgramNova3:           return "Deepgram Nova-3"
        case .openAIGPT4oTranscribe:   return "OpenAI gpt-4o-transcribe"
        case .groqWhisperLargeV3Turbo: return "Groq whisper-large-v3-turbo"
        case .xaiGrokSTT:              return "xAI Grok Voice Transcribe 2.0"
        case .elevenLabsScribeV2Realtime: return "ElevenLabs Scribe v2 Realtime"
        case .gemini35TranscribeLive:  return "Gemini 3.5 Transcribe"
        case .museVoiceTranscribeLive: return "Meta Muse Voice Transcribe"
        }
    }
}
