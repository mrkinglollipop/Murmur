import Foundation

// MARK: - Self-hosted server transcription

/// Batch transcription against a user-run Murmur server (see `server/README.md`),
/// which exposes an OpenAI-compatible `POST /v1/audio/transcriptions`.
/// Wired in through `SelfHostedEngine` and `ASREngineSelector.selfHostedConfig`.
struct SelfHostedConfig: Equatable {
    var baseURL: URL
    var token: String

    /// Accepts "mini.local:8790", "http://host:8790/" and similar; defaults to http.
    static func parse(address: String, token: String) -> SelfHostedConfig? {
        var s = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let host = url.host, !host.isEmpty,
              url.scheme == "http" || url.scheme == "https" else { return nil }
        return SelfHostedConfig(baseURL: url, token: token.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

struct SelfHostedError: LocalizedError {
    let message: String
    var errorDescription: String? { "Murmur server: \(message)" }
}

final class SelfHostedTranscriptionService {
    private struct Response: Decodable { let text: String }
    let config: SelfHostedConfig

    init(config: SelfHostedConfig) { self.config = config }

    /// `GET /health`; used by the Settings "Test" button.
    func checkHealth() async throws {
        var req = URLRequest(url: config.baseURL.appendingPathComponent("health"))
        req.timeoutInterval = 8
        let (_, resp) = try await HTTPClient.session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw SelfHostedError(message: "server did not answer /health")
        }
    }

    func transcribe(audioURL: URL, language: String, transcriptMode: String = "clean") async throws -> String {
        let payload: (data: Data, fileName: String, mimeType: String)
        do { payload = try CloudAudioTranscoder.wavUploadPayload(from: audioURL) }
        catch { throw SelfHostedError(message: "audio transcode failed: \(error.localizedDescription)") }

        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: config.baseURL.appendingPathComponent("v1/audio/transcriptions"))
        req.httpMethod = "POST"
        if !config.token.isEmpty {
            req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = HTTPClient.multipartBody(
            boundary: boundary, fileData: payload.data, fileName: payload.fileName,
            mimeType: payload.mimeType, fields: ["language": language.isEmpty ? "auto" : language,
                     "transcript_mode": transcriptMode])

        let (data, resp) = try await HTTPClient.session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw SelfHostedError(message: status == 401 ? "token rejected (HTTP 401)" : "HTTP \(status)")
        }
        return try JSONDecoder().decode(Response.self, from: data).text
    }
}

// MARK: - Engine

/// ASR engine backed by the user's Murmur server. Used instead of the local
/// engine while server mode is on (cloud mode, when selected, still wins).
final class SelfHostedEngine: ASREngine {
    let id = "server:cohere"
    let displayName = "My Mac server"
    var language: String
    var removeFillers: Bool
    private let service: SelfHostedTranscriptionService

    init(config: SelfHostedConfig, language: String, removeFillers: Bool) {
        self.service = SelfHostedTranscriptionService(config: config)
        self.language = language
        self.removeFillers = removeFillers
    }

    func transcribe(audioURL: URL) async throws -> String {
        try await service.transcribe(
            audioURL: audioURL,
            language: CohereEngine.workerLanguage(for: language),
            transcriptMode: CohereEngine.transcriptMode(removeFillers: removeFillers))
    }
}

/// Reads the connection saved by onboarding / Settings:
/// defaults `voice.settings.useSelfHostedServer` and `voice.settings.selfHostedAddress`,
/// token in the Keychain under account `selfHostedServer`.
enum SelfHostedConnection {
    static let useKey = "voice.settings.useSelfHostedServer"
    static let addressKey = "voice.settings.selfHostedAddress"
    static let tokenAccount = "selfHostedServer"

    static func current(defaults: UserDefaults, readToken: (String) -> String?) -> SelfHostedConfig? {
        guard defaults.bool(forKey: useKey),
              let address = defaults.string(forKey: addressKey) else { return nil }
        return SelfHostedConfig.parse(address: address, token: readToken(tokenAccount) ?? "")
    }
}
