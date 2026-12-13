import CryptoKit
import Foundation

// Pure pieces of "Share this Mac" (the in-app Murmur server) and of pairing
// with one. No sockets or UI here, so all of it is unit-tested.

enum MacShare {
    /// Bonjour service type. Must match `NSBonjourServices` in project.yml.
    static let serviceType = "_murmur._tcp"
    static let preferredPort: UInt16 = 8790
    static let maxUploadBytes = 50 * 1024 * 1024
    static let maxHeaderBytes = 16 * 1024
    static let maxUnauthenticatedBody = 4 * 1024
    /// Pairing codes are accepted for this long after "Pair a new Mac".
    static let pairingWindowSeconds: TimeInterval = 10 * 60
    /// Wrong codes allowed before the pairing window closes.
    static let maxPairingFailures = 5
    /// Encrypted, paired-only endpoints.
    static let protectedPaths: Set<String> = ["/v1/check", "/v1/audio/transcriptions"]

    // Server Mac settings.
    static let enabledKey = "voice.settings.shareThisMac"
    static let keepAwakeKey = "voice.settings.shareKeepAwake"
    static let serverIDKey = "voice.settings.shareServerID"
    static let devicesAccount = "macShareDevices"

    // Client Mac: which paired server the saved address belongs to.
    static let pairedServerIDKey = "voice.settings.pairedServerID"
    static let pairedServerNameKey = "voice.settings.pairedServerName"

    /// Stable id for this Mac's server, created on first use.
    static func serverID(_ defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: serverIDKey), !id.isEmpty { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: serverIDKey)
        return id
    }

    /// "mini.local" → "mini.local:8790" for typed names; explicit ports,
    /// URLs and bracketed IPv6 stay as typed.
    static func addressWithDefaultPort(_ entry: String) -> String {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("://") else { return trimmed }
        let host = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
        let colons = host.filter { $0 == ":" }.count
        if host.contains("]") || colons == 1 { return trimmed }
        if colons > 1 { return "[\(host)]:\(preferredPort)" }  // bare IPv6
        return "\(host):\(preferredPort)"
    }

    /// This Mac's id when it pairs with a server, so re-pairing replaces its old key.
    static let deviceIDKey = "voice.settings.pairingDeviceID"
    static func deviceID(_ defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: deviceIDKey), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: deviceIDKey)
        return id
    }

    /// Where to send dictation after Bonjour saw the paired server at
    /// `discovered`, or nil to keep `saved`. A Bonjour (.local) address follows
    /// the server entirely; a typed name or IP (Tailscale, VPN) keeps its host
    /// and only follows a port change.
    static func followedAddress(saved: String, discovered: DiscoveredServer) -> String? {
        guard let url = URL(string: saved), let host = url.host?.lowercased() else { return nil }
        let next: String
        if host.hasSuffix(".local") {
            next = discovered.address
        } else {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            parts.port = discovered.port
            guard let rebuilt = parts.string else { return nil }
            next = rebuilt
        }
        return next == saved ? nil : next
    }

    static func keepAwake(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: keepAwakeKey) as? Bool ?? true
    }
}

// MARK: - Minimal HTTP/1.1

struct MiniHTTPRequest: Equatable {
    var method: String
    var path: String
    /// Lower-cased names.
    var headers: [String: String]
    var body: Data

    var bearerToken: String? {
        guard let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") else { return nil }
        let token = auth.dropFirst(7).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }
}

enum MiniHTTPParse: Equatable {
    /// Need more bytes. `head` is set once the headers are complete, so the
    /// server can check the token before the body arrives.
    case incomplete(head: MiniHTTPRequest?)
    case done(MiniHTTPRequest)
    case tooLarge
    case bad
}

enum MiniHTTP {
    private static let separator = Data("\r\n\r\n".utf8)

