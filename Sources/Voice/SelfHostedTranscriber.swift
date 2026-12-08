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
              url.user == nil, url.password == nil,   // never keep credentials in the stored address
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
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

    /// `GET /v1/check` (needs the token); used by the Settings and onboarding "Test" buttons.
    func checkConnection() async throws {
        var req = URLRequest(url: config.baseURL.appendingPathComponent("v1/check"))
        req.timeoutInterval = 8
        if !config.token.isEmpty {
            req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        }
        let status: Int
        do {
            let (_, resp) = try await HTTPClient.session.data(for: req)
            status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        } catch {
            throw SelfHostedError(message: "can't reach the server Mac. Check it's on, awake and sharing")
        }
        switch status {
        case 200: return
        case 401: throw SelfHostedError(message: "this Mac isn't paired with it (token rejected)")
        default: throw SelfHostedError(message: "unexpected answer (HTTP \(status))")
        }
    }

    func transcribe(audioURL: URL, language: String, transcriptMode: String = "clean") async throws -> String {
        let payload: (data: Data, fileName: String, mimeType: String)
        do { payload = try CloudAudioTranscoder.wavUploadPayload(from: audioURL) }
        catch { throw SelfHostedError(message: "audio transcode failed: \(error.localizedDescription)") }

        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: config.baseURL.appendingPathComponent("v1/audio/transcriptions"))
        req.httpMethod = "POST"
        // The server sends nothing while it loads the model and decodes; the
        // session's 20 s idle timeout would cut a long dictation off.
        req.timeoutInterval = 110
        if !config.token.isEmpty {
            req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = HTTPClient.multipartBody(
            boundary: boundary, fileData: payload.data, fileName: payload.fileName,
            mimeType: payload.mimeType, fields: ["language": language.isEmpty ? "auto" : language,
                     "transcript_mode": transcriptMode])

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await HTTPClient.session.data(for: req)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
            throw SelfHostedError(message: "can't reach the server Mac. Check it's on, awake and sharing")
        }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw SelfHostedError(message: ServerProblem.dictationMessage(status: status))
        }
        return try JSONDecoder().decode(Response.self, from: data).text
    }
}

// MARK: - Engine

/// ASR engine backed by the user's Murmur server. Used instead of the local
/// engine while server mode is on (cloud mode, when selected, still wins).
final class SelfHostedEngine: ASREngine {
    /// Becomes the local engine's id if a dictation fell back, so history is accurate.
    private(set) var id = "server:cohere"
    let displayName = "My Mac server"
    var language: String
    var removeFillers: Bool
    private let service: SelfHostedTranscriptionService
    /// Local engine to use when the server can't be reached (nil = no fallback).
    private let fallback: (() -> any ASREngine)?

    init(config: SelfHostedConfig, language: String, removeFillers: Bool,
         fallback: (() -> any ASREngine)? = nil) {
        self.service = SelfHostedTranscriptionService(config: config)
        self.language = language
        self.removeFillers = removeFillers
        self.fallback = fallback
    }

    func transcribe(audioURL: URL) async throws -> String {
        let requestStarted = ProcessInfo.processInfo.systemUptime
        do {
            let text = try await service.transcribe(
                audioURL: audioURL,
                language: CohereEngine.workerLanguage(for: language),
                transcriptMode: CohereEngine.transcriptMode(removeFillers: removeFillers))
            NotificationCenter.default.post(name: .murmurServerAnswered, object: nil)
            return text
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
            guard let fallback else { throw error }
            vlog("self-hosted server failed (\(error.localizedDescription)) — falling back to local model")
            // Carries when this request began so the HUD can tell which take it belongs to.
            NotificationCenter.default.post(
                name: .murmurServerFellBack, object: nil,
                userInfo: [Notification.fellBackRequestStartedKey: requestStarted])
            do {
                let local = fallback()
                let text = try await local.transcribe(audioURL: audioURL)
                id = local.id
                return text
            }
            catch { throw SelfHostedError(message: "server unreachable and the local model is not available (\(error.localizedDescription))") }
        }
    }
}

/// Reads the connection saved by onboarding / Settings:
/// defaults `voice.settings.useSelfHostedServer` and `voice.settings.selfHostedAddress`,
/// token in the Keychain under account `selfHostedServer`.
extension Notification {
    /// `systemUptime` at which the failed server request began.
    static let fellBackRequestStartedKey = "requestStarted"
}

extension Notification.Name {
    /// Posted when a dictation used the local model because the server failed.
    static let murmurServerFellBack = Notification.Name("MurmurServerFellBack")
    /// Posted when a dictation was transcribed by the server (clears the
    /// menu-bar fallback line).
    static let murmurServerAnswered = Notification.Name("MurmurServerAnswered")
    /// Posted when the user edits the server settings (clears the menu line).
    static let murmurServerSettingsChanged = Notification.Name("MurmurServerSettingsChanged")
}

enum SelfHostedConnection {
    static let fallbackKey = "voice.settings.selfHostedFallbackLocal"
    /// On unless the user turned it off.
    static func fallbackEnabled(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: fallbackKey) as? Bool ?? true
    }
    static let useKey = "voice.settings.useSelfHostedServer"
    static let addressKey = "voice.settings.selfHostedAddress"
    static let tokenAccount = "selfHostedServer"

    static func current(defaults: UserDefaults, readToken: (String) -> String?) -> SelfHostedConfig? {
        guard defaults.bool(forKey: useKey),
              let address = defaults.string(forKey: addressKey) else { return nil }
        return SelfHostedConfig.parse(address: address, token: readToken(tokenAccount) ?? "")
    }
}
