import SwiftUI

/// Settings → My Mac Server, and the onboarding server step.
///
/// "Use another Mac": pick a Mac that shares Murmur on the network, type the
/// 6-digit code it shows, done. "Share this Mac": the server side, in-app.
/// The old address + token form stays under Advanced for the Terminal server
/// (`server/README.md`). Everything writes the same defaults keys and Keychain
/// account the engine uses (`SelfHostedConnection`).
struct ServerConnectionView: View {
    @ObservedObject var settingsStore: SettingsStore
    /// Onboarding only offers the dictating side.
    var showsSharing = true
    /// Called with the saved on/off after each change (onboarding gates
    /// Continue on it).
    var onEnabledChange: ((Bool) -> Void)? = nil

    private enum Mode: Hashable { case use, share }
    @State private var mode: Mode = VoiceDefaults.shared.bool(forKey: MacShare.enabledKey) ? .share : .use
    @State private var showGuide = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsSharing {
                Picker("", selection: $mode) {
                    Text("Use another Mac").tag(Mode.use)
                    Text("Share this Mac").tag(Mode.share)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if mode == .share && showsSharing {
                ShareThisMacView(settingsStore: settingsStore)
            } else {
                // Settings only: onboarding applies one engine itself.
                UseAnotherMacView(settingsStore: settingsStore, dimsUnderCloud: showsSharing,
                                  onEnabledChange: onEnabledChange)
            }
            Button("How it works and FAQ") { showGuide = true }
                .buttonStyle(.link)
                .font(Theme.body(11))
        }
        .sheet(isPresented: $showGuide) { ServerGuideView { showGuide = false } }
    }
}

// MARK: - Use another Mac

private struct UseAnotherMacView: View {
    @ObservedObject var settingsStore: SettingsStore
    /// Dim the card and say so while the Cloud engine is on (option B):
    /// Cloud wins (`EngineRouteStore`), so the server isn't used.
    var dimsUnderCloud = false
    var onEnabledChange: ((Bool) -> Void)?

    private struct Target: Equatable { var name: String; var address: String }

    @StateObject private var browser = MurmurServerBrowser()
    @State private var enabled = VoiceDefaults.shared.bool(forKey: SelfHostedConnection.useKey)
    @State private var fallback = SelfHostedConnection.fallbackEnabled(VoiceDefaults.shared)
    @State private var address = VoiceDefaults.shared.string(forKey: SelfHostedConnection.addressKey) ?? ""
    @State private var token = (try? KeychainStore().readKey(for: SelfHostedConnection.tokenAccount)) ?? ""
    /// Advanced fields edit these drafts. Only Save and test copies them
    /// into `address`/`token`, so flipping a switch (which saves) can't send
    /// the token and audio to a half-typed address (audit M2).
    @State private var draftAddress = VoiceDefaults.shared.string(forKey: SelfHostedConnection.addressKey) ?? ""
    @State private var draftToken = (try? KeychainStore().readKey(for: SelfHostedConnection.tokenAccount)) ?? ""
    /// Paired with a Murmur app (kept apart from the token, see `SelfHostedConnection`).
    @State private var paired = SelfHostedConnection.isPaired(VoiceDefaults.shared)
    /// The server turned this Mac's last dictation down (see `SelfHostedConnection.refusedKey`).
    @State private var refused = SelfHostedConnection.isRefused(VoiceDefaults.shared)
    /// A Keychain write or delete that didn't happen.
    @State private var saveError: String?
    @State private var serverName = VoiceDefaults.shared.string(forKey: MacShare.pairedServerNameKey)

    @State private var target: Target?
    @State private var code = ""
    @State private var pairError: String?
    @State private var isPairing = false
    /// The pairing in flight. Cancel, leaving, or starting another drops
    /// it, and a reply that arrives after that changes nothing (audit M3).
    @State private var pairAttempts = PairingAttempts()
    @State private var pairTask: Task<Void, Never>?
    @State private var manualEntry = ""
    @State private var showManual = false
    @State private var choosingNew = false

    @State private var steps: [DiagnosisStep] = []
    @State private var diagnosis: Task<Void, Never>?

    @State private var showAdvanced = false
    @State private var advancedTest: String?