    static func parse(_ buffer: Data, maxBody: Int = MacShare.maxUploadBytes) -> MiniHTTPParse {
        guard let end = buffer.range(of: separator) else {
            return buffer.count > MacShare.maxHeaderBytes ? .bad : .incomplete(head: nil)
        }
        guard end.lowerBound <= MacShare.maxHeaderBytes,
              let headText = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else { return .bad }
        var lines = headText.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return .bad }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .bad }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { return .bad }  // our client never chunks
        let length: Int
        if let raw = headers["content-length"] {
            guard let n = Int(raw), n >= 0 else { return .bad }
            length = n
        } else {
            length = 0
        }
        guard length <= maxBody else { return .tooLarge }
        var path = String(requestLine[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        var request = MiniHTTPRequest(method: String(requestLine[0]).uppercased(), path: path, headers: headers, body: Data())
        let bodyStart = end.upperBound
        let available = buffer.endIndex - bodyStart
        guard available >= length else { return .incomplete(head: request) }
        request.body = Data(buffer[bodyStart..<(bodyStart + length)])
        return .done(request)
    }

    static func response(status: Int, json: [String: Any]) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
        return rawResponse(status: status, contentType: "application/json", body: body)
    }

    static func rawResponse(status: Int, contentType: String, body: Data) -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 410: reason = "Gone"
        case 413: reason = "Payload Too Large"
        case 500: reason = "Internal Server Error"
        case 415: reason = "Unsupported Media Type"
        case 426: reason = "Upgrade Required"
        case 429: reason = "Too Many Requests"
        case 503: reason = "Service Unavailable"
        default: reason = "Error"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    /// Splits a `multipart/form-data` body into text fields and the `file` part.
    static func multipart(body: Data, contentType: String) -> (fields: [String: String], file: Data?)? {
        guard let range = contentType.range(of: "boundary=") else { return nil }
        var boundary = String(contentType[range.upperBound...])
        if let semi = boundary.firstIndex(of: ";") { boundary = String(boundary[..<semi]) }
        boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard !boundary.isEmpty else { return nil }
        let delimiter = Data("--\(boundary)".utf8)
        var fields: [String: String] = [:]
        var file: Data?
        var cursor = body.startIndex
        guard let first = body.range(of: delimiter, in: cursor..<body.endIndex) else { return nil }
        cursor = first.upperBound
        while cursor < body.endIndex {
            // "--" after a delimiter ends the body.
            if body[cursor...].starts(with: Data("--".utf8)) { break }
            guard let headEnd = body.range(of: separator, in: cursor..<body.endIndex),
                  let next = body.range(of: Data("\r\n".utf8) + delimiter, in: headEnd.upperBound..<body.endIndex)
            else { return nil }
            let head = String(data: body[cursor..<headEnd.lowerBound], encoding: .utf8) ?? ""
            let content = Data(body[headEnd.upperBound..<next.lowerBound])
            if let name = partName(head) {
                if name == "file" { file = content } else { fields[name] = String(data: content, encoding: .utf8) }
            }
            cursor = next.upperBound
        }
        return (fields, file)
    }

    private static func partName(_ head: String) -> String? {
        guard let range = head.range(of: "name=\"") else { return nil }
        let rest = head[range.upperBound...]
        guard let close = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<close])
    }
}

// MARK: - Pairing

/// The 6-digit code window the server opens with "Pair a new Mac".
///
/// The code never crosses the network (pairing v2 binds it into the key with
/// SPAKE2), so the server can't see a wrong code, only an attempt that
/// didn't finish. Every attempt counts, and each window allows
/// `MacShare.maxPairingFailures` of them: a Mac pretending to be the other
/// one gets that many guesses at a 6-digit code, not more.
struct PairingWindow: Equatable {
    enum Attempt: Equatable { case allowed(remaining: Int), closed }

    let code: String
    let expiresAt: Date
    private(set) var attempts = 0
    private(set) var isOpen = true

    init(code: String = PairingWindow.randomCode(), now: Date = Date()) {
        self.code = code
        self.expiresAt = now.addingTimeInterval(MacShare.pairingWindowSeconds)
    }

    static func randomCode() -> String {
        var generator = SystemRandomNumberGenerator()
        return String(format: "%06d", Int.random(in: 0..<1_000_000, using: &generator))
    }

    /// Accepts "482 913", "482-913" or "482913".
    static func normalize(_ entered: String) -> String { entered.filter(\.isNumber) }

    func isActive(now: Date = Date()) -> Bool { isOpen && now < expiresAt }

