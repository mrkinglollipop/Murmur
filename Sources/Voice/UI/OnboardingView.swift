import SwiftUI
import AppKit
import AVFoundation
import ApplicationServices
import CoreGraphics

/// First-launch setup: engine (and its download, key or server), the three
/// permissions, push-to-talk key and language, then a real test dictation.
/// Shown once until the person finishes or skips; Settings can replay it.
struct OnboardingView: View {

    var onComplete: () -> Void
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var modelManager: ModelManager
    @ObservedObject var historyStore: HistoryStore
    /// True while the push-to-talk event tap is installed. Input Monitoring
    /// granted after launch only takes effect after a relaunch.
    var isHotkeyListening: () -> Bool
    var permissionOverride: PermissionSnapshot?

    init(
        onComplete: @escaping () -> Void,
        settingsStore: SettingsStore,
        modelManager: ModelManager,
        historyStore: HistoryStore,
        isHotkeyListening: @escaping () -> Bool = { true },
        initialStep: OnboardingStep = .engine,
        permissionOverride: PermissionSnapshot? = nil
    ) {
        self.onComplete = onComplete
        self.settingsStore = settingsStore
        self.modelManager = modelManager
        self.historyStore = historyStore
        self.isHotkeyListening = isHotkeyListening
        self.permissionOverride = permissionOverride
        _step = State(initialValue: initialStep)
        let serverSelected = VoiceDefaults.shared.bool(forKey: SelfHostedConnection.useKey)
        _engineKind = State(initialValue: OnboardingEngineCatalog.initialKind(
            useCloudEngine: settingsStore.useCloudEngine, serverSelected: serverSelected))
        let current = settingsStore.selectedLocalModel
        let initialModel = OnboardingEngineCatalog.initialLocalModel(
            current: current,
            currentIsChosen: current != .appleSpeech || modelManager.isDownloaded(current))
        _localModel = State(initialValue: initialModel)
        _localChoices = State(initialValue: OnboardingEngineCatalog.options(current: initialModel))
        _cloudModel = State(initialValue: CloudModel.selectableOrFallback(settingsStore.selectedCloudModel))
    }

    @State private var step: OnboardingStep
    @State private var engineKind: OnboardingEngineKind
    @State private var localModel: LocalModel
    @State private var cloudModel: CloudModel
    @State private var cloudKeyDraft = ""
    @State private var cloudCheck: CheckState = .idle
    /// Mirrors ServerConnectionView's saved on/off, which it only turns on
    /// with a valid address. (@AppStorage can't observe the dotted key.)
    @State private var serverEnabled = VoiceDefaults.shared.bool(forKey: SelfHostedConnection.useKey)
    @State private var localChoices: [OnboardingLocalOption]
    @State private var testText = ""
    /// Newest History entry when Try it opened; a newer dictation proves
    /// the whole chain worked (typing into the box does not count).
    @State private var historyBaselineID: UUID?
    @State private var askedPermissions: Set<PermissionDestination> = []
    @State private var permissionRefreshTick = 0
    @State private var permissionPollTimer: Timer?
    @FocusState private var testFieldFocused: Bool

    enum CheckState: Equatable {
        case idle
        case checking
        case ok
        case failed(String)
    }

    // MARK: Derived state

    private var permissionSnapshot: PermissionSnapshot {
        _ = permissionRefreshTick
        if let permissionOverride { return permissionOverride }
        return PermissionSnapshot(
            microphone: MicrophonePermission.isGranted(),
            accessibility: AXIsProcessTrusted(),
            inputMonitoring: InputMonitoringPermission.isGranted()
        )
    }

    private var modelStatus: OnboardingModelStatus {
        OnboardingModelStatus.make(
            kind: engineKind,
            isDownloaded: modelManager.isDownloaded(localModel),
            state: modelManager.state[localModel],
            progress: modelManager.downloadProgress[localModel]
        )
    }

    /// What to show for a download. With the Mac server chosen and local
    /// fallback on, the fallback model still downloads in the background:
    /// show that progress, but keep `modelStatus` (which gates "usable") at
    /// `.notNeeded` because the server works without it.
    private var visibleDownloadStatus: OnboardingModelStatus {
        guard engineKind == .server, SelfHostedConnection.fallbackEnabled(VoiceDefaults.shared) else {
            return modelStatus
        }
        let local = OnboardingModelStatus.make(
            kind: .local,
            isDownloaded: modelManager.isDownloaded(localModel),
            state: modelManager.state[localModel],
            progress: modelManager.downloadProgress[localModel]
        )
        if case .downloading = local { return local }
        return modelStatus
    }