    private var config: SelfHostedConfig? { SelfHostedConfig.parse(address: address, token: token, pairedWithApp: paired) }
    /// Paired but the key is unreadable still counts as set up: the card then
    /// says "Re-pair needed" instead of quietly showing the server list.
    private var isSetUp: Bool { config != nil && (!token.isEmpty || paired) && !choosingNew }
    private var displayName: String { serverName ?? config?.baseURL.host ?? "your server Mac" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let target {
                pairingForm(target)
            } else if isSetUp {
                connectedCard
            } else {
                serverList
            }
            advanced
        }
        .onAppear { browser.start() }
        .onDisappear { browser.stop(); diagnosis?.cancel(); cancelPairing() }
        .onReceive(NotificationCenter.default.publisher(for: .murmurServerAddressFollowed)) { _ in
            let wasDirty = draftDirty
            address = VoiceDefaults.shared.string(forKey: SelfHostedConnection.addressKey) ?? address
            if !wasDirty { draftAddress = address }
            serverName = VoiceDefaults.shared.string(forKey: MacShare.pairedServerNameKey)
            settingsStore.applySelfHostedSettings()
        }
        // A dictation the server turned down (or one it answered) while Settings is open.
        .onReceive(NotificationCenter.default.publisher(for: .murmurServerFellBack)) { _ in
            refused = SelfHostedConnection.isRefused(VoiceDefaults.shared)
        }
        .onReceive(NotificationCenter.default.publisher(for: .murmurServerAnswered)) { _ in
            refused = SelfHostedConnection.isRefused(VoiceDefaults.shared)
        }
        .onChange(of: enabled) { _, _ in persist() }
        .onChange(of: fallback) { _, _ in persist() }
    }

    // Connected

    /// The pairing key is unusable, or the server turned this Mac down.
    private var needsPairing: Bool { config?.needsRepair == true || refused }

    /// Cloud is the engine, so this server isn't used whatever its switch says.
    private var underCloud: Bool { dimsUnderCloud && settingsStore.useCloudEngine }

    private var connectedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(enabled && !underCloud && !needsPairing ? Theme.successGreen : Theme.textSecondary).frame(width: 7, height: 7)
                    Text(ServerCardCopy.headline(name: displayName, enabled: enabled, underCloud: underCloud,
                                                 paired: config?.pairedWithApp == true, needsPairing: needsPairing))
                        .font(Theme.body(12.5, weight: .semibold))
                        .foregroundColor(Theme.textPrimary)
                }
                Toggle("Use it for dictation", isOn: $enabled)
                    .toggleStyle(.switch).font(Theme.body(12)).foregroundColor(Theme.textPrimary)
                Toggle("If it can't be reached, use this Mac", isOn: $fallback)
                    .toggleStyle(.switch).font(Theme.body(12)).foregroundColor(Theme.textPrimary)
            }
            .disabled(underCloud)
            .opacity(underCloud ? 0.55 : 1)
            if underCloud {
                Text(ServerCardCopy.cloudNote(name: displayName))
                    .font(Theme.body(10.5)).foregroundColor(Theme.amberText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).fill(Theme.amberBg))
                    .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).stroke(Theme.amberBorder, lineWidth: 0.5))
            }
            if needsPairing {
                VStack(alignment: .leading, spacing: 4) {
                    Text(config?.needsRepair == true ? "Re-pair needed" : "Pairing needed")
                        .font(Theme.body(11.5, weight: .semibold)).foregroundColor(Theme.textPrimary)
                    Text(ServerCardCopy.pairingNeededDetail(name: displayName, keyUnreadable: config?.needsRepair == true,
                                                            fallback: fallback, paired: config?.pairedWithApp == true))
                        .font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    fixButton(.pairAgain)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).fill(Theme.amberBg))
            }
            HStack(spacing: 10) {
                Button("Check connection") { runDiagnosis() }
                    .disabled(steps.contains { $0.state == .running })
                Button("Switch server") { choosingNew = true; diagnosis?.cancel(); steps = [] }
                    .buttonStyle(.link)
                Button("Unpair") { unpair() }
                    .buttonStyle(.link)
            }
            .font(Theme.body(11.5))
            if let saveError {
                Text(saveError).font(Theme.body(10.5)).foregroundColor(Theme.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !steps.isEmpty { diagnosisList }
        }
    }

    private var diagnosisList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(steps) { step in
                HStack(alignment: .top, spacing: 8) {
                    stepIcon(step.state).frame(width: 14)
                    VStack(alignment: .leading, spacing: 3) {
                        switch step.state {
                        case .failed(let problem):
                            Text(problem.title).font(Theme.body(11.5, weight: .semibold)).foregroundColor(Theme.textPrimary)
                            Text(problem.detail).font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                ForEach(problem.fixes.indices, id: \.self) { i in fixButton(problem.fixes[i]) }
                            }
                        case .passed(let detail):
                            Text(detail.isEmpty ? step.title : "\(step.title) · \(detail)")
                                .font(Theme.body(11.5)).foregroundColor(Theme.textPrimary)
                        default:
                            Text(step.title).font(Theme.body(11.5)).foregroundColor(Theme.textSecondary)
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).fill(Theme.surface))
    }

    @ViewBuilder private func stepIcon(_ state: DiagnosisStep.State) -> some View {
        switch state {
        case .pending: Image(systemName: "circle").foregroundColor(Theme.textSecondary)
        case .running: ProgressView().controlSize(.mini)
        case .passed: Image(systemName: "checkmark").foregroundColor(Theme.successGreen)
        case .failed: Image(systemName: "xmark").foregroundColor(Theme.errorText)
        }
    }

    @ViewBuilder private func fixButton(_ fix: ServerProblem.Fix) -> some View {
        switch fix {
        case .pairAgain:
            Button("Pair again") { target = Target(name: displayName, address: address); diagnosis?.cancel(); steps = [] }
        case .findAgain:
            Button("Find it again") {
                browser.restart()
                Task { try? await Task.sleep(nanoseconds: 2_500_000_000); runDiagnosis() }
            }
        case .openLocalNetworkSettings:
            Button("Local Network settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                    NSWorkspace.shared.open(url)
                }
            }
        case .useThisMac:
            Button("Use this Mac for now") { enabled = false; diagnosis?.cancel(); steps = [] }
        case .none:
            EmptyView()
        }
    }

    private func runDiagnosis() {
        diagnosis?.cancel()
        steps = ServerDiagnosis.initialSteps()
        let config = self.config
        let name = displayName
        diagnosis = Task { @MainActor in
            await ServerDiagnosis.run(config: config, serverName: name) {
                steps = $0
                refused = SelfHostedConnection.isRefused(VoiceDefaults.shared)
            }
        }
    }

    // Choosing a server

    private var serverList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Macs sharing Murmur").font(Theme.body(12.5, weight: .semibold)).foregroundColor(Theme.textPrimary)
            if let problem = browser.problem {
                Text(problem).font(Theme.body(10.5)).foregroundColor(Theme.amberText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if browser.servers.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Looking on your network… On your server Mac, open Murmur → Settings → My Mac Server → Share this Mac.")
                        .font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(browser.servers) { server in
                HStack {
                    Image(systemName: "desktopcomputer").foregroundColor(Theme.primary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(server.name).font(Theme.body(12)).foregroundColor(Theme.textPrimary)
                        Text(!server.canPair ? "Update Murmur on this Mac to pair with it"
                             : server.model.isEmpty ? "No model downloaded yet" : server.model)
                            .font(Theme.body(10)).foregroundColor(Theme.textSecondary)
                    }
                    Spacer()
                    Button("Pair") { target = Target(name: server.name, address: server.address) }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).fill(Theme.surface))
            }
            if showManual {
                HStack {
                    TextField("Name or address, e.g. mac-mini.local or a Tailscale name", text: $manualEntry)
                        .textFieldStyle(.roundedBorder)
                    Button("Continue") {
                        guard let parsed = SelfHostedConfig.parse(address: MacShare.addressWithDefaultPort(manualEntry), token: "") else {
                            pairError = "That doesn't look like a Mac name or address."
                            return
                        }
                        pairError = nil
                        target = Target(name: parsed.baseURL.host ?? manualEntry, address: parsed.baseURL.absoluteString)
                    }
                    .disabled(manualEntry.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } else {
                Button("Not listed? Enter its name or address") { showManual = true }
                    .buttonStyle(.link).font(Theme.body(11))
            }
            if choosingNew, config != nil {
                Button("Cancel") { choosingNew = false }.buttonStyle(.link).font(Theme.body(11))
            }
        }
    }

    private func pairingForm(_ target: Target) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pair with \(target.name)").font(Theme.body(12.5, weight: .semibold)).foregroundColor(Theme.textPrimary)
            Text("Enter the 6-digit code shown on \(target.name) in Murmur → Settings → My Mac Server (or in its menu-bar menu). No code there? Press Pair a new Mac on it.")
                .font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("123 456", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .frame(width: 120)
                    .onSubmit { pair(target) }
                Button(isPairing ? "Pairing…" : "Pair") { pair(target) }
                    .disabled(PairingWindow.normalize(code).count != 6 || isPairing)
                Button("Cancel") { cancelPairing() }
                    .buttonStyle(.link)
            }
            if let pairError {
                Text(pairError).font(Theme.body(10.5)).foregroundColor(Theme.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Stops waiting for a pairing reply; a late reply is ignored.
    private func cancelPairing() {
        pairAttempts.cancel()
        pairTask?.cancel()
        pairTask = nil
        isPairing = false
        target = nil
        code = ""
        pairError = nil
    }

    private func pair(_ target: Target) {
        guard let url = SelfHostedConfig.parse(address: target.address, token: "")?.baseURL else { return }
        let attempt = pairAttempts.begin()
        pairTask?.cancel()
        isPairing = true
        pairError = nil
        let pairingCode = code
        pairTask = Task { @MainActor in
            defer { if pairAttempts.isCurrent(attempt) { isPairing = false; pairTask = nil } }
            do {
                let result = try await MacServerPairing.pair(baseURL: url, code: pairingCode)
                // Cancelled, superseded or left while waiting: save nothing.
                guard pairAttempts.isCurrent(attempt), !Task.isCancelled else { return }
                // Throws (and saves nothing) if the key didn't reach the Keychain.
                try MacServerPairing.save(result, address: url.absoluteString)
                address = url.absoluteString
                token = result.token
                draftAddress = address
                draftToken = token
                paired = true
                refused = false
                saveError = nil
                serverName = result.name
                enabled = true
                // Pairing switched the engine to Local (MacServerPairing.save).
                if settingsStore.useCloudEngine { settingsStore.useCloudEngine = false }
                choosingNew = false
                self.target = nil
                code = ""
                persist()
                runDiagnosis()
            } catch {
                guard pairAttempts.isCurrent(attempt) else { return }
                pairError = error.localizedDescription
            }
        }
    }

    private func unpair() {
        cancelPairing()
        MacServerPairing.forget()
        address = ""
        token = ""
        draftAddress = ""
        draftToken = ""
        paired = false
        refused = false
        saveError = nil
        serverName = nil
        enabled = false
        diagnosis?.cancel(); steps = []
        persist()
    }

    // Advanced: the Terminal server

    private var advanced: some View {
        DisclosureGroup(isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Address, e.g. mac-mini.local:8790", text: $draftAddress)
                    .textFieldStyle(.roundedBorder)
                    .overlay(dirtyOutline(draftAddress != address))
                SecureField("Token from ~/.murmur-server/token", text: $draftToken)
                    .textFieldStyle(.roundedBorder)
                    .overlay(dirtyOutline(draftToken != token))
                HStack {
                    if draftDirty {
                        Text("Unsaved changes").font(Theme.body(11)).foregroundColor(Theme.amberText)
                    }
                    Spacer()
                    if draftDirty {
                        Button("Discard") { draftAddress = address; draftToken = token }
                            .buttonStyle(.link)
                    }
                    Button("Save and test") {
                        // Typed settings win: a pairing still waiting must not
                        // overwrite them when its reply lands.
                        cancelPairing()
                        address = draftAddress
                        token = draftToken
                        // A typed token belongs to no paired server.
                        VoiceDefaults.shared.removeObject(forKey: MacShare.pairedServerIDKey)
                        VoiceDefaults.shared.removeObject(forKey: MacShare.pairedServerNameKey)
                        VoiceDefaults.shared.removeObject(forKey: SelfHostedConnection.pairedKey)
                        SelfHostedConnection.clearRefused(VoiceDefaults.shared)
                        refused = false
                        paired = false
                        serverName = nil
                        choosingNew = false
                        enabled = config != nil
                        persist()
                        runDiagnosis()
                    }
                    .disabled(draftConfig == nil)
                }
                Text("For the Terminal server (server/install.sh) on a Mac without Murmur. It isn't encrypted: use its Tailscale address, or https. Macs running Murmur should use Share this Mac instead.")
                    .font(Theme.body(10)).foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let saveError {
                    Text(saveError).font(Theme.body(10.5)).foregroundColor(Theme.errorText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 6)
        } label: {
            Text("Advanced: address and token").font(Theme.body(11)).foregroundColor(Theme.textSecondary)
        }
    }

    private var draftDirty: Bool { draftAddress != address || draftToken != token }
    private var draftConfig: SelfHostedConfig? { SelfHostedConfig.parse(address: draftAddress, token: draftToken) }

    private func dirtyOutline(_ dirty: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .stroke(dirty ? Theme.amberBorder : Color.clear, lineWidth: 1)
            .allowsHitTesting(false)
    }

    private func persist() {
        let defaults = VoiceDefaults.shared
        if let config { defaults.set(config.baseURL.absoluteString, forKey: SelfHostedConnection.addressKey) }
        defaults.set(enabled && config != nil, forKey: SelfHostedConnection.useKey)
        defaults.set(fallback, forKey: SelfHostedConnection.fallbackKey)
        // A pairing key is written only by MacServerPairing.save and removed
        // only by Unpair. Toggles never touch it: the token field may be empty
        // just because the key couldn't be read when this view opened.
        if !paired {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let keychain = KeychainStore()
            // nil: the Keychain couldn't be read. Then only a typed token is written.
            let stored: String? = try? keychain.readKey(for: SelfHostedConnection.tokenAccount) ?? ""
            if !(stored == nil && trimmed.isEmpty), trimmed != stored {
                let ok = trimmed.isEmpty
                    ? keychain.deleteKey(for: SelfHostedConnection.tokenAccount)
                    : keychain.setKey(trimmed, for: SelfHostedConnection.tokenAccount)
                saveError = ok ? nil : "Murmur couldn't update the token in your Keychain. Try again, or restart this Mac if it keeps happening."
            }
        }
        settingsStore.applySelfHostedSettings()
        NotificationCenter.default.post(name: .murmurServerSettingsChanged, object: nil)
        onEnabledChange?(enabled && config != nil)
    }
}

// MARK: - Share this Mac

private struct ShareThisMacView: View {
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject private var server = MacShareServer.shared
    @State private var on = MacShareServer.shared.isEnabled
    @State private var keepAwake = MacShare.keepAwake(VoiceDefaults.shared)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Share this Mac with my other Macs", isOn: $on)
                .toggleStyle(.switch).font(Theme.body(12.5, weight: .semibold)).foregroundColor(Theme.textPrimary)
                .onChange(of: on) { _, value in
                    server.setEnabled(value)
                    // A server that isn't running after a restart helps nobody.
                    if value, !settingsStore.launchAtLogin { settingsStore.launchAtLogin = true }
                }
            Text("Your other Macs send their dictation here and get text back, using this Mac's Cohere model. Only Macs you pair with a code can connect. The model loads only while it transcribes.")
                .font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if MacShareServer.servingModel() == nil {
                Text("Download Cohere Transcribe 2 under Local Model first. Sharing answers as soon as it's downloaded.")
                    .font(Theme.body(10.5)).foregroundColor(Theme.amberText)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).fill(Theme.amberBg))
            }

            if on {
                statusRow
                pairingCard
                devicesCard
                Toggle("Keep this Mac awake while sharing", isOn: $keepAwake)
                    .toggleStyle(.switch).font(Theme.body(12)).foregroundColor(Theme.textPrimary)
                    .onChange(of: keepAwake) { _, value in server.setKeepAwake(value) }
                if !server.recent.isEmpty { recentCard }
            }
        }
    }

    private var statusRow: some View {
        HStack(spacing: 6) {
            switch server.status {
            case .on:
                Circle().fill(Theme.successGreen).frame(width: 7, height: 7)
                Text("Sharing is on · found on your network as “\(server.displayName)”")
                    .font(Theme.body(11.5)).foregroundColor(Theme.textPrimary)
            case .starting:
                ProgressView().controlSize(.mini)
                Text("Starting…").font(Theme.body(11.5)).foregroundColor(Theme.textSecondary)
            case .failed(let why):
                Circle().fill(Theme.amberBorder).frame(width: 7, height: 7)
                Text(why).font(Theme.body(11.5)).foregroundColor(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Restart sharing") { server.restart() }
            case .off:
                Text("Sharing is off").font(Theme.body(11.5)).foregroundColor(Theme.textSecondary)
            }
        }
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let window = server.pairing, window.isActive() {
                Text("To pair a Mac, choose this one in its My Mac Server settings and enter:")
                    .font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
                Text(Self.spaced(window.code))
                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                    .foregroundColor(Theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity)
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    let minutes = max(1, Int(ceil(window.expiresAt.timeIntervalSince(context.date) / 60)))
                    HStack {
                        Text("Works for \(minutes) more min, for one Mac.")
                        Button("Cancel") { server.closePairing() }.buttonStyle(.link)
                    }
                    .font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                }
            } else {
                Button("Pair a new Mac") { server.openPairing() }
            }
            if let note = server.pairingNote {
                Text(note).font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).fill(Theme.surface))
    }

    private var devicesCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Paired Macs").font(Theme.body(11.5, weight: .semibold)).foregroundColor(Theme.textPrimary)
            if server.devices.isEmpty {
                Text("None yet.").font(Theme.body(10.5)).foregroundColor(Theme.textSecondary)
            }
            ForEach(server.devices) { device in
                HStack {
                    Text(device.name).font(Theme.body(11.5)).foregroundColor(Theme.textPrimary)
                    Spacer()
                    if let seen = device.lastSeen {
                        Text(seen, style: .relative).font(Theme.body(10)).foregroundColor(Theme.textSecondary)
                    }
                    Button("Remove") { server.remove(device) }.buttonStyle(.link).font(Theme.body(10.5))
                }
            }
            if let note = server.devicesNote {
                Text(note).font(Theme.body(10.5)).foregroundColor(Theme.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var recentCard: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Recent requests").font(Theme.body(11.5, weight: .semibold)).foregroundColor(Theme.textPrimary)
            ForEach(server.recent) { item in
                HStack {
                    Text("\(item.device) · \(item.summary)").lineLimit(1)
                    Spacer()
                    Text(item.date, style: .time)
                }
                .font(Theme.body(10)).foregroundColor(Theme.textSecondary)
            }
        }
    }

    static func spaced(_ code: String) -> String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }
}

