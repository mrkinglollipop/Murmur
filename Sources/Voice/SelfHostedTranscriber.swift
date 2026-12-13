import CryptoKit
import Foundation

// MARK: - Self-hosted server transcription

/// Batch transcription against a user-run Murmur server (see `server/README.md`),
/// which exposes an OpenAI-compatible `POST /v1/audio/transcriptions`.
/// Wired in through `SelfHostedEngine` and `ASREngineSelector.selfHostedConfig`.
struct SelfHostedConfig: Equatable {
    var baseURL: URL
    var token: String
    /// Paired with a Murmur app ("Share this Mac"). Stored apart from the
    /// token: if the pairing key is missing or unreadable, requests must fail
    /// closed instead of going out as a plain, unauthenticated Terminal-server
    /// request.
    var pairedWithApp = false

    /// Paired, but the key that encrypts every request isn't usable.
    var needsRepair: Bool { pairedWithApp && MacShareCrypto.parseToken(token) == nil }

    /// Accepts "mini.local:8790", "http://host:8790/" and similar; defaults to http.
    static func parse(address: String, token: String, pairedWithApp: Bool = false) -> SelfHostedConfig? {
        var s = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,   // never keep credentials in the stored address
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        // A pairing token is only ever written by pairing; treat it as paired
        // even if the separate flag was lost.
        let paired = pairedWithApp || MacShareCrypto.parseToken(token) != nil
        return SelfHostedConfig(baseURL: url, token: token, pairedWithApp: paired)
    }
}

struct SelfHostedError: LocalizedError {
    let message: String
    /// HTTP status when the server answered; nil when it couldn't be reached.
    var status: Int? = nil
    var unreachable = false
    /// Paired, but this Mac can't read its pairing key: nothing was sent.
    var needsRepair = false
    /// The server answered and turned this Mac down (HTTP 401): its pairing
    /// was removed, it was never paired with this server, or an Advanced
    /// token is wrong. Reachable, so "unreachable" would be the wrong word.
    var refused: Bool { status == 401 && !unreachable }
    /// This Mac has to pair (again) before the server will take its audio.
    var needsPairing: Bool { needsRepair || refused }
    var errorDescription: String? { "Murmur server: \(message)" }
}

extension SelfHostedError {
    static let repairNeeded = SelfHostedError(
        message: "this Mac can't read its pairing key, so nothing was sent. Open Settings → My Mac Server and press Pair again",
        status: 401, needsRepair: true)
}

final class SelfHostedTranscriptionService {
    private struct Response: Decodable { let text: String }
    let config: SelfHostedConfig
    private let session: URLSession

    init(config: SelfHostedConfig, session: URLSession = HTTPClient.session) {
        self.config = config
        self.session = session
    }

    /// Paired with a Murmur app ("Share this Mac"): requests are encrypted.
    /// Otherwise the token is a Terminal-server bearer token.
    private var sealed: (deviceID: String, key: SymmetricKey)? { MacShareCrypto.parseToken(config.token) }