    private var cloudProvider: CloudProvider { cloudModel.provider }

    private var keyLabel: String { settingsStore.activationKeyOption.hudLabel }

    private var tryItOutcome: TryItOutcome {
        TryItOutcome.make(newest: historyStore.entries.first, baselineID: historyBaselineID)
    }

    /// True only when the text actually reached the app, not merely when it was recognized.
    private var heardDictation: Bool { tryItOutcome == .inserted }

    private var needsRelaunch: Bool {
        _ = permissionRefreshTick
        return OnboardingPermissions.needsRelaunchForHotkey(
            inputMonitoringGranted: permissionSnapshot.inputMonitoring,
            hotkeyListening: isHotkeyListening()
        )
    }

    // MARK: Body

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(stepTitle)
                            .font(Theme.serifTitle(22, weight: .medium))
                            .foregroundColor(Theme.textPrimary)
                            .accessibilityAddTraits(.isHeader)
                        Text(stepSubtitle)
                            .font(Theme.body(11))
                            .foregroundColor(Theme.textSecondary)
                    }

                    Group {
                        switch step {
                        case .engine:      engineStep
                        case .permissions: permissionsStep
                        case .basics:      basicsStep
                        case .tryIt:       tryItStep
                        }
                    }
                    .transition(.opacity)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 16)
            }
            .animation(Theme.easeOutOrNil(), value: step)

            Divider().overlay(Theme.hairline)
            footer
        }
        .frame(width: 520, height: 500)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
        .onAppear {
            startPermissionPolling()
            modelManager.refreshStatus(localModel)
        }
        .onDisappear { stopPermissionPolling() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissionRefreshTick += 1
        }
    }

    private var stepTitle: String {
        if step == .tryIt, heardDictation { return "You're set" }
        return step.title
    }

    private var stepSubtitle: String {
        let position = "Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count)"
        switch step {
        case .engine:      return "\(position) · You can change this any time in Settings."
        case .permissions: return "\(position) · Each turns green as soon as you allow it."
        case .basics:      return "\(position) · Also in Settings."
        case .tryIt:       return position
        }
    }

    // MARK: Step 1 · Engine

    private var engineStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(OnboardingEngineCatalog.availableKinds) { kind in
                engineCard(kind)
            }
        }
    }

    private func engineCard(_ kind: OnboardingEngineKind) -> some View {
        let selected = engineKind == kind
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(cardTitle(kind))
                    .font(Theme.body(13, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                if kind == .local {
                    Text("Recommended")
                        .font(Theme.body(10, weight: .semibold))
                        .foregroundColor(Theme.ctaText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Theme.primary))
                }
            }
            Text(cardSubtitle(kind))
                .font(Theme.body(11))
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if selected {
                switch kind {
                case .local:  localOptions
                case .server: serverFields
                case .cloud:  cloudFields
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.cornerRadiusCard)
                .fill(selected ? Theme.primary.opacity(0.08) : Theme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cornerRadiusCard)
                .stroke(selected ? Theme.primary : Theme.hairline, lineWidth: selected ? 1.5 : 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(Theme.easeOutOrNil()) { engineKind = kind }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func cardTitle(_ kind: OnboardingEngineKind) -> String {
        switch kind {
        case .local:  return "On this Mac"
        case .server: return "My Mac server"
        case .cloud:  return "Cloud provider"
        }
    }

    private func cardSubtitle(_ kind: OnboardingEngineKind) -> String {
        switch kind {
        case .local:  return "Private and offline. The model downloads once and runs on this Mac."
        case .server: return "Use another Mac that shares Murmur. Pick it and type the 6-digit code it shows."
        case .cloud:  return "Bring your own API key. Audio is sent to the provider you pick."
        }
    }

    private var localOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ForEach(localChoices) { option in
                    let on = option.model == localModel
                    Button {
                        localModel = option.model
                        modelManager.refreshStatus(option.model)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.title)
                                .font(Theme.body(12, weight: .semibold))
                                .foregroundColor(Theme.textPrimary)
                            if option.isRecommended {
                                Text("Best for this Mac")
                                    .font(Theme.body(10, weight: .medium))
                                    .foregroundColor(Theme.primary)
                            }
                            Text(sizeLine(for: option))
                                .font(Theme.body(10.5))
                                .foregroundColor(Theme.textSecondary)
                            Text(option.subtitle)
                                .font(Theme.body(10))
                                .foregroundColor(Theme.textSecondary)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact)
                                .stroke(on ? Theme.primary : Theme.hairline, lineWidth: on ? 1.5 : 0.5)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(option.title), \(option.subtitle), \(sizeLine(for: option))"
                        + (option.isRecommended ? ", best for this Mac" : ""))
                    .accessibilityAddTraits(on ? [.isSelected] : [])
                }
            }
            if localModel.engineID == .cohere, !modelManager.isDownloaded(localModel),
               !CohereRuntime.isInstalled {
                Text(OnboardingEngineCatalog.cohereRuntimeNote)
                    .font(Theme.body(10.5))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .failed(let message) = modelStatus {
                Label("Download failed: \(message)", systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.body(11))
                    .foregroundColor(Theme.amberText)
            }
        }
    }

    private func sizeLine(for option: OnboardingLocalOption) -> String {
        if modelManager.isDownloaded(option.model) {
            return "Downloaded" + (modelManager.diskSizeDisplay(option.model).map { " · \($0)" } ?? "")
        }
        return "Download \(option.approximateSize)"
    }

    private var cloudFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Provider", selection: $cloudModel) {
                ForEach(CloudModel.selectable) { model in
                    Text(model.displayName).tag(model)
                }
            }
            .pickerStyle(.menu)
            .onChange(of: cloudModel) { _, _ in
                cloudKeyDraft = ""
                cloudCheck = .idle
            }

            if settingsStore.hasAPIKey(for: cloudProvider), cloudKeyDraft.isEmpty {
                HStack(spacing: 8) {
                    Label("\(cloudProvider.shortName) key saved", systemImage: "checkmark.circle.fill")
                        .font(Theme.body(11))
                        .foregroundColor(Theme.successGreen)
                    Spacer()
                    checkButton(state: cloudCheck) { checkCloudKey() }
                }
            } else {
                HStack(spacing: 8) {
                    SecureField("\(cloudProvider.shortName) API key", text: $cloudKeyDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(Theme.body(12))
                        .onSubmit { saveCloudKey() }
                    Button("Save") { saveCloudKey() }
                        .buttonStyle(.glass)
                        .font(Theme.body(11, weight: .medium))
                        .foregroundColor(Theme.primary)
                        .disabled(cloudKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Link("Get a \(cloudProvider.shortName) key", destination: cloudProvider.signupURL)
                    .font(Theme.body(11))
                    .foregroundColor(Theme.primary)
            }
            checkStatusLine(cloudCheck)
        }
    }

    private var serverFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            ServerConnectionView(settingsStore: settingsStore, showsSharing: false) { serverEnabled = $0 }
            if !serverEnabled {
                Text("Choose your server Mac and enter the code it shows to continue.")
                    .font(Theme.body(10.5))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 4)
    }

    private func checkButton(state: CheckState, action: @escaping () -> Void) -> some View {
        Button(state == .checking ? "Testing…" : "Test", action: action)
            .buttonStyle(.glass)
            .font(Theme.body(11, weight: .medium))
            .foregroundColor(Theme.primary)
            .disabled(state == .checking)
    }

    @ViewBuilder
    private func checkStatusLine(_ state: CheckState) -> some View {
        switch state {
        case .idle, .checking:
            EmptyView()
        case .ok:
            Label("Connected", systemImage: "checkmark.circle.fill")
                .font(Theme.body(11))
                .foregroundColor(Theme.successGreen)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.body(11))
                .foregroundColor(Theme.amberText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Step 2 · Permissions

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            permissionRow(
                title: "Input Monitoring",
                detail: "Notices when you hold your push-to-talk key, in any app.",
                systemImage: "keyboard",
                granted: permissionSnapshot.inputMonitoring,
                destination: .inputMonitoring,
                request: { InputMonitoringPermission.request() }
            )
            Divider().overlay(Theme.hairline)
            permissionRow(
                title: "Microphone",
                detail: "Listens during dictation and briefly after release to catch your last words.",
                systemImage: "mic.fill",
                granted: permissionSnapshot.microphone,
                destination: .microphone,
                request: { MicrophonePermission.request() }
            )
            Divider().overlay(Theme.hairline)
            permissionRow(
                title: "Accessibility",
                detail: "Types the text at your cursor and keeps fn from opening the emoji picker.",
                systemImage: "hand.point.up.left.fill",
                granted: permissionSnapshot.accessibility,
                destination: .accessibility,
                request: {
                    let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
                    AXIsProcessTrustedWithOptions(options)
                }
            )

            if needsRelaunch {
                restartNotice(resumeAt: .permissions)
                    .padding(.top, 10)
            }
        }
    }

    private func restartNotice(resumeAt resumeStep: OnboardingStep) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundColor(Theme.amberText)
            VStack(alignment: .leading, spacing: 6) {
                Text(restartNoticeText)
                    .font(Theme.body(12))
                    .foregroundColor(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Restart Murmur") { AppRelauncher.relaunch(resumingOnboardingAt: resumeStep) }
                    .buttonStyle(.glass)
                    .font(Theme.body(11, weight: .medium))
                    .foregroundColor(Theme.primary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).fill(Theme.amberBgSubtle))
    }

    private var restartNoticeText: String {
        if case .downloading = visibleDownloadStatus {
            return OnboardingPermissions.restartNotice(downloadResumes: localModel.engineID == .cohere)
        }
        return "macOS applies Input Monitoring after Murmur restarts."
    }

    private func permissionRow(
        title: String,
        detail: String,
        systemImage: String,
        granted: Bool,
        destination: PermissionDestination,
        request: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 14))
                .foregroundColor(Theme.primary)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.primary.opacity(0.14)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.body(13, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Text(detail)
                    .font(Theme.body(11))
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundColor(Theme.successGreen)
                    .accessibilityLabel("\(title) allowed")
            } else {
                Button("Allow") {
                    // First press shows the macOS prompt (which has its own
                    // Settings button); later presses open Settings directly.
                    if askedPermissions.contains(destination) || !canPrompt(destination) {
                        NSWorkspace.shared.open(destination.url)
                    } else {
                        askedPermissions.insert(destination)
                        request()
                    }
                    permissionRefreshTick += 1
                }
                .buttonStyle(.glass)
                .font(Theme.body(11, weight: .medium))
                .foregroundColor(Theme.primary)
                .accessibilityLabel("Allow \(title)")
            }
        }
        .padding(.vertical, 10)
    }

    private func canPrompt(_ destination: PermissionDestination) -> Bool {
        switch destination {
        case .microphone:
            // macOS prompts only while the answer is not yet known.
            return AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
        case .accessibility, .inputMonitoring:
            return true
        }
    }

    // MARK: Step 3 · Key and language

    private var basicsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Push-to-talk key")
                    .font(Theme.body(12, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Picker("Push-to-talk key", selection: $settingsStore.activationKeyOption) {
                    ForEach(ActivationKeyOption.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("Hold it to talk, let go to type. Double-tap for hands-free is in Settings.")
                    .font(Theme.body(11))
                    .foregroundColor(Theme.textSecondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Language you'll dictate in")
                    .font(Theme.body(12, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Picker("Dictation language", selection: $settingsStore.selectedLanguage) {
                    ForEach(SettingsStore.supportedLanguages, id: \.code) { lang in
                        Text(lang.name).tag(lang.code)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: 220, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Open Murmur when you log in", isOn: $settingsStore.launchAtLogin)
                Toggle("Play a sound when dictation starts and stops", isOn: $settingsStore.playDictationSound)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(Theme.body(12))
            .foregroundColor(Theme.textPrimary)
        }
    }

    // MARK: Step 4 · Try it

    private var tryItStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Click the box, hold \(keyLabel), say a sentence, then let go.")
                .font(Theme.body(13))
                .foregroundColor(Theme.textPrimary)

            ZStack(alignment: .topLeading) {
                TextEditor(text: $testText)
                    .font(Theme.body(13))
                    .scrollContentBackground(.hidden)
                    .focused($testFieldFocused)
                    .frame(height: 80)
                    .padding(6)
                if testText.isEmpty {
                    Text(modelStatus.isUsable ? "Your words appear here…" : waitingText)
                        .font(Theme.body(12))
                        .foregroundColor(Theme.textSecondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
            .background(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).fill(Color.black.opacity(0.35)))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadiusCompact).stroke(Theme.hairline, lineWidth: 0.5))
            .accessibilityLabel("Test box")

            if case .downloading(let fraction) = visibleDownloadStatus {
                ProgressView(value: fraction)
                    .tint(Theme.primary)
                Text("\(modelDisplayName) · \(visibleDownloadStatus.percentText ?? "")")
                    .font(Theme.body(11))
                    .foregroundColor(Theme.textSecondary)
            }

            if heardDictation {
                Label("Heard you. Every dictation is also saved to History.", systemImage: "checkmark.circle.fill")
                    .font(Theme.body(11))
                    .foregroundColor(Theme.successGreen)
            } else if tryItOutcome == .notInserted {
                Label("Murmur heard you but couldn't type it here. Check Accessibility in step 2. The text is on your clipboard and in History.",
                      systemImage: "exclamationmark.circle")
                    .font(Theme.body(11))
                    .foregroundColor(Theme.amberText)
            } else if tryItOutcome == .failed {
                Label("Murmur couldn't turn that into text. Try again, and check History for the saved recording.",
                      systemImage: "exclamationmark.circle")
                    .font(Theme.body(11))
                    .foregroundColor(Theme.amberText)
            } else if needsRelaunch {
                restartNotice(resumeAt: .tryIt)
            } else if !permissionSnapshot.allGranted {
                Label("Some permissions are still off, so dictation may not work yet.", systemImage: "exclamationmark.circle")
                    .font(Theme.body(11))
                    .foregroundColor(Theme.amberText)
            }
        }
        .onAppear {
            historyBaselineID = historyStore.entries.first?.id
            testFieldFocused = true
        }
    }

    private var waitingText: String {
        switch modelStatus {
        case .failed: return "The download failed. Go back to step 1 to retry."
        default:      return "Finishing the download. You can try it as soon as it's ready…"
        }
    }

    private var modelDisplayName: String {
        localChoices.first { $0.model == localModel }?.subtitle ?? localModel.displayName
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if step == .engine {
                Button("Skip") {
                    applySkipChoice()
                    completeOnboarding()
                }
                    .buttonStyle(.plain)
                    .font(Theme.body(11))
                    .foregroundColor(Theme.textSecondary)
                    .accessibilityLabel("Skip, \(OnboardingEngineValidation.skipCaption(skipKind))")
                Text(OnboardingEngineValidation.skipCaption(skipKind))
                    .font(Theme.body(10.5))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityHidden(true)
            } else {
                Button("Back") {
                    if let previous = step.previous { step = previous }
                }
                .buttonStyle(.plain)
                .font(Theme.body(12))
                .foregroundColor(Theme.textSecondary)
            }

            if step != .engine, step != .tryIt, case .downloading(let fraction) = visibleDownloadStatus {
                HStack(spacing: 6) {
                    ProgressView(value: fraction)
                        .tint(Theme.primary)
                        .frame(width: 80)
                    Text(visibleDownloadStatus.percentText ?? "")
                        .font(Theme.body(10.5))
                        .foregroundColor(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Downloading \(modelDisplayName), \(visibleDownloadStatus.percentText ?? "")")
            }

            Spacer()

            progressDots

            Spacer()

            primaryButton
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch step {
        case .engine:
            Button(OnboardingEngineValidation.primaryButtonTitle(kind: engineKind, status: modelStatus)) {
                applyEngineChoice()
                step = .permissions
            }
            .buttonStyle(.glassProminent)
            .tint(Theme.lavender)
            .font(Theme.body(12, weight: .semibold))
            .disabled(!OnboardingEngineValidation.canContinue(
                kind: engineKind,
                cloudKeyPresent: settingsStore.hasAPIKey(for: cloudProvider),
                serverEnabled: serverEnabled))
        case .permissions, .basics:
            Button("Continue") {
                if let next = step.next { step = next }
            }
            .buttonStyle(.glassProminent)
            .tint(Theme.lavender)
            .font(Theme.body(12, weight: .semibold))
        case .tryIt:
            if modelStatus.isUsable {
                Button("Get started") { completeOnboarding() }
                    .buttonStyle(.glassProminent)
                    .tint(Theme.lavender)
                    .font(Theme.body(12, weight: .semibold))
            } else {
                Button("Finish later") { completeOnboarding() }
                    .buttonStyle(.glass)
                    .font(Theme.body(12, weight: .medium))
                    .foregroundColor(Theme.textPrimary)
                    .help("Closes setup. The download keeps going.")
            }
        }
    }

    private var progressDots: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingStep.allCases, id: \.rawValue) { item in
                Circle()
                    .fill(item == step ? Theme.primary : Theme.hairline)
                    .frame(width: 6, height: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count)")
    }

    // MARK: Actions

    private func applyEngineChoice() {
        switch engineKind {
        case .local:
            turnOffServer()
            // Pick the model first so leaving Cloud fetches this one, not
            // the previously stored model. didSet persists, applies and
            // starts the download if needed.
            settingsStore.selectedLocalModel = localModel
            settingsStore.useCloudEngine = false
        case .cloud:
            turnOffServer()
            settingsStore.selectedCloudModel = cloudModel
            settingsStore.useCloudEngine = true
        case .server:
            // ServerConnectionView already saved address, token and fallback.
            // The local model is the fallback when the server is unreachable.
            if SelfHostedConnection.fallbackEnabled(VoiceDefaults.shared) {
                settingsStore.selectedLocalModel = localModel
            }
            settingsStore.useCloudEngine = false
            settingsStore.applySelfHostedSettings()
        }
    }

    /// The engine Skip saves (see `OnboardingEngineValidation.skipKind`).
    private var skipKind: OnboardingEngineKind {
        OnboardingEngineValidation.skipKind(
            selected: engineKind,
            cloudKeyPresent: settingsStore.hasAPIKey(for: cloudProvider),
            serverEnabled: serverEnabled)
    }

    /// Skip saves the highlighted card when it works as is, else On this
    /// Mac, so an older Cloud choice can't survive "On this Mac" being
    /// highlighted. Unlike Continue it never picks a model; leaving an
    /// older Cloud choice fetches the stored local model, as the next
    /// launch would anyway.
    private func applySkipChoice() {
        switch skipKind {
        case .local:
            turnOffServer()
            settingsStore.useCloudEngine = false
        case .cloud:
            turnOffServer()
            settingsStore.selectedCloudModel = cloudModel
            settingsStore.useCloudEngine = true
        case .server:
            settingsStore.useCloudEngine = false
            settingsStore.applySelfHostedSettings()
        }
    }

    /// Onboarding picks one engine, so local or cloud turns the server off.
    private func turnOffServer() {
        let defaults = VoiceDefaults.shared
        guard defaults.bool(forKey: SelfHostedConnection.useKey) else { return }
        defaults.set(false, forKey: SelfHostedConnection.useKey)
        serverEnabled = false
        settingsStore.applySelfHostedSettings()
        NotificationCenter.default.post(name: .murmurServerSettingsChanged, object: nil)
    }

    private func saveCloudKey() {
        let key = cloudKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        if settingsStore.saveAPIKey(key, for: cloudProvider) {
            cloudKeyDraft = ""
            checkCloudKey()
        } else {
            cloudCheck = .failed("Couldn't save the key to the Keychain.")
        }
    }

    private func checkCloudKey() {
        cloudCheck = .checking
        let provider = cloudProvider
        Task { @MainActor in
            switch await settingsStore.checkProvider(provider) {
            case .ok:                 cloudCheck = .ok
            case .noKey:              cloudCheck = .failed("No key saved yet.")
            case .rejected:           cloudCheck = .failed("\(provider.shortName) refused this key. Check it and your billing.")
            case .failed(let reason): cloudCheck = .failed(reason)
            }
        }
    }

    private func startPermissionPolling() {
        stopPermissionPolling()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            permissionRefreshTick += 1
        }
    }

    private func stopPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    private func completeOnboarding() {
        VoiceDefaults.shared.set(true, forKey: OnboardingStore.completeKey)
        OnboardingStore.clearResumeStep()
        onComplete()
    }
}

// MARK: - Relaunch

/// Restarts Murmur so a newly granted Input Monitoring permission takes
/// effect, optionally reopening onboarding at a given step.
enum AppRelauncher {
    /// Runs before the new copy launches, so it never scans a half-written
    /// model folder. `AppDelegate` sets it to abandon in-flight downloads.
    @MainActor static var prepareForRelaunch: (() -> Void)?
    /// True when `prepareForRelaunch` cancelled a model download. If the new
    /// copy then fails to open, the person is told to restart it.
    @MainActor static var droppedDownloads = false

    @MainActor
    static func relaunch(resumingOnboardingAt step: OnboardingStep? = nil) {
        if let step {
            OnboardingStore.setResumeStep(step)
        }
        prepareForRelaunch?()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            Task { @MainActor in
                guard let error else {
                    NSApp.terminate(nil)
                    return
                }
                OnboardingStore.clearResumeStep()
                let alert = NSAlert()
                alert.messageText = "Murmur couldn't restart itself"
                var detail = "Quit Murmur and open it again. (\(error.localizedDescription))"
                if droppedDownloads {
                    detail += " The model download was stopped; start it again from onboarding or Settings."
                    droppedDownloads = false
                }
                alert.informativeText = detail
                alert.runModal()
            }
        }
    }
}

// MARK: - Permission helpers

enum OnboardingStore {
    static let completeKey = "voice.onboardingComplete"

    static let resumeStepKey = "voice.onboardingResumeStep"

    static var isComplete: Bool {
        VoiceDefaults.shared.bool(forKey: completeKey)
    }

    /// Step to reopen at after a permission relaunch, if any.
    static var resumeStep: OnboardingStep? {
        guard VoiceDefaults.shared.object(forKey: resumeStepKey) != nil else { return nil }
        return OnboardingStep(rawValue: VoiceDefaults.shared.integer(forKey: resumeStepKey))
    }

    static func setResumeStep(_ step: OnboardingStep) {
        VoiceDefaults.shared.set(step.rawValue, forKey: resumeStepKey)
    }

    static func clearResumeStep() {
        VoiceDefaults.shared.removeObject(forKey: resumeStepKey)
    }
}

enum PermissionDestination: CaseIterable {
    case microphone
    case accessibility
    case inputMonitoring

    var title: String {
        switch self {
        case .microphone: return "Microphone"
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        }
    }

    var url: URL {
        switch self {
        case .microphone: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        case .accessibility: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        case .inputMonitoring: return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
        }
    }
}

struct PermissionSnapshot {
    let microphone: Bool
    let accessibility: Bool
    let inputMonitoring: Bool

    var allGranted: Bool { microphone && accessibility && inputMonitoring }

    var missing: [PermissionDestination] {
        [
            microphone ? nil : .microphone,
            accessibility ? nil : .accessibility,
            inputMonitoring ? nil : .inputMonitoring
        ].compactMap { $0 }
    }
}

enum MicrophonePermission {
    static func isGranted() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func request() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }
}

enum InputMonitoringPermission {
    static func isGranted() -> Bool {
        CGPreflightListenEventAccess()
    }

    static func request() {
        CGRequestListenEventAccess()
    }
}

/// Keep the first-run hint aligned with Settings and the menu bar.
struct DictationEngineStatus: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var models: ModelManager

    var body: some View {
        let model = settings.selectedLocalModel
        Group {
            if settings.engineRoute != .thisMac {
                Text(settings.engineRouteStatus().sentence)
            } else {
                switch OnboardingModelStatus.make(
                    kind: .local, isDownloaded: models.isDownloaded(model),
                    state: models.state[model], progress: models.downloadProgress[model]
                ) {
                case .downloading(let progress):
                    Label("Downloading \(model.displayName) · \(Int(progress * 100))%", systemImage: "arrow.down.circle")
                case .failed:
                    Label("Download failed. Retry in Settings → Engine.", systemImage: "exclamationmark.circle")
                        .foregroundColor(Theme.amberText)
                case .notStarted:
                    Label("Set up \(model.displayName) in Settings → Engine.", systemImage: "arrow.down.circle")
                case .ready, .notNeeded:
                    Label("\(model.displayName) on this Mac", systemImage: "checkmark.circle")
                }
            }
        }
        .font(Theme.body(12))
        .foregroundColor(Theme.textSecondary)
    }
}
