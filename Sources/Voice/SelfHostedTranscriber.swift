import Foundation

// MARK: - Self-hosted server transcription

/// Batch transcription against a user-run Murmur server (see `server/README.md`),
/// which exposes an OpenAI-compatible `POST /v1/audio/transcriptions`.
/// Not wired into the engine selector yet: it needs a Settings entry and a
/// selector case, which depend on the Cohere engine PR landing first.
struct SelfHostedConfig: Equatable {
    var baseURL: URL
    var token: String

    /// Accepts "mini.local:8787", "http://host:8787/" and similar; defaults to http.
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

    func transcribe(audioURL: URL, language: String) async throws -> String {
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
            mimeType: payload.mimeType, fields: ["language": language.isEmpty ? "auto" : language])

        let (data, resp) = try await HTTPClient.session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw SelfHostedError(message: status == 401 ? "token rejected (HTTP 401)" : "HTTP \(status)")
        }
        return try JSONDecoder().decode(Response.self, from: data).text
    }
}
