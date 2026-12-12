import CryptoKit
import Foundation
import IOKit.pwr_mgt
import Network
import os.log
import SystemConfiguration

/// "Share this Mac": serves this Mac's Cohere model to the user's other Macs.
///
/// Speaks the same HTTP API as `server/murmur_server.py`, so the client side
/// (`SelfHostedTranscriptionService`) is unchanged, plus pairing
/// (`POST /v2/pair/start` and `/v2/pair/finish`, see `MacSharePAKE.swift`).
/// Every endpoint that touches audio needs a per-Mac key obtained by pairing
/// with a 6-digit code; the keys are kept only in the Keychain.
/// The model is loaded per request by `CohereWorker` and freed after its idle
/// grace, exactly like local dictation: nothing stays warm.
@MainActor
final class MacShareServer: ObservableObject {
    static let shared = MacShareServer()

    enum Status: Equatable {
        case off
        case starting
        case on(port: UInt16)
        case failed(String)
    }

    struct RecentRequest: Identifiable, Equatable {
        let id = UUID()
        var device: String
        var summary: String
        var date: Date
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var pairing: PairingWindow?
    @Published private(set) var devices: [PairedDevice] = []
    @Published private(set) var recent: [RecentRequest] = []
    /// Shown under the status when the last pairing attempt was refused.
    @Published private(set) var pairingNote: String?
    /// Shown under the paired Macs when a change didn't reach the Keychain.
    @Published private(set) var devicesNote: String?
    /// False when the paired-Mac list couldn't be read. Then this Mac
    /// neither serves nor writes the list: a later save would erase every
    /// pairing that is really still stored.
    private(set) var devicesLoaded = false

    private let defaults: UserDefaults
    private let keychain: KeychainStore
    private let logger = Logger(subsystem: "com.matt.voice-dictation", category: "share")
    private var listener: NWListener?
    private var sleepAssertion: IOPMAssertionID = 0
    private var restartAttempts = 0
    private var pairingExpiryTask: Task<Void, Never>?
    /// A pairing that passed SPAKE2 on this side and waits for the other
    /// Mac to prove it derived the same key. Nothing is stored before that.
    private struct PendingPairing {
        var deviceID: String
        var name: String
        var clientConfirm: String
        var pairingKey: SymmetricKey
        var remaining: Int
    }
    private var pendingPairing: PendingPairing?
    private var lastSeenSaveTask: Task<Void, Never>?

    init(defaults: UserDefaults = VoiceDefaults.shared, keychain: KeychainStore = KeychainStore()) {
        self.defaults = defaults
        self.keychain = keychain
        loadDevices()
    }

    static let devicesUnreadableMessage =
        "Murmur can't read its list of paired Macs from your Keychain, so sharing is paused. Press Restart sharing. If it keeps happening, restart this Mac."

    /// Reads the paired-Mac list. "Not there yet" is an empty list; a
    /// Keychain error or a damaged list is not.
    @discardableResult
    private func loadDevices() -> Bool {
        do {
            let stored = try keychain.readKey(for: MacShare.devicesAccount)
            guard let list = PairedDeviceList.decodeStrict(stored) else {
                logger.error("Paired-Mac list is damaged; not serving")
                devicesLoaded = false
                return false
            }
            devices = list
            devicesLoaded = true
            return true
        } catch {
            logger.error("Paired-Mac list unreadable: \(String(describing: error), privacy: .public)")
            devicesLoaded = false
            return false
        }
    }

    var isEnabled: Bool { defaults.bool(forKey: MacShare.enabledKey) }

    /// Name other Macs see.
    var displayName: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    /// Model used to answer requests: the selected one if it is Cohere and
    /// downloaded, else any downloaded Cohere model (Large first).
    static func servingModel(defaults: UserDefaults = VoiceDefaults.shared) -> LocalModel? {
        var candidates: [LocalModel] = []
        if let raw = defaults.string(forKey: "voice.settings.selectedLocalModel"),
           let selected = LocalModel(rawValue: raw), selected.cohereRepoID != nil {
            candidates.append(selected)
        }
        candidates += [.cohereTranscribe2, .cohereTranscribe2Nano]
        return candidates.first { CohereRuntime.isReady($0).ready }
    }