    /// Sends one request and returns the status and (decrypted) body.
    private func send(path: String, body: Data, contentType: String?, timeout: TimeInterval) async throws -> (Int, Data) {
        var req = URLRequest(url: config.baseURL.appendingPathComponent(path))
        req.timeoutInterval = timeout
        let fullPath = "/" + path
        var time = ""
        // Fail closed: a paired connection never falls through to the plain
        // branch below, whatever happened to the key.
        if config.pairedWithApp && sealed == nil { throw SelfHostedError.repairNeeded }
        if let sealed {
            req.httpMethod = "POST"
            let signed = try MacShareCrypto.sealedRequest(method: "POST", path: fullPath, deviceID: sealed.deviceID,
                                                          key: sealed.key, body: body)
            for (name, value) in signed.headers { req.setValue(value, forHTTPHeaderField: name) }
            time = signed.headers[MacShareCrypto.headerTime] ?? ""
            req.httpBody = signed.body
        } else {
            req.httpMethod = body.isEmpty ? "GET" : "POST"
            if !body.isEmpty { req.httpBody = body }
            if !config.token.isEmpty {
                req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
            }
        }
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
            throw SelfHostedError(message: "can't reach the server Mac. Check it's on, awake and sharing", unreachable: true)
        }
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? -1
        let body = try Self.answerBody(status: status, contentType: http?.value(forHTTPHeaderField: "Content-Type"),
                                       data: data, key: sealed?.key, path: fullPath, time: time)
        return (status, body)
    }

    /// The usable body of a server answer. Paired with a Murmur app, every
    /// success must be sealed: a plain-text 200 could come from anyone on the
    /// network, and its "text" would be typed into the focused app. Plain
    /// errors (401 not paired, 413, a timeout) are accepted, but only their
    /// status is ever used.
    static func answerBody(status: Int, contentType: String?, data: Data, key: SymmetricKey?,
                           path: String, time: String) throws -> Data {
        guard let key else { return data }
        guard contentType == "application/octet-stream" else {
            if (200..<300).contains(status) {
                throw SelfHostedError(message: "the server's answer wasn't encrypted, so Murmur ignored it. Pair again", status: 401)
            }
            return data
        }
        do {
            return try MacShareCrypto.open(data, key: key, aad: MacShareCrypto.responseAAD(path: path, time: time))
        } catch {
            throw SelfHostedError(message: "the server's answer didn't decrypt. Pair again", status: 401)
        }
    }

    /// `/v1/check`: proves the pairing (or token) works. Returns the server's
    /// details, e.g. `model_ready`.
    @discardableResult
    func check() async throws -> [String: Any] {
        let (status, data) = try await send(path: "v1/check", body: Data(), contentType: nil, timeout: 8)
        switch status {
        case 200: return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        case 401: throw SelfHostedError(message: "this Mac isn't paired with it anymore", status: 401)
        default: throw SelfHostedError(message: "unexpected answer (HTTP \(status))", status: status)
        }
    }

    /// Used by the Settings and onboarding "Test" buttons.
    func checkConnection() async throws { try await check() }

    func transcribe(audioURL: URL, language: String, transcriptMode: String = "clean") async throws -> String {
        let payload: (data: Data, fileName: String, mimeType: String)
        do { payload = try CloudAudioTranscoder.wavUploadPayload(from: audioURL) }
        catch { throw SelfHostedError(message: "audio transcode failed: \(error.localizedDescription)") }

        let boundary = "Boundary-\(UUID().uuidString)"
        let body = HTTPClient.multipartBody(
            boundary: boundary, fileData: payload.data, fileName: payload.fileName,
            mimeType: payload.mimeType, fields: ["language": language.isEmpty ? "auto" : language,
                     "transcript_mode": transcriptMode])
        // The server sends nothing while it loads the model and decodes; the
        // session's 20 s idle timeout would cut a long dictation off.
        let (status, data) = try await send(
            path: "v1/audio/transcriptions", body: body,
            contentType: "multipart/form-data; boundary=\(boundary)", timeout: 110)
        guard (200..<300).contains(status) else {
            throw SelfHostedError(message: ServerProblem.dictationMessage(status: status), status: status)
        }
        return try JSONDecoder().decode(Response.self, from: data).text
    }
}

// MARK: - Engine

/// ASR engine backed by the user's Murmur server. Used instead of the local
/// engine while the engine route is My Mac server.
final class SelfHostedEngine: ASREngine {
    /// Becomes the local engine's id if a dictation fell back, so history is accurate.
    private(set) var id = "server:cohere"
    let displayName = "My Mac server"
    var language: String
    var removeFillers: Bool
    private let service: SelfHostedTranscriptionService
    /// Local engine to use when the server can't be reached (nil = no fallback).
    private let fallback: (() -> any ASREngine)?
    /// Where "the server turned this Mac down" is remembered (see
    /// `SelfHostedConnection.refusedKey`).
    private let defaults: UserDefaults

    init(config: SelfHostedConfig, language: String, removeFillers: Bool,
         fallback: (() -> any ASREngine)? = nil,
         session: URLSession = HTTPClient.session, defaults: UserDefaults = VoiceDefaults.shared) {
        self.service = SelfHostedTranscriptionService(config: config, session: session)
        self.language = language
        self.removeFillers = removeFillers
        self.fallback = fallback
        self.defaults = defaults
    }

