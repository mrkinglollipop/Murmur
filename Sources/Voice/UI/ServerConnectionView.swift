import SwiftUI

/// Address, token, Test and on/off for the user's Murmur server (`server/README.md`).
/// One view shared by Settings and onboarding; it reads and writes the same
/// defaults keys and Keychain account the engine uses (`SelfHostedConnection`).
struct ServerConnectionView: View {
    @ObservedObject var settingsStore: SettingsStore
    /// Called with the saved on/off after each change (onboarding gates
    /// Continue on it).
    var onEnabledChange: ((Bool) -> Void)? = nil

    private enum Check: Equatable { case idle, testing, ok, failed(String) }

    @State private var enabled = VoiceDefaults.shared.bool(forKey: SelfHostedConnection.useKey)
    @State private var address = VoiceDefaults.shared.string(forKey: SelfHostedConnection.addressKey) ?? ""
    @State private var token = KeychainStore().key(for: SelfHostedConnection.tokenAccount) ?? ""
    @State private var fallback = SelfHostedConnection.fallbackEnabled(VoiceDefaults.shared)
    @State private var check: Check = .idle
    @State private var testTask: Task<Void, Never>?
    @State private var savedToken = KeychainStore().key(for: SelfHostedConnection.tokenAccount) ?? ""

    private var config: SelfHostedConfig? { SelfHostedConfig.parse(address: address, token: token) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Use my Mac server for dictation", isOn: $enabled)
                .toggleStyle(.switch)
                .font(Theme.body(12))
                .foregroundColor(Theme.textPrimary)
                .disabled(config == nil)

            TextField("Address, e.g. mac-mini.local:8790", text: $address)
                .textFieldStyle(.roundedBorder)
            SecureField("Token", text: $token)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 10) {
                Button("Test") { runTest() }
                    .disabled(config == nil || check == .testing)
                switch check {
                case .idle: EmptyView()
                case .testing: Text("Testing…").font(Theme.body(11)).foregroundColor(Theme.textSecondary)
                case .ok: Text("Connected").font(Theme.body(11)).foregroundColor(Theme.textPrimary)
                case .failed(let why): Text(why).font(Theme.body(11)).foregroundColor(Theme.textSecondary)
                }
            }

            Toggle("If the server is unreachable, use the local model", isOn: $fallback)
                .toggleStyle(.switch)
                .font(Theme.body(12))
                .foregroundColor(Theme.textPrimary)

            Text("The token is stored in your macOS Keychain. Plain http works on your home network and over Tailscale (names ending in ts.net, or the 100.x address); use https anywhere else. The first Test asks macOS for Local Network access: allow it. Setup: server/README.md in the Murmur repository.")
                .font(Theme.body(10))
                .foregroundColor(Theme.textSecondary)
        }
        .onChange(of: enabled) { _, _ in persist() }
        .onChange(of: address) { _, _ in testTask?.cancel(); check = .idle; persist() }
        .onChange(of: token) { _, _ in testTask?.cancel(); check = .idle; persist() }
        .onChange(of: fallback) { _, _ in persist() }
    }

    private func persist() {
        let defaults = VoiceDefaults.shared
        if let config { defaults.set(config.baseURL.absoluteString, forKey: SelfHostedConnection.addressKey) }
        defaults.set(enabled && config != nil, forKey: SelfHostedConnection.useKey)
        defaults.set(fallback, forKey: SelfHostedConnection.fallbackKey)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != savedToken {
            KeychainStore().setKey(trimmed, for: SelfHostedConnection.tokenAccount)
            savedToken = trimmed
        }
        settingsStore.applySelfHostedSettings()
        NotificationCenter.default.post(name: .murmurServerSettingsChanged, object: nil)
        onEnabledChange?(enabled && config != nil)
    }

    private func runTest() {
        guard let config else { return }
        check = .testing
        testTask?.cancel()
        testTask = Task {
            do {
                try await SelfHostedTranscriptionService(config: config).checkConnection()
                if !Task.isCancelled { check = .ok }
            } catch {
                if !Task.isCancelled { check = .failed(error.localizedDescription) }
            }
        }
    }
}