    /// Uses up one attempt. `remaining` is how many are left after this one.
    mutating func startAttempt(now: Date = Date()) -> Attempt {
        guard isActive(now: now), attempts < MacShare.maxPairingFailures else {
            isOpen = false
            return .closed
        }
        attempts += 1
        return .allowed(remaining: MacShare.maxPairingFailures - attempts)
    }

    /// Each window pairs one Mac.
    mutating func close() { isOpen = false }
}

func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) { diff |= x ^ y }
    return diff == 0
}

/// A Mac allowed to use this one, with the 256-bit key both sides derived
/// at pairing. Stored only in the Keychain.
struct PairedDevice: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    /// Base64 AES-256 key shared with that Mac.
    var key: String
    var pairedAt: Date
    var lastSeen: Date?

    var symmetricKey: SymmetricKey? {
        guard let data = Data(base64Encoded: key), data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }

    /// A client-sent id is used only if it's a UUID.
    static func validID(_ raw: String?) -> String? {
        guard let raw, let uuid = UUID(uuidString: raw) else { return nil }
        return uuid.uuidString
    }
}

enum PairedDeviceList {
    static func decode(_ json: String?) -> [PairedDevice] {
        guard let data = json?.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([PairedDevice].self, from: data)) ?? []
    }

    /// Nil for a damaged list, so it isn't mistaken for "no Macs paired"
    /// and overwritten. A missing list (nil input) is empty.
    static func decodeStrict(_ json: String?) -> [PairedDevice]? {
        guard let json else { return [] }
        guard let data = json.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([PairedDevice].self, from: data)
    }

    static func encode(_ devices: [PairedDevice]) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return String(data: (try? encoder.encode(devices)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
    }

    /// Adds `device`, dropping any earlier entry (and so its key) for the same Mac.
    static func replacing(_ device: PairedDevice, in devices: [PairedDevice]) -> [PairedDevice] {
        devices.filter { $0.id != device.id } + [device]
    }

    static func find(_ id: String?, in devices: [PairedDevice]) -> PairedDevice? {
        guard let id else { return nil }
        return devices.first { $0.id == id }
    }
}

// MARK: - Encryption

/// Everything after pairing is encrypted, so nothing useful crosses the
/// network in the clear, even on shared Wi-Fi.
///
/// Pairing (v2, `MacSharePAKE.swift`): SPAKE2 with the 6-digit code, then
/// key confirmation over the whole exchange, gives an AES-256 key unique to
/// that Mac and server. The code itself never crosses the network.
/// Requests: the body is sealed with AES-GCM; the method, path, time and
/// device id are authenticated as associated data, and the server refuses
/// times more than 5 minutes off. Responses are sealed the same way.
enum MacShareCrypto {
    static let headerDevice = "x-murmur-device"
    static let headerTime = "x-murmur-time"
    static let maxClockSkew: TimeInterval = 300
    static let tokenPrefix = "mm1:"

    static let headerNonce = "x-murmur-nonce"
    static let headerAuth = "x-murmur-auth"

    static func requestAAD(method: String, path: String, time: String, deviceID: String, nonce: String) -> Data {
        Data("req|\(method.uppercased())|\(path)|\(time)|\(deviceID)|\(nonce)".utf8)
    }