    // MARK: On / off

    func setEnabled(_ on: Bool) {
        defaults.set(on, forKey: MacShare.enabledKey)
        if on {
            restartAttempts = 0
            start()
            if devicesLoaded, devices.isEmpty { openPairing() }
        } else {
            stop()
        }
    }

    func startIfEnabled() {
        if isEnabled { start() }
    }

    /// "Restart sharing": a fresh listener, same keys and port when possible.
    func restart() {
        stop()
        restartAttempts = 0
        start()
    }

    private func start() {
        guard listener == nil else { return }
        guard devicesLoaded || loadDevices() else {
            status = .failed(Self.devicesUnreadableMessage)
            return
        }
        status = .starting
        let port = UInt16(defaults.integer(forKey: "voice.settings.sharePort"))
        startListener(port: port == 0 ? MacShare.preferredPort : port)
        updateSleepAssertion()
    }

    private func stop() {
        modelWatch?.cancel()
        modelWatch = nil
        listener?.cancel()
        listener = nil
        status = .off
        closePairing()
        updateSleepAssertion()
    }

    private func startListener(port: UInt16) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = false
        let listener: NWListener
        do {
            listener = try port == 0 ? NWListener(using: params) : NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        } catch {
            if port != 0 { startListener(port: 0); return }
            status = .failed("Couldn't open a network port: \(error.localizedDescription)")
            return
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                self.listenerStateChanged(state, listener: listener, requestedPort: port)
            }
        }
        self.listener = listener
        listener.start(queue: .main)
    }

    private func listenerStateChanged(_ state: NWListener.State, listener: NWListener, requestedPort: UInt16) {
        switch state {
        case .ready:
            let port = listener.port?.rawValue ?? requestedPort
            defaults.set(Int(port), forKey: "voice.settings.sharePort")
            listener.service = NWListener.Service(
                name: displayName, type: MacShare.serviceType, txtRecord: txtRecord(port: port))
            advertisedModel = Self.servingModel(defaults: defaults)?.displayName ?? ""
            restartAttempts = 0
            status = .on(port: port)
            logger.info("Sharing on port \(port)")
            watchAdvertisedModel()
        case .failed(let error):
            listener.cancel()
            self.listener = nil
            // Port taken by another app: move to any free port. Paired Macs
            // find the new one over Bonjour (they match on server id).
            if case .posix(let code) = error, code == .EADDRINUSE, requestedPort != 0 {
                startListener(port: 0)
                return
            }
            if restartAttempts < 3 {
                restartAttempts += 1
                let attempt = restartAttempts
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
                    guard let self, self.isEnabled, self.listener == nil else { return }
                    self.startListener(port: requestedPort)
                }
                status = .starting
            } else {
                status = .failed("Sharing stopped: \(error.localizedDescription)")
            }
        default:
            break
        }
    }

    private var advertisedModel = ""
    private var modelWatch: Task<Void, Never>?

    /// The model can be downloaded after sharing starts. Re-advertise when
    /// it changes so other Macs' server lists stop saying "No model".
    private func watchAdvertisedModel() {
        modelWatch?.cancel()
        modelWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.refreshAdvertisement()
            }
        }
    }

    func refreshAdvertisement() {
        guard let listener, case .on(let port) = status else { return }
        let model = Self.servingModel(defaults: defaults)?.displayName ?? ""
        guard model != advertisedModel else { return }
        advertisedModel = model
        listener.service = NWListener.Service(
            name: displayName, type: MacShare.serviceType, txtRecord: txtRecord(port: port))
    }

    private func txtRecord(port: UInt16) -> NWTXTRecord {
        var txt = NWTXTRecord()
        txt["v"] = String(PairingV2.version)
        txt["id"] = MacShare.serverID(defaults)
        txt["name"] = displayName
        // Clients use host+port from here; Bonjour hostnames survive DHCP changes.
        txt["host"] = Self.bonjourHostName()
        txt["port"] = String(port)
        txt["model"] = Self.servingModel(defaults: defaults)?.displayName ?? ""
        return txt
    }

    /// "Matthews-Mac-Mini-2.local": follows the Mac across DHCP changes.
    static func bonjourHostName() -> String {
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty { return name + ".local" }
        return ProcessInfo.processInfo.hostName
    }

    // MARK: Keep awake

    func setKeepAwake(_ on: Bool) {
        defaults.set(on, forKey: MacShare.keepAwakeKey)
        updateSleepAssertion()
    }

    private func updateSleepAssertion() {
        let want = listener != nil && MacShare.keepAwake(defaults)
        if want, sleepAssertion == 0 {
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Murmur is sharing this Mac's dictation model" as CFString,
                &sleepAssertion)
        } else if !want, sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }

    // MARK: Pairing and devices

    func openPairing() {
        guard devicesLoaded || loadDevices() else {
            pairingNote = Self.devicesUnreadableMessage
            return
        }
        pairing = PairingWindow()
        pendingPairing = nil
        pairingNote = nil
        pairingExpiryTask?.cancel()
        pairingExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(MacShare.pairingWindowSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.pairing = nil
            self?.pendingPairing = nil
        }
    }

    func closePairing() {
        pairingExpiryTask?.cancel()
        pairing = nil
        pendingPairing = nil
    }

    func remove(_ device: PairedDevice) {
        let before = devices
        devices.removeAll { $0.id == device.id }
        if saveDevices() {
            devicesNote = nil
        } else {
            // Showing it as removed would be a lie: it would be back, with
            // access, after a restart.
            devices = before
            devicesNote = "Couldn't remove \(device.name): your Keychain didn't save the change. Try again, or restart this Mac."
        }
    }

    /// Writes the list. False (and nothing written) when the list was never
    /// read or the Keychain refused the write.
    @discardableResult
    private func saveDevices() -> Bool {
        guard devicesLoaded else { return false }
        guard keychain.setKey(PairedDeviceList.encode(devices), for: MacShare.devicesAccount) else {
            logger.error("Saving the paired-Mac list failed")
            return false
        }
        return true
    }

    private func touch(_ device: PairedDevice) {
        guard let i = devices.firstIndex(where: { $0.id == device.id }) else { return }
        devices[i].lastSeen = Date()
        lastSeenSaveTask?.cancel()
        lastSeenSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            self?.saveDevices()
        }
    }

    private func note(_ device: String, _ summary: String) {
        recent.insert(RecentRequest(device: device, summary: summary, date: Date()), at: 0)
        if recent.count > 8 { recent.removeLast(recent.count - 8) }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        let handler = ShareConnection(connection: connection, server: self)
        handler.start()
    }

    /// Called once headers are in: refuse unknown Macs before reading any audio.
    func preflight(_ head: MiniHTTPRequest) -> Data? {
        guard MacShare.protectedPaths.contains(head.path) else {
            // Unauthenticated endpoints (/health, pairing) take tiny bodies only.
            let length = Int(head.headers["content-length"] ?? "0") ?? 0
            return length > MacShare.maxUnauthenticatedBody
                ? MiniHTTP.response(status: 413, json: ["detail": "too large"]) : nil
        }
        guard devicesLoaded else { return MiniHTTP.response(status: 500, json: ["detail": "paired Macs unavailable"]) }
        // The device id is public; the HMAC tag proves the sender holds that
        // Mac's key, and each nonce is accepted once, so a captured header
        // can't be replayed to make this Mac read a large body.
        guard let device = PairedDeviceList.find(head.headers[MacShareCrypto.headerDevice], in: devices),
              let key = device.symmetricKey,
              MacShareCrypto.verifiedAAD(headers: head.headers, method: head.method, path: head.path,
                                         deviceID: device.id, key: key) != nil,
              let nonce = head.headers[MacShareCrypto.headerNonce], noteNonce(nonce, device: device.id) else {
            return MiniHTTP.response(status: 401, json: ["detail": "not paired"])
        }
        return nil
    }

    private var seenNonces: [String: Date] = [:]

    /// True the first time a nonce is seen within the freshness window.
    private func noteNonce(_ nonce: String, device: String, now: Date = Date()) -> Bool {
        let window = MacShareCrypto.maxClockSkew * 2
        if seenNonces.count > 2000 { seenNonces = seenNonces.filter { now.timeIntervalSince($0.value) < window } }
        let key = device + "|" + nonce
        if let seen = seenNonces[key], now.timeIntervalSince(seen) < window { return false }
        seenNonces[key] = now
        return true
    }

    func respond(to request: MiniHTTPRequest) async -> Data {
        switch (request.method, request.path) {
        case ("GET", "/health"):
            return MiniHTTP.response(status: 200, json: ["ok": true])
        case ("POST", PairingV2.startPath):
            return startPairing(request)
        case ("POST", PairingV2.finishPath):
            return finishPairing(request)
        case ("POST", PairingV2.legacyPath):
            return refuseLegacyPairing()
        case ("POST", let path) where MacShare.protectedPaths.contains(path) && !devicesLoaded:
            return MiniHTTP.response(status: 500, json: ["detail": "paired Macs unavailable"])
        case ("POST", let path) where MacShare.protectedPaths.contains(path):
            let time = request.headers[MacShareCrypto.headerTime] ?? ""
            guard let device = PairedDeviceList.find(request.headers[MacShareCrypto.headerDevice], in: devices),
                  let key = device.symmetricKey,
                  let aad = MacShareCrypto.verifiedAAD(headers: request.headers, method: request.method, path: path,
                                                       deviceID: device.id, key: key),
                  let body = try? MacShareCrypto.open(request.body, key: key, aad: aad)
            else {
                return MiniHTTP.response(status: 401, json: ["detail": "not paired"])
            }
            touch(device)
            let (status, json): (Int, [String: Any])
            if path == "/v1/check" {
                let model = Self.servingModel(defaults: defaults)
                (status, json) = (200, [
                    "ok": true, "server": "murmur-app", "name": displayName,
                    "model": model?.cohereRepoID ?? "", "model_ready": model != nil,
                ])
            } else {
                (status, json) = await transcribe(body: body, contentType: request.headers["content-type"] ?? "",
                                                  device: device)
            }
            return Self.sealedResponse(status: status, json: json, key: key, path: path, time: time)
        default:
            return MiniHTTP.response(status: 404, json: ["detail": "not found"])
        }
    }

    private static func sealedResponse(status: Int, json: [String: Any], key: SymmetricKey,
                                       path: String, time: String) -> Data {
        let plain = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        guard let sealed = try? MacShareCrypto.seal(plain, key: key, aad: MacShareCrypto.responseAAD(path: path, time: time))
        else { return MiniHTTP.response(status: 500, json: ["detail": "encryption failed"]) }
        return MiniHTTP.rawResponse(status: status, contentType: "application/octet-stream", body: sealed)
    }

    // MARK: Pairing v2

    /// Step 1: the other Mac's SPAKE2 message in, ours and our key
    /// confirmation out. Uses up one attempt, whether or not it finishes:
    /// an impostor that stops here has still had its one guess.
    private func startPairing(_ request: MiniHTTPRequest) -> Data {
        struct Body: Decodable {
            var version: Int
            var device: String?
            var deviceID: String
            var message: String
            enum CodingKeys: String, CodingKey {
                case version, device, message
                case deviceID = "device_id"
            }
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: request.body),
              let deviceID = PairedDevice.validID(body.deviceID),
              let clientMessage = Data(base64Encoded: body.message) else {
            return MiniHTTP.response(status: 400, json: ["detail": "bad request"])
        }
        guard body.version == PairingV2.version else {
            return MiniHTTP.response(status: 426, json: ["detail": "pairing version", "version": PairingV2.version])
        }
        guard devicesLoaded, var window = pairing else {
            return MiniHTTP.response(status: 410, json: ["detail": "pairing is closed"])
        }
        let attempt = window.startAttempt()
        pairing = window
        guard case .allowed(let remaining) = attempt else {
            closePairing()
            pairingNote = "Pairing closed after too many tries. Press Pair a new Mac to get a new code."
            return MiniHTTP.response(status: 410, json: ["detail": "pairing is closed"])
        }
        let serverID = MacShare.serverID(defaults)
        let name = PairingV2.deviceName(body.device)
        let ours: SPAKE2Exchange
        let secret: SymmetricKey
        do {
            ours = try SPAKE2Exchange(role: .server, code: window.code)
            secret = try ours.finish(peerMessage: clientMessage)
        } catch {
            pendingPairing = nil
            return MiniHTTP.response(status: 400, json: ["detail": "bad pairing message", "remaining": remaining])
        }
        let transcript = PairingV2.Transcript(deviceID: deviceID, deviceName: name, serverID: serverID,
                                              serverName: displayName, clientMessage: clientMessage,
                                              serverMessage: ours.message)
        let keys = PairingV2.Keys(secret: secret, transcript: transcript)
        // A newer attempt replaces an unfinished one.
        pendingPairing = PendingPairing(deviceID: deviceID, name: name, clientConfirm: keys.clientConfirm,
                                        pairingKey: keys.pairingKey, remaining: remaining)
        return MiniHTTP.response(status: 200, json: [
            "version": PairingV2.version, "server_id": serverID, "name": displayName,
            "message": ours.message.base64EncodedString(), "confirm": keys.serverConfirm,
            "remaining": remaining,
        ])
    }

    /// Step 2: the other Mac proves it has the same key. Only now is it
    /// paired. A wrong proof means a wrong code (or an impostor).
    private func finishPairing(_ request: MiniHTTPRequest) -> Data {
        struct Body: Decodable {
            var deviceID: String
            var confirm: String
            enum CodingKeys: String, CodingKey {
                case confirm
                case deviceID = "device_id"
            }
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: request.body),
              let deviceID = PairedDevice.validID(body.deviceID) else {
            return MiniHTTP.response(status: 400, json: ["detail": "bad request"])
        }
        guard devicesLoaded, let window = pairing, window.isActive(),
              let pending = pendingPairing, pending.deviceID == deviceID else {
            return MiniHTTP.response(status: 410, json: ["detail": "pairing is closed"])
        }
        pendingPairing = nil
        guard PairingV2.matches(body.confirm, pending.clientConfirm) else {
            if pending.remaining == 0 {
                closePairing()
                pairingNote = "Pairing closed after too many tries. Press Pair a new Mac to get a new code."
                return MiniHTTP.response(status: 410, json: ["detail": "pairing is closed"])
            }
            return MiniHTTP.response(status: 403, json: ["detail": "wrong code", "remaining": pending.remaining])
        }
        // Pairing the same Mac again replaces (and revokes) its old key.
        let before = devices
        devices = PairedDeviceList.replacing(PairedDevice(
            id: deviceID, name: pending.name,
            key: pending.pairingKey.withUnsafeBytes { Data($0) }.base64EncodedString(),
            pairedAt: Date(), lastSeen: Date()), in: devices)
        guard saveDevices() else {
            // The other Mac must not think it's paired with a key this
            // Mac will forget on restart.
            devices = before
            closePairing()
            pairingNote = "Couldn't save the pairing in your Keychain. Press Pair a new Mac to try again."
            return MiniHTTP.response(status: 500, json: ["detail": "couldn't save the pairing"])
        }
        closePairing()
        pairingNote = "\(pending.name) is paired."
        note(pending.name, "paired")
        return MiniHTTP.response(status: 200, json: ["ok": true, "version": PairingV2.version])
    }

    /// A Mac with an older Murmur would send the code in the clear. Refuse,
    /// without looking at it, and say what fixes it.
    private func refuseLegacyPairing() -> Data {
        if pairing != nil {
            pairingNote = "A Mac with an older Murmur tried to pair. Update Murmur on that Mac (Check for Updates in its Murmur menu-bar menu), then enter the code again."
        }
        return MiniHTTP.response(status: 426, json: ["detail": "update Murmur on this Mac to pair"])
    }

    private func transcribe(body: Data, contentType: String, device: PairedDevice) async -> (Int, [String: Any]) {
        guard let model = Self.servingModel(defaults: defaults) else {
            note(device.name, "failed: no model downloaded")
            return (503, ["detail": "no model downloaded on the server Mac"])
        }
        guard let parts = MiniHTTP.multipart(body: body, contentType: contentType),
              let audio = parts.file, !audio.isEmpty else {
            return (400, ["detail": "no audio"])
        }
        let mode = parts.fields["transcript_mode"] == "verbatim" ? "verbatim" : "clean"
        let language = CohereEngine.workerLanguage(for: parts.fields["language"] ?? "auto")
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-share-\(UUID().uuidString).wav")
        let started = Date()
        do {
            try audio.write(to: file, options: [.atomic])
            defer { try? FileManager.default.removeItem(at: file) }
            try await CohereWorker.shared.load(model)
            let text = try await CohereWorker.shared.transcribe(
                model: model, audioURL: file, language: language, mode: mode)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let words = text.split(whereSeparator: \.isWhitespace).count
            note(device.name, "\(words) words · \(String(format: "%.1f", Double(ms) / 1000)) s")
            return (200, ["text": text, "duration_ms": ms])
        } catch {
            logger.error("Share transcription failed: \(error.localizedDescription, privacy: .public)")
            note(device.name, "failed: \(error.localizedDescription)")
            return (500, ["detail": "transcription failed"])
        }
    }
}

