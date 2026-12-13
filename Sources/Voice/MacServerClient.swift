import CryptoKit
import Foundation
import Network

// The dictating Mac's side of "Use another Mac": finding servers, pairing,
// and "Check connection".

/// Lists Macs sharing Murmur on the local network (Bonjour).
@MainActor
final class MurmurServerBrowser: ObservableObject {
    @Published private(set) var servers: [DiscoveredServer] = []
    @Published private(set) var isSearching = false
    @Published private(set) var problem: String?

    private var browser: NWBrowser?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = VoiceDefaults.shared) { self.defaults = defaults }

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: MacShare.serviceType, domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.update(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.isSearching = true; self?.problem = nil
                case .waiting(let error), .failed(let error):
                    self?.isSearching = false
                    self?.problem = MurmurServerBrowser.describe(error)
                default: break
                }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isSearching = false
    }

    func restart() { stop(); start() }

    private func update(_ results: Set<NWBrowser.Result>) {
        let ownID = defaults.string(forKey: MacShare.serverIDKey)
        var found: [DiscoveredServer] = []
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint,
                  case .bonjour(let record) = result.metadata else { continue }
            guard let server = DiscoveredServer.from(txt: record.dictionary, serviceName: name), server.id != ownID else { continue }
            found.append(server)
        }
        servers = found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        followMovedServer()
    }

    /// The paired server changed port or host: update the saved address so
    /// dictation keeps working without re-pairing.
    private func followMovedServer() {
        guard let pairedID = defaults.string(forKey: MacShare.pairedServerIDKey),
              let server = servers.first(where: { $0.id == pairedID }),
              let saved = defaults.string(forKey: SelfHostedConnection.addressKey),
              let next = MacShare.followedAddress(saved: saved, discovered: server) else { return }
        defaults.set(next, forKey: SelfHostedConnection.addressKey)
        defaults.set(server.name, forKey: MacShare.pairedServerNameKey)
        NotificationCenter.default.post(name: .murmurServerAddressFollowed, object: nil)
    }

    nonisolated static func describe(_ error: NWError) -> String {
        if case .dns(let code) = error, code == -65570 /* kDNSServiceErr_PolicyDenied */ {
            return "macOS is blocking Local Network access for Murmur. Allow it in System Settings → Privacy & Security → Local Network."
        }
        return "Can't search the network right now (\(error.localizedDescription))."
    }
}

extension Notification.Name {
    /// The paired server moved and the saved address was updated.
    static let murmurServerAddressFollowed = Notification.Name("MurmurServerAddressFollowed")
}

// MARK: - Pairing

struct PairingResult: Equatable {
    /// "mm1:…" token holding this Mac's id and the derived key.
    var token: String
    var serverID: String
    var name: String
}

enum MacServerPairing {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The server's half of pairing v2: its SPAKE2 message and its proof
    /// that it derived the key.
    struct Answer: Decodable {
        var version: Int
        var serverID: String
        var name: String
        var message: String
        var confirm: String
        var remaining: Int?
        enum CodingKeys: String, CodingKey {
            case version, name, message, confirm, remaining
            case serverID = "server_id"
        }
    }

    static func deviceName() -> String {
        Host.current().localizedName ?? "Mac"
    }

    static let notSecure = Failure(message:
        "Pairing didn't complete securely. Press Pair a new Mac on the server and try again.")
    static let olderServer = Failure(message:
        "That Mac runs an older Murmur that can't pair securely. On it, choose Check for Updates in its Murmur menu-bar menu, then try again. (If it's the Terminal server, use Advanced: address and token.)")