    /// HMAC over the request line, headers and body length, sent as a
    /// header so the server can refuse a forged request (or a genuine one
    /// whose Content-Length was raised in transit) before reading its body.
    /// Uses a key derived from (not equal to) the AES key.
    static func authTag(_ aad: Data, bodyLength: Int, key: SymmetricKey) -> String {
        let authKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("murmur-auth-key".utf8), using: key)))
        return Data(HMAC<SHA256>.authenticationCode(for: aad + Data("|len=\(bodyLength)".utf8), using: authKey)).base64EncodedString()
    }

    /// AES-GCM combined output adds a 12-byte nonce and a 16-byte tag.
    static let sealOverhead = 28

    /// Headers for one request, and the associated data its body is sealed
    /// with. `bodyLength` is the length of the sealed body that will be sent.
    static func requestHeaders(method: String, path: String, deviceID: String, key: SymmetricKey,
                               bodyLength: Int, now: Date = Date()) -> (headers: [String: String], aad: Data) {
        let time = String(Int(now.timeIntervalSince1970))
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes)
        let nonce = Data(nonceBytes).base64EncodedString()
        let aad = requestAAD(method: method, path: path, time: time, deviceID: deviceID, nonce: nonce)
        let tag = authTag(aad, bodyLength: bodyLength, key: key)
        return ([headerDevice: deviceID, headerTime: time, headerNonce: nonce, headerAuth: tag], aad)
    }

    /// Signed headers plus the sealed body for one request.
    static func sealedRequest(method: String, path: String, deviceID: String, key: SymmetricKey,
                              body: Data, now: Date = Date()) throws -> (headers: [String: String], body: Data) {
        let signed = requestHeaders(method: method, path: path, deviceID: deviceID, key: key,
                                    bodyLength: body.count + sealOverhead, now: now)
        let sealed = try seal(body, key: key, aad: signed.aad)
        guard sealed.count == body.count + sealOverhead else { throw CryptoKitError.incorrectParameterSize }
        return (signed.headers, sealed)
    }

    /// The associated data for a request whose headers carry a valid tag
    /// (covering its Content-Length) and a fresh time, else nil. Header
    /// names are lower-case (MiniHTTP).
    static func verifiedAAD(headers: [String: String], method: String, path: String, deviceID: String,
                            key: SymmetricKey, now: Date = Date()) -> Data? {
        guard let time = headers[headerTime], timeIsFresh(time, now: now),
              let nonce = headers[headerNonce], !nonce.isEmpty, nonce.count <= 64,
              let tag = headers[headerAuth],
              let length = Int(headers["content-length"] ?? "0"), length >= 0 else { return nil }
        let aad = requestAAD(method: method, path: path, time: time, deviceID: deviceID, nonce: nonce)
        return constantTimeEqual(Data(authTag(aad, bodyLength: length, key: key).utf8), Data(tag.utf8)) ? aad : nil
    }

    static func responseAAD(path: String, time: String) -> Data {
        Data("resp|\(path)|\(time)".utf8)
    }

    static func seal(_ data: Data, key: SymmetricKey, aad: Data) throws -> Data {
        guard let combined = try AES.GCM.seal(data, using: key, authenticating: aad).combined else {
            throw CryptoKitError.incorrectParameterSize
        }
        return combined
    }

    static func open(_ data: Data, key: SymmetricKey, aad: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: aad)
    }

    static func timeIsFresh(_ raw: String?, now: Date = Date()) -> Bool {
        guard let raw, let seconds = TimeInterval(raw) else { return false }
        return abs(now.timeIntervalSince1970 - seconds) <= maxClockSkew
    }

    /// The client keeps "mm1:<device id>:<base64 key>" in the existing
    /// Keychain token slot; a token without the prefix is a Terminal-server
    /// bearer token.
    static func token(deviceID: String, key: SymmetricKey) -> String {
        tokenPrefix + deviceID + ":" + key.withUnsafeBytes { Data($0) }.base64EncodedString()
    }

    static func parseToken(_ token: String) -> (deviceID: String, key: SymmetricKey)? {
        guard token.hasPrefix(tokenPrefix) else { return nil }
        let parts = token.dropFirst(tokenPrefix.count).split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, UUID(uuidString: parts[0]) != nil,
              let data = Data(base64Encoded: parts[1]), data.count == 32 else { return nil }
        return (parts[0], SymmetricKey(data: data))
    }
}

// MARK: - Discovery

/// A Murmur server seen over Bonjour.
struct DiscoveredServer: Equatable, Identifiable {
    var id: String
    var name: String
    var host: String
    var port: Int
    var model: String
    /// Pairing protocol the server speaks (TXT "v"); 1 before v2 existed.
    var pairingVersion: Int = 1

    var address: String { "http://\(host):\(port)" }

    /// True when this Murmur can pair with it.
    var canPair: Bool { pairingVersion >= PairingV2.version }

    /// TXT keys: id, name, host, port, model, v.
    static func from(txt: [String: String], serviceName: String) -> DiscoveredServer? {
        guard let id = txt["id"], !id.isEmpty, let host = txt["host"], !host.isEmpty,
              let portText = txt["port"], let port = Int(portText), (1...65535).contains(port) else { return nil }
        let name = (txt["name"]?.isEmpty == false ? txt["name"]! : serviceName)
        return DiscoveredServer(id: id, name: name, host: host, port: port, model: txt["model"] ?? "",
                                pairingVersion: Int(txt["v"] ?? "") ?? 1)
    }
}

