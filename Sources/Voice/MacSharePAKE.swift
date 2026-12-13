import CCryptoBoringSSL
import CryptoKit
import Foundation

// Pairing protocol v2: the 6-digit code is bound into the key with SPAKE2,
// a password-authenticated key exchange (PAKE). Neither Mac ever sends the
// code. Someone who answers in place of the real Mac (a spoofed Bonjour
// advert, ARP spoofing) gets exactly one guess per attempt, and the server
// allows `MacShare.maxPairingFailures` attempts per code, so a 6-digit code
// holds. A passive listener learns nothing.
//
// SPAKE2 itself is BoringSSL's implementation (curve25519.h), taken from
// swift-crypto's vendored copy. It is the same primitive Android uses for
// "adb pair" with a 6-digit code. Murmur adds only the standard key
// confirmation around it (RFC 9382 §4): both sides MAC the full transcript
// with keys derived from the SPAKE2 output, and neither side keeps a key
// until the other has proved it holds the same one.

/// One side of one SPAKE2 run. Single use.
final class SPAKE2Exchange {
    enum Role { case client, server }
    enum Failure: Error { case setup, peerMessage }

    /// The message to send to the other Mac (32 bytes).
    let message: Data
    private var ctx: OpaquePointer?

    init(role: Role, code: String) throws {
        // Fixed role names, bound into the hash so a message can't be
        // reflected back at its sender.
        let me = Data(role == .client ? Self.clientName.utf8 : Self.serverName.utf8)
        let them = Data(role == .client ? Self.serverName.utf8 : Self.clientName.utf8)
        let created: OpaquePointer? = me.withUnsafeBytes { mine in
            them.withUnsafeBytes { theirs in
                CCryptoBoringSSL_SPAKE2_CTX_new(
                    role == .client ? spake2_role_alice : spake2_role_bob,
                    mine.bindMemory(to: UInt8.self).baseAddress, mine.count,
                    theirs.bindMemory(to: UInt8.self).baseAddress, theirs.count)
            }
        }
        guard let created else { throw Failure.setup }
        ctx = created
        let password = Data(PairingWindow.normalize(code).utf8)
        let capacity = Int(SPAKE2_MAX_MSG_SIZE)
        var out = [UInt8](repeating: 0, count: capacity)
        var outLength = 0
        let ok = password.withUnsafeBytes { pw in
            CCryptoBoringSSL_SPAKE2_generate_msg(created, &out, &outLength, capacity,
                                                 pw.bindMemory(to: UInt8.self).baseAddress, pw.count)
        }
        guard ok == 1, outLength == Int(SPAKE2_MAX_MSG_SIZE) else {
            CCryptoBoringSSL_SPAKE2_CTX_free(created)
            ctx = nil
            throw Failure.setup
        }
        message = Data(out[0..<outLength])
    }

    deinit {
        if let ctx { CCryptoBoringSSL_SPAKE2_CTX_free(ctx) }
    }

    /// The shared secret (64 bytes). Both sides get the same one only if
    /// they used the same code; a wrong code gives an unrelated secret.
    func finish(peerMessage: Data) throws -> SymmetricKey {
        guard let ctx else { throw Failure.setup }
        defer { CCryptoBoringSSL_SPAKE2_CTX_free(ctx); self.ctx = nil }
        guard peerMessage.count == Int(SPAKE2_MAX_MSG_SIZE) else { throw Failure.peerMessage }
        let capacity = Int(SPAKE2_MAX_KEY_SIZE)
        var key = [UInt8](repeating: 0, count: capacity)
        var keyLength = 0
        let ok = peerMessage.withUnsafeBytes { theirs in
            CCryptoBoringSSL_SPAKE2_process_msg(ctx, &key, &keyLength, capacity,
                                                theirs.bindMemory(to: UInt8.self).baseAddress, theirs.count)
        }
        defer { key.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        guard ok == 1, keyLength == Int(SPAKE2_MAX_KEY_SIZE) else { throw Failure.peerMessage }
        return SymmetricKey(data: Data(key[0..<keyLength]))
    }

    static let clientName = "murmur-pair-v2 client"
    static let serverName = "murmur-pair-v2 server"
}

/// Everything about pairing v2 that isn't SPAKE2 itself. Pure, so tested.
enum PairingV2 {
    static let version = 2
    static let startPath = "/v2/pair/start"
    static let finishPath = "/v2/pair/finish"
    /// The v1 endpoint, which sent the code in the clear. Refused now.
    static let legacyPath = "/v1/pair"

    /// Who and what this run is about. Every field both Macs can see goes
    /// in, so a changed id, name or message makes the confirmations differ.
    struct Transcript: Equatable {
        var deviceID: String
        var deviceName: String
        var serverID: String
        var serverName: String
        var clientMessage: Data
        var serverMessage: Data

        var encoded: Data {
            var out = Data("murmur-pair-v2".utf8)
            for field in [Data(deviceID.utf8), Data(deviceName.utf8), Data(serverID.utf8), Data(serverName.utf8),
                          clientMessage, serverMessage] {
                var length = UInt32(field.count).bigEndian
                out.append(Data(bytes: &length, count: 4))
                out.append(field)
            }
            return out
        }
    }

    /// The keys one run yields. `pairingKey` is what both Macs keep; the
    /// confirmation keys are used once and only to prove agreement.
    struct Keys {
        let serverConfirm: String
        let clientConfirm: String
        let pairingKey: SymmetricKey

        init(secret: SymmetricKey, transcript: Transcript) {
            let encoded = transcript.encoded
            let digest = Data(SHA256.hash(data: encoded))
            func derive(_ label: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data("murmur-pair-v2".utf8),
                                       info: Data(label.utf8) + digest, outputByteCount: 32)
            }
            func mac(_ key: SymmetricKey) -> String {
                Data(HMAC<SHA256>.authenticationCode(for: encoded, using: key)).base64EncodedString()
            }
            serverConfirm = mac(derive("server confirm"))
            clientConfirm = mac(derive("client confirm"))
            pairingKey = derive("pairing key")
        }
    }

    /// Both sides put the same, length-capped name in the transcript.
    static func deviceName(_ raw: String?) -> String {
        // Trim again after the cut so the result is stable when applied
        // twice: the client sends deviceName(...) and the server runs it
        // again, and both must hash the same name into the transcript.
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return String((trimmed.isEmpty ? "Mac" : trimmed).prefix(60))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func matches(_ given: String?, _ expected: String) -> Bool {
        guard let given else { return false }
        return constantTimeEqual(Data(given.utf8), Data(expected.utf8))
    }
}