    /// Pairs with a v2 server. The code never leaves this Mac: it goes into
    /// SPAKE2, and each side proves it got the same key before either keeps it.
    static func pair(baseURL: URL, code: String, session: URLSession = HTTPClient.session) async throws -> PairingResult {
        let deviceID = MacShare.deviceID(VoiceDefaults.shared)
        let deviceName = PairingV2.deviceName(deviceName())
        let ours: SPAKE2Exchange
        do { ours = try SPAKE2Exchange(role: .client, code: code) } catch { throw notSecure }

        let (startStatus, startData) = try await post(baseURL, PairingV2.startPath, [
            "version": PairingV2.version, "device": deviceName, "device_id": deviceID,
            "message": ours.message.base64EncodedString(),
        ], session: session)
        let answer = try interpret(status: startStatus, data: startData)
        let finished = try confirm(answer, exchange: ours, deviceID: deviceID, deviceName: deviceName)

        let (finishStatus, finishData) = try await post(baseURL, PairingV2.finishPath, [
            "device_id": deviceID, "confirm": finished.clientConfirm,
        ], session: session)
        try interpretFinish(status: finishStatus, data: finishData)
        return finished.result
    }

    private static func post(_ baseURL: URL, _ path: String, _ json: [String: Any],
                             session: URLSession) async throws -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(String(path.dropFirst())))
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        do {
            let (data, response) = try await session.data(for: req)
            return ((response as? HTTPURLResponse)?.statusCode ?? -1, data)
        } catch {
            throw Failure(message: "Can't reach that Mac. Check it's on, awake and has Share this Mac turned on.")
        }
    }

    /// Finishes SPAKE2 and checks the server's proof. A proof that doesn't
    /// match means the code was wrong, or something other than that Mac
    /// answered: either way nothing is kept and nothing more is sent.
    static func confirm(_ answer: Answer, exchange: SPAKE2Exchange, deviceID: String,
                        deviceName: String) throws -> (result: PairingResult, clientConfirm: String) {
        guard answer.version == PairingV2.version else { throw olderServer }
        guard let serverMessage = Data(base64Encoded: answer.message),
              let secret = try? exchange.finish(peerMessage: serverMessage) else { throw notSecure }
        let transcript = PairingV2.Transcript(deviceID: deviceID, deviceName: deviceName, serverID: answer.serverID,
                                              serverName: answer.name, clientMessage: exchange.message,
                                              serverMessage: serverMessage)
        let keys = PairingV2.Keys(secret: secret, transcript: transcript)
        guard PairingV2.matches(answer.confirm, keys.serverConfirm) else {
            throw wrongCode(remaining: answer.remaining)
        }
        return (PairingResult(token: MacShareCrypto.token(deviceID: deviceID, key: keys.pairingKey),
                              serverID: answer.serverID, name: answer.name), keys.clientConfirm)
    }

    static func wrongCode(remaining: Int?) -> Failure {
        if remaining == 0 {
            return Failure(message: "That code isn't right, and that was the last try. On the other Mac, press Pair a new Mac to get a new code.")
        }
        let tries = remaining.map { " \($0) \($0 == 1 ? "try" : "tries") left." } ?? ""
        return Failure(message: "That code isn't right.\(tries)")
    }

    /// The answer to step 1.
    static func interpret(status: Int, data: Data) throws -> Answer {
        switch status {
        case 200:
            guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
                throw Failure(message: "That Mac answered in a way Murmur didn't expect. Update Murmur on both Macs.")
            }
            return answer
        default:
            throw failure(status: status, data: data)
        }
    }

    /// The answer to step 2.
    static func interpretFinish(status: Int, data: Data) throws {
        guard status != 200 else { return }
        // The server's proof already checked out, so a refusal here means
        // the exchange was tampered with, not a wrong code.
        if status == 403 { throw notSecure }
        throw failure(status: status, data: data)
    }

    private static func failure(status: Int, data: Data) -> Failure {
        switch status {
        case 403:
            let remaining = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["remaining"] as? Int
            return wrongCode(remaining: remaining)
        case 410:
            return Failure(message: "Pairing isn't open on that Mac. On it, press Pair a new Mac to get a fresh code.")
        case 404, 405, 422, 426:
            return olderServer
        case 400:
            return notSecure
        case 500:
            return Failure(message: "That Mac couldn't save the pairing. On it, press Pair a new Mac (or Restart sharing) and try again.")
        default:
            return Failure(message: "Pairing failed (HTTP \(status)).")
        }
    }

    static let keychainSaveFailed = Failure(message:
        "Murmur couldn't save the pairing key in your Keychain, so it didn't switch to that Mac. Press Pair a new Mac on it and try again. If it keeps happening, restart this Mac.")

    /// Saves a successful pairing so dictation uses that server. Throws, and
    /// changes nothing else, unless the key is in the Keychain and reads back.
    static func save(_ result: PairingResult, address: String, defaults: UserDefaults = VoiceDefaults.shared,
                     keychain: KeychainStore = KeychainStore()) throws {
        let account = SelfHostedConnection.tokenAccount
        // What was there before, to put back if the new key doesn't read back.
        // nil: unreadable, so the old pairing was unusable anyway.
        enum Previous { case value(String), absent, unreadable }
        let previous: Previous
        do { previous = try keychain.readKey(for: account).map(Previous.value) ?? .absent } catch { previous = .unreadable }
        guard keychain.setKey(result.token, for: account) else { throw keychainSaveFailed }
        guard (try? keychain.readKey(for: account)) == result.token else {
            switch previous {
            case .value(let old): keychain.setKey(old, for: account)
            case .absent: keychain.deleteKey(for: account)
            case .unreadable: break
            }
            throw keychainSaveFailed
        }
        defaults.set(address, forKey: SelfHostedConnection.addressKey)
        defaults.set(result.serverID, forKey: MacShare.pairedServerIDKey)
        defaults.set(result.name, forKey: MacShare.pairedServerNameKey)
        defaults.set(true, forKey: SelfHostedConnection.pairedKey)
        SelfHostedConnection.clearRefused(defaults)
        // Pairing is choosing that Mac: turn the server on and the engine
        // to Local, or Cloud would keep outranking it.
        defaults.set(true, forKey: SelfHostedConnection.useKey)
        defaults.set(false, forKey: EngineRouteStore.legacyCloudKey)
    }

    /// Forgets the server on this Mac (it stays shared for others). Server
    /// mode turns off first, so a key that fails to delete is never used.
    static func forget(defaults: UserDefaults = VoiceDefaults.shared, keychain: KeychainStore = KeychainStore()) {
        defaults.set(false, forKey: SelfHostedConnection.useKey)
        if !keychain.deleteKey(for: SelfHostedConnection.tokenAccount) {
            vlog("self-hosted: pairing key delete failed; server mode is off")
        }
        for key in [SelfHostedConnection.addressKey, MacShare.pairedServerIDKey, MacShare.pairedServerNameKey,
                    SelfHostedConnection.pairedKey, SelfHostedConnection.refusedKey] {
            defaults.removeObject(forKey: key)
        }
    }
}