/// One HTTP exchange, then close.
@MainActor
private final class ShareConnection {
    private let connection: NWConnection
    private weak var server: MacShareServer?
    private var buffer = Data()
    private var preflighted = false
    private var finished = false
    private var sent = false
    private var selfRetain: ShareConnection?

    init(connection: NWConnection, server: MacShareServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        selfRetain = self
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.finish()
                default: break
                }
            }
        }
        connection.start(queue: .main)
        // A client that stalls can't hold a connection open for long.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            self?.send(MiniHTTP.response(status: 400, json: ["detail": "timeout"]))
        }
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.finished else { return }
                if let data { self.buffer.append(data) }
                self.process(ended: isComplete || error != nil)
            }
        }
    }

    private func process(ended: Bool) {
        switch MiniHTTP.parse(buffer) {
        case .bad:
            send(MiniHTTP.response(status: 400, json: ["detail": "bad request"]))
        case .tooLarge:
            send(MiniHTTP.response(status: 413, json: ["detail": "upload too large"]))
        case .incomplete(let head):
            if let head, !preflighted {
                preflighted = true
                if let refusal = server?.preflight(head) { send(refusal); return }
            }
            if ended { finish() } else { receive() }
        case .done(let request):
            if !preflighted, let refusal = server?.preflight(request) { send(refusal); return }
            Task { @MainActor [weak self] in
                guard let self, let server = self.server else { return }
                let reply = await server.respond(to: request)
                self.send(reply)
            }
        }
    }

    private func send(_ data: Data) {
        guard !finished, !sent else { return }
        sent = true
        connection.send(content: data, isComplete: true, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        })
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        connection.cancel()
        buffer = Data()
        selfRetain = nil
    }
}