/// Server card wording (option B), pure so it is testable.
enum ServerCardCopy {
    /// `paired` is false for an Advanced address + token: never call that
    /// "paired". `needsPairing` wins over "Dictating with": the server is
    /// turning this Mac down, so it isn't dictating there.
    static func headline(name: String, enabled: Bool, underCloud: Bool,
                         paired: Bool = true, needsPairing: Bool = false) -> String {
        let state = paired ? "is paired" : "is saved"
        guard enabled else { return "\(name) \(state) but turned off" }
        if underCloud { return "\(name) \(state)" }
        return needsPairing ? "\(name) isn't taking this Mac's dictation" : "Dictating with \(name)"
    }

    static func pairingNeededDetail(name: String, keyUnreadable: Bool, fallback: Bool, paired: Bool = true) -> String {
        let cause = keyUnreadable
            ? "This Mac can't read its pairing key for \(name), so it isn't sending any audio there."
            : "\(name) turned down this Mac's last dictation: this Mac isn't paired with it."
        let terminal = paired ? "" : " If it runs the Terminal server instead, check the token under Advanced."
        let meanwhile = fallback ? " Until then, this Mac does the dictation." : " Until then, dictation fails."
        return cause + " Press Pair a new Mac on \(name), then Pair again here." + terminal + meanwhile
    }

    static func cloudNote(name: String) -> String {
        "Cloud is on, so \(name) isn't used. Switch the engine to Local to dictate with it."
    }
}

/// Which pairing request is still wanted. A reply for any other attempt,
/// or after `cancel()`, is dropped.
struct PairingAttempts {
    private(set) var current: UUID?

    mutating func begin() -> UUID {
        let id = UUID()
        current = id
        return id
    }

    mutating func cancel() { current = nil }

    func isCurrent(_ id: UUID) -> Bool { current == id }
}