    func transcribe(audioURL: URL) async throws -> String {
        let requestStarted = ProcessInfo.processInfo.systemUptime
        do {
            let text = try await service.transcribe(
                audioURL: audioURL,
                language: CohereEngine.workerLanguage(for: language),
                transcriptMode: CohereEngine.transcriptMode(removeFillers: removeFillers))
            SelfHostedConnection.clearRefused(defaults)
            NotificationCenter.default.post(name: .murmurServerAnswered, object: nil)
            return text
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
            // A server that turns this Mac down stays turned down: remember it
            // so Settings and the menu bar say so between dictations, instead
            // of the card going on saying "Dictating with <Mac>" while every
            // take quietly runs here (the 2026-12 MacBook Pro / mini 2 case).
            let needsPairing = (error as? SelfHostedError)?.needsPairing == true
            if needsPairing { SelfHostedConnection.noteRefused(defaults) }
            guard let fallback else { throw error }
            vlog("self-hosted server failed (\(error.localizedDescription)) — falling back to local model")
            // Carries when this request began so the HUD can tell which take it belongs to.
            NotificationCenter.default.post(
                name: .murmurServerFellBack, object: nil,
                userInfo: [Notification.fellBackRequestStartedKey: requestStarted,
                           Notification.fellBackNeedsRepairKey: needsPairing])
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
    /// True when this Mac must pair (again): nothing was sent, or the server
    /// turned it down.
    static let fellBackNeedsRepairKey = "needsRepair"
}

extension Notification.Name {
    /// Posted when a dictation used the local model because the server failed.
    static let murmurServerFellBack = Notification.Name("MurmurServerFellBack")
    /// Posted when a dictation was transcribed by the server (clears the
    /// menu-bar fallback line).
    static let murmurServerAnswered = Notification.Name("MurmurServerAnswered")
    /// Posted when `SelfHostedConnection.refusedKey` flips (object: the
    /// defaults it was written to). May arrive on any thread.
    static let murmurServerRefusalChanged = Notification.Name("MurmurServerRefusalChanged")
    /// Posted when the user edits the server settings (clears the menu line).
    static let murmurServerSettingsChanged = Notification.Name("MurmurServerSettingsChanged")
    /// Posted when the Local/Cloud switch or the server switch changes where
    /// dictation goes (refreshes the menu-bar engine line).
    static let murmurEngineRouteChanged = Notification.Name("MurmurEngineRouteChanged")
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
    /// Set when a pairing with a Murmur app is saved; cleared by Unpair and by
    /// saving an Advanced address + token.
    static let pairedKey = "voice.settings.selfHostedPaired"
    /// Set when the saved server turned this Mac down (HTTP 401) or the
    /// pairing key is unusable; cleared by the server's next answer and by
    /// pairing, Unpair or saving an Advanced address + token. Lets every
    /// status line say "needs pairing" between dictations and across launches.
    static let refusedKey = "voice.settings.selfHostedRefused"

    static func isRefused(_ defaults: UserDefaults) -> Bool { defaults.bool(forKey: refusedKey) }
    /// Both post `.murmurServerRefusalChanged` when the value actually
    /// changes, so the menu bar and an open server card follow at once.
    static func noteRefused(_ defaults: UserDefaults) { setRefused(true, defaults) }
    static func clearRefused(_ defaults: UserDefaults) { setRefused(false, defaults) }

    private static func setRefused(_ value: Bool, _ defaults: UserDefaults) {
        guard isRefused(defaults) != value else { return }
        if value { defaults.set(true, forKey: refusedKey) } else { defaults.removeObject(forKey: refusedKey) }
        NotificationCenter.default.post(name: .murmurServerRefusalChanged, object: defaults)
    }

    /// Paired with a Murmur app. Builds from before the flag existed only
    /// recorded the paired server's id, which means the same thing.
    static func isPaired(_ defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: pairedKey) || defaults.string(forKey: MacShare.pairedServerIDKey) != nil
    }

    /// The saved connection, or nil unless the engine route is My Mac server.
    /// When paired and the key can't be read, the config comes back with
    /// `needsRepair` set so dictation refuses to send (and falls back locally
    /// if allowed) and Check connection shows "Re-pair needed".
    static func current(defaults: UserDefaults, readToken: (String) throws -> String?) -> SelfHostedConfig? {
        guard EngineRouteStore.route(defaults) == .myMac else { return nil }
        return saved(defaults: defaults, readToken: readToken)
    }

    /// The saved server whatever the engine route, for status text ("Mac mini
    /// is paired, not in use"). Never use this to send audio: `current` is the
    /// route-checked read.
    static func saved(defaults: UserDefaults, readToken: (String) throws -> String?) -> SelfHostedConfig? {
        guard let address = defaults.string(forKey: addressKey) else { return nil }
        let paired = isPaired(defaults)
        var token: String
        do { token = try readToken(tokenAccount) ?? "" } catch {
            vlog("self-hosted: pairing key unreadable (\(error))")
            token = ""
        }
        // Paired: only a well-formed pairing token is ever used.
        if paired, MacShareCrypto.parseToken(token.trimmingCharacters(in: .whitespacesAndNewlines)) == nil { token = "" }
        return SelfHostedConfig.parse(address: address, token: token, pairedWithApp: paired)
    }
}