// MARK: - Check connection

struct DiagnosisStep: Identifiable, Equatable {
    enum State: Equatable { case pending, running, passed(String), failed(ServerProblem) }
    let id: Int
    let title: String
    var state: State
}

/// What a server's `/v1/check` says about its model. A server that doesn't
/// report it (older Terminal servers) is "not reported", never "ready".
enum ModelReadiness: Equatable {
    case ready, missing, notReported

    init(checkResponse info: [String: Any]) {
        guard let value = info["model_ready"] as? Bool else { self = .notReported; return }
        self = value ? .ready : .missing
    }
}

enum ServerDiagnosis {
    static let titles = [
        "Server address saved",
        "Pairing key on this Mac",
        "Server answers",
        "This Mac is paired",
        "Model ready on the server",
        "Test sentence transcribed",
    ]

    static func initialSteps() -> [DiagnosisStep] {
        titles.enumerated().map { DiagnosisStep(id: $0.offset, title: $0.element, state: .pending) }
    }

    /// Network errors that mean "the server isn't there".
    static func isUnreachable(_ error: Error) -> Bool {
        guard let url = error as? URLError else { return true }
        switch url.code {
        case .cancelled: return false
        default: return true
        }
    }

    static func sentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        let body = String(first).uppercased() + String(text.dropFirst())
        return body.hasSuffix(".") ? body : body + "."
    }

    /// Runs each check in order, reporting after each one; stops at the first failure.
    @MainActor
    static func run(config: SelfHostedConfig?, serverName: String,
                    session: URLSession = HTTPClient.session,
                    defaults: UserDefaults = VoiceDefaults.shared,
                    update: @escaping @MainActor ([DiagnosisStep]) -> Void) async {
        var steps = initialSteps()
        // A superseded run (re-run, Find it again, card closed) must not
        // overwrite the newer run's steps.
        func set(_ i: Int, _ state: DiagnosisStep.State) {
            guard !Task.isCancelled else { return }
            steps[i].state = state
            update(steps)
        }

        guard let config else {
            set(0, .failed(ServerProblem(title: "No server is set up on this Mac.",
                                         detail: "Choose a Mac from the list and enter its code.", fixes: [.findAgain])))
            return
        }
        set(0, .passed(config.baseURL.host ?? ""))

        // 1. Re-pair needed: paired, but the key that encrypts everything
        // can't be read. Nothing is sent until this Mac pairs again.
        if config.needsRepair {
            set(1, .failed(.repairNeeded(serverName))); return
        }
        set(1, .passed(config.pairedWithApp ? "saved" : (config.token.isEmpty ? "not used" : "token saved")))

        // 2. Reachable
        set(2, .running)
        var health = URLRequest(url: config.baseURL.appendingPathComponent("health"))
        health.timeoutInterval = 6
        let started = Date()
        do {
            let (_, resp) = try await session.data(for: health)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                set(2, .failed(.failed(serverName, status: (resp as? HTTPURLResponse)?.statusCode ?? -1))); return
            }
            set(2, .passed("\(Int(Date().timeIntervalSince(started) * 1000)) ms"))
        } catch {
            if Task.isCancelled { return }
            set(2, .failed(.unreachable(serverName))); return
        }

        // 3. Paired (and 4. model)
        if Task.isCancelled { return }
        set(3, .running)
        var readiness = ModelReadiness.notReported
        do {
            let info = try await SelfHostedTranscriptionService(config: config, session: session).check()
            readiness = ModelReadiness(checkResponse: info)
            // The server accepts this Mac again: drop "needs pairing". A
            // superseded run writes nothing (like `set`).
            if !Task.isCancelled { SelfHostedConnection.clearRefused(defaults) }
            set(3, .passed(""))
        } catch let error as SelfHostedError {
            if error.needsRepair { set(3, .failed(.repairNeeded(serverName))) }
            else if error.unreachable { set(3, .failed(.unreachable(serverName))) }
            else if error.status == 401 {
                if !Task.isCancelled { SelfHostedConnection.noteRefused(defaults) }
                // A typed token was never a pairing: "the pairing was removed"
                // would send the person looking for a Remove that never happened.
                set(3, .failed(config.pairedWithApp ? .notPaired(serverName) : .notAccepted(serverName)))
            }
            else { set(3, .failed(.failed(serverName, status: error.status ?? -1))) }
            return
        } catch {
            set(3, .failed(.unreachable(serverName))); return
        }

        if Task.isCancelled { return }
        set(4, .running)
        switch readiness {
        case .ready: set(4, .passed(""))
        case .missing: set(4, .failed(.modelMissing(serverName))); return
        // An older Terminal server doesn't say. Don't claim it is ready: the
        // test sentence below is what proves it.
        case .notReported: set(4, .passed("not reported; the test sentence checks it"))
        }

        // 5. End to end with half a second of silence.
        if Task.isCancelled { return }
        set(5, .running)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-check-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try SilentWAV.data().write(to: file)
            let t0 = Date()
            _ = try await SelfHostedTranscriptionService(config: config, session: session)
                .transcribe(audioURL: file, language: "en")
            set(5, .passed(String(format: "%.1f s", Date().timeIntervalSince(t0))))
        } catch let error as SelfHostedError {
            set(5, .failed(ServerProblem(title: "\(serverName) couldn't transcribe the test.",
                                         detail: sentence(error.message),
                                         fixes: [.useThisMac])))
        } catch {
            set(5, .failed(.unreachable(serverName)))
        }
    }
}