// MARK: - Plain-language problems

/// One failed step of "Check connection" and what fixes it.
struct ServerProblem: Equatable {
    enum Fix: Equatable { case pairAgain, findAgain, openLocalNetworkSettings, useThisMac, none }
    var title: String
    var detail: String
    var fixes: [Fix]

    static func unreachable(_ name: String) -> ServerProblem {
        ServerProblem(
            title: "Can't reach \(name).",
            detail: "Make sure it is on and awake, on the same network as this Mac (or on Tailscale), and that Murmur there has Share this Mac turned on. If macOS asked about Local Network access, allow it.",
            fixes: [.findAgain, .openLocalNetworkSettings, .useThisMac])
    }

    static func notPaired(_ name: String) -> ServerProblem {
        ServerProblem(
            title: "This Mac's pairing was removed on \(name).",
            detail: "Someone pressed Remove there, or its sharing was reset. Pair again with the code shown on it.",
            fixes: [.pairAgain])
    }

    /// Not paired (an Advanced or older saved token) and the server turned
    /// it down. Most often the address now belongs to a Mac running Murmur's
    /// Share this Mac, which only takes paired Macs.
    static func notAccepted(_ name: String) -> ServerProblem {
        ServerProblem(
            title: "\(name) didn't accept this Mac.",
            detail: "This Mac has a saved token but isn't paired. If \(name) runs Murmur, press Pair a new Mac there, then press Pair again here and enter the code. If it runs the Terminal server, check the token under Advanced. Until then, dictation uses this Mac if that's turned on.",
            fixes: [.pairAgain, .useThisMac])
    }

    /// Paired, but this Mac can't read the key that encrypts its dictation.
    static func repairNeeded(_ name: String) -> ServerProblem {
        ServerProblem(
            title: "Re-pair needed: this Mac can't read its pairing key for \(name).",
            detail: "Murmur keeps that key in your Keychain and won't send audio without it. On \(name), press Pair a new Mac, then press Pair again here and enter the code. Until then, dictation uses this Mac if that's turned on.",
            fixes: [.pairAgain, .useThisMac])
    }

    static func modelMissing(_ name: String) -> ServerProblem {
        ServerProblem(
            title: "\(name) has no Cohere model downloaded.",
            detail: "On that Mac, open Murmur → Settings → Local Model and download Cohere Transcribe 2. Sharing starts using it as soon as it finishes.",
            fixes: [.useThisMac])
    }

    static func failed(_ name: String, status: Int) -> ServerProblem {
        ServerProblem(
            title: "\(name) answered but couldn't transcribe (error \(status)).",
            detail: "On that Mac, open Murmur → Settings → My Mac Server and press Restart sharing. If it keeps happening, restart that Mac.",
            fixes: [.useThisMac])
    }

    /// Plain-language reason for an HTTP status during dictation.
    static func dictationMessage(status: Int) -> String {
        switch status {
        case 401: return "this Mac isn't paired with it anymore. Open Settings → My Mac Server and pair again"
        case 410, 403: return "pairing was refused. Get a new code on the server Mac and try again"
        case 413: return "the recording was too long to send"
        case 503: return "the server Mac has no Cohere model downloaded yet"
        case 429: return "the server Mac is busy with another dictation. Try again in a moment"
        case 504: return "the server Mac took too long to transcribe"
        default: return "the server Mac had a problem (HTTP \(status)). Try Check connection in Settings → My Mac Server"
        }
    }
}

// MARK: - Test audio

enum SilentWAV {
    /// 16 kHz mono 16-bit PCM silence, for the end-to-end check.
    static func data(seconds: Double = 0.5) -> Data {
        let rate: UInt32 = 16_000
        let samples = UInt32(Double(rate) * seconds)
        let dataBytes = samples * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(Data("RIFF".utf8)); u32(36 + dataBytes); d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(Data("data".utf8)); u32(dataBytes)
        d.append(Data(count: Int(dataBytes)))
        return d
    }
}
