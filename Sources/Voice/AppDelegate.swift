import AppKit
import Combine
import SwiftUI
import Sparkle

/// `@MainActor`: every callback on `NSApplicationDelegate` fires on main, and
/// this type now constructs/holds `@MainActor`-isolated stores
/// (`SettingsStore`, `ModelManager`) as stored properties — annotating the
/// whole delegate keeps that consistent instead of sprinkling `MainActor.run`.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {

    private var statusItem: NSStatusItem?
    var menuBarButton: NSStatusBarButton?
    var scheduleMenuBarErrorBadgeExpiry: (@escaping () -> Void) -> Void = { expiry in
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: expiry)
    }
    private var activationController: ActivationController?
    private var hotkeyController: HotkeyController?
    private var quitShortcutMonitor: Any?
    private var updaterController: SPUStandardUpdaterController?
    private var onboardingWindow: NSWindow?
    private var isDictationPaused = false

    /// True while the menu-bar error badge (`mic.badge.xmark`) is showing —
    /// guards `resetMenuBarIconToIdle()` from clobbering it early.
    private var isShowingMenuBarErrorBadge = false
    private var menuBarErrorBadgeGeneration = 0

    /// The selected cloud provider's billing/auth refusal, if any (plan 034).
    /// While set, the menu-bar badge stays on with no expiry and the status
    /// menu gains an "Open billing…" item at the top.
    private(set) var outageNotice: ProviderNotice?
    private var providerHealthObserver: NSObjectProtocol?

    // MARK: - Main window + UI stores

    private let historyStore = HistoryStore()
    private let dictionaryStore = DictionaryStore()
    private let correctionsLog = CorrectionsLog()
    private let snippetsStore = SnippetsStore()
    private let styleStore = StyleStore()
    private let transformsStore = TransformsStore()
    private let scratchpadStore = ScratchpadStore()
    /// Clipboard manager. Construction reads nothing from disk (`loadOnInit:
    /// false`); `activate()` loads history and does the Keychain and disk work,
    /// off the launch path, and only when the user has turned history on.
    private let clipboardStore = ClipboardStore(loadOnInit: false)
    private lazy var clipboardWatcher = ClipboardWatcher(store: clipboardStore)
    private var clipboardSettingCancellable: AnyCancellable?
    private var modelDownloadMenuCancellable: AnyCancellable?
    private var modelDownloadMenuTitle: String?
    /// Set when a dictation fell back from the Mac server to this Mac;
    /// cleared when the server answers again.
    private var serverFallbackMenuTitle: String?
    /// "Engine: My Mac server (Mac mini)": where the next dictation goes.
    private var engineMenuTitle: String?
    private var engineRouteObserver: NSObjectProtocol?
    /// "Sharing this Mac · 1 paired" and, while pairing is open, the code.
    private var shareMenuTitles: [String] = []
    private var shareMenuCancellable: AnyCancellable?
    /// Looks for the paired server briefly after a fallback, in case it moved.
    private let serverFinder = MurmurServerBrowser()
    private var serverFinderStop: Task<Void, Never>?
    private var serverFallbackObservers: [NSObjectProtocol] = []
    private let settingsStore = SettingsStore()
    private let correctionWatcher = CorrectionWatcher()
    private let learnToast = LearnToastHUD()
    private var learnEventsCoordinator: LearnEventsCoordinator?

    /// Owns per-model download/storage state. `@MainActor`-isolated, so it's
    /// constructed lazily from `applicationDidFinishLaunching` (guaranteed
    /// main-thread) rather than as a stored-property initializer.
    private var modelManager: ModelManager!

    /// Lazily constructed so the window (and its SwiftUI hierarchy) is only
    /// built once, on first need — not at every Dock-icon click. First
    /// accessed from `openMainWindow()`, which runs after `modelManager` is
    /// assigned in `applicationDidFinishLaunching`, so the force-unwrap here
    /// is safe.
    private lazy var mainWindowController = MainWindowController(
        historyStore: historyStore,
        dictionaryStore: dictionaryStore,
        snippetsStore: snippetsStore,
        styleStore: styleStore,
        transformsStore: transformsStore,
        scratchpadStore: scratchpadStore,
        clipboardStore: clipboardStore,
        settingsStore: settingsStore,
        modelManager: modelManager,
        transformCredentialsProvider: { [weak settingsStore] in
            settingsStore?.transformCredentials() ?? .unavailable
        },
        asrEngineSelector: { [weak self] in self?.activationController?.audioRecorder.asrSelector },
        onReplayOnboarding: { [weak self] in self?.replayOnboarding() },
        isHotkeyListening: { [weak self] in self?.activationController?.isListening ?? false }
    )

    /// AppKit's stock handler for the `quit` Apple event refuses (reply -128,
    /// "User canceled") while an app-modal `NSAlert.runModal()` or an attached
    /// sheet is up, so `osascript … to quit` (install-local.sh) could never
    /// replace a running app. Own the event: dismiss modal state, then
    /// terminate. Must be installed before `finishLaunching` completes.
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard !Self.isQuitHandlerInstalled else { return }
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleQuitAppleEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEQuitApplication)
        )
        Self.isQuitHandlerInstalled = true
    }

    private static var isQuitHandlerInstalled = false

    private enum QuitState { case idle, preparing(sheetDeadline: TimeInterval), ready }
    private var quitState = QuitState.idle

    @objc private func handleQuitAppleEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent reply: NSAppleEventDescriptor
    ) {
        requestQuit(nil)
    }

    @objc private func requestQuit(_ sender: Any?) {
        guard case .idle = quitState else { return }
        quitState = .preparing(sheetDeadline: ProcessInfo.processInfo.systemUptime + 2)
        QuitRequest.dismissBlockingUI()
        // Keep AppKit in its normal event loop until stop, transcription and
        // History can run. Returning .terminateLater would start a modal loop.
        if let recorder = activationController?.audioRecorder, recorder.hasTakeInFlight {
            recorder.stopRecording()
        }
        waitForTakeToFinish {
            self.quitState = .ready
            NSApp.terminate(nil)
            // AppKit can still refuse (for example an unrelated system dialog).
            // A later Quit must perform its own recording check.
            self.quitState = .idle
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch quitState {
        case .ready: return .terminateNow
        case .preparing: return .terminateCancel
        case .idle:
            guard activationController?.audioRecorder.hasTakeInFlight == true else {
                return .terminateNow
            }
            requestQuit(sender)
            return .terminateCancel
        }
    }

    /// Sparkle: hold the relaunch until the current take is saved.
    nonisolated func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        MainActor.assumeIsolated {
            guard let recorder = activationController?.audioRecorder, recorder.hasTakeInFlight else {
                return false
            }
            recorder.stopRecording()
            waitForTakeToFinish { installHandler() }
            return true
        }
    }

    /// Polls until no take is in flight (or `TakeQuitGate.timeout` passes),
    /// then runs every queued completion once on main. The first check is
    /// deferred a turn so the stop requested by quit can finish settling.
    /// Quit and update requests that overlap share one wait.
    private func waitForTakeToFinish(_ completion: @escaping () -> Void) {
        takeWaitCompletions.append(completion)
        guard !isWaitingForTake else { return }
        isWaitingForTake = true
        let start = ProcessInfo.processInfo.systemUptime
        var limit = TakeQuitGate.timeout
        func poll() {
            let now = ProcessInfo.processInfo.systemUptime
            let busy = activationController?.audioRecorder.hasTakeInFlight ?? false
            // Preserve room for cleanup and saving after the worker finishes.
            limit = max(limit, TakeQuitGate.waitLimit(decodeBudget: CohereEngine.pendingDecodes.longest))
            // Ending a SwiftUI sheet updates its binding and the window on
            // different turns. Recheck the recording on that last turn too.
            let waitingOnSheet: Bool
            if case let .preparing(sheetDeadline) = quitState {
                waitingOnSheet = now < sheetDeadline && QuitRequest.hasBlockingUI
            } else {
                waitingOnSheet = false
            }
            if TakeQuitGate.shouldKeepWaiting(takeInFlight: busy,
                    elapsed: now - start, limit: limit) || waitingOnSheet {
                DispatchQueue.main.asyncAfter(deadline: .now() + TakeQuitGate.pollInterval) {
                    MainActor.assumeIsolated { poll() }
                }
            } else {
                let done = takeWaitCompletions
                takeWaitCompletions = []
                isWaitingForTake = false
                done.forEach { $0() }
            }
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { poll() } }
    }

    private var takeWaitCompletions: [() -> Void] = []
    private var isWaitingForTake = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        FontRegistrar.registerBundledFonts()
        RealWordLexicon.warmUp()
        VoicePaths.prepareApplicationSupportVoiceDirectory()
        CorrectionsLog.liveInstance = correctionsLog

        if SparkleSupport.isEnabled {
            updaterController = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: self,
                userDriverDelegate: nil
            )
        }

        setupMainMenu()
        // Broken seal silently greys Sparkle and breaks AX/injection — scream once.
        if SparkleSupport.status == .brokenSignature {
            presentBrokenSignatureAlert()
        }
        setupMenuBar()
        // ModelManager init also starts the background cleanup of the
        // removed Whisper engine's model files.
        modelManager = ModelManager()
        AppRelauncher.prepareForRelaunch = { [weak self] in
            AppRelauncher.droppedDownloads = self?.modelManager?.abandonInFlightDownloads() ?? false
        }

        // Clipboard history is opt-in (default off). While off, nothing is
        // activated (no Keychain or disk work) and nothing is watched. The
        // publisher replays the stored value, so this also applies at launch.
        // A local model download keeps going after onboarding closes; show
        // it in the menu-bar menu so it is never invisible.
        modelDownloadMenuCancellable = modelManager.$downloadProgress
            .combineLatest(modelManager.$state)
            .map { progress, state in Self.modelDownloadMenuTitle(progress: progress, state: state) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] title in
                self?.modelDownloadMenuTitle = title
                self?.rebuildStatusMenu()
            }

        // A server that turned this Mac down before the last quit still does:
        // say so from launch, not only after the next dictation.
        serverFallbackMenuTitle = Self.launchServerMenuTitle(VoiceDefaults.shared)
        serverFallbackObservers = [
            NotificationCenter.default.addObserver(forName: .murmurServerFellBack, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let started = note.userInfo?[Notification.fellBackRequestStartedKey] as? TimeInterval
                    let needsRepair = note.userInfo?[Notification.fellBackNeedsRepairKey] as? Bool == true
                    self.activationController?.audioRecorder.hud.noteServerFellBack(requestStarted: started,
                                                                                    needsPairing: needsRepair)
                    self.serverFallbackMenuTitle = needsRepair ? Self.serverRepairMenuLine : Self.serverFallbackMenuLine
                    self.rebuildStatusMenu()
                    self.lookForMovedServer()
                }
            },
            NotificationCenter.default.addObserver(forName: .murmurServerAnswered, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.clearServerFallbackMenuLine() }
            },
            // New server settings start fresh (and switching it off hides the
            // line), except that a refusal stands until pairing clears it.
            NotificationCenter.default.addObserver(forName: .murmurServerSettingsChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let title = Self.launchServerMenuTitle(VoiceDefaults.shared)
                    guard title != self.serverFallbackMenuTitle else { return }
                    self.serverFallbackMenuTitle = title
                    self.rebuildStatusMenu()
                }
            },
        ]

        serverFallbackObservers.append(
            // A dictation (fallback on or off) or Check connection found the
            // server refusing this Mac, or accepting it again: the engine
            // line and the re-pairing line follow at once.
            NotificationCenter.default.addObserver(forName: .murmurServerRefusalChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let title = Self.refusalMenuTitle(current: self.serverFallbackMenuTitle, defaults: VoiceDefaults.shared)
                    if title != self.serverFallbackMenuTitle {
                        self.serverFallbackMenuTitle = title
                        self.rebuildStatusMenu()
                    }
                    self.refreshEngineMenuLine()
                }
            })
        serverFallbackObservers.append(
            // The paired server moved (new port or host): use the new address.
            NotificationCenter.default.addObserver(forName: .murmurServerAddressFollowed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.settingsStore.applySelfHostedSettings() }
            })

        // Share this Mac: start serving if it was on, and show its state in the menu.
        let share = MacShareServer.shared
        shareMenuCancellable = share.$status
            .combineLatest(share.$devices, share.$pairing)
            .map { status, devices, pairing in Self.shareMenuTitles(status: status, pairedCount: devices.count, pairing: pairing) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] titles in
                self?.shareMenuTitles = titles
                self?.rebuildStatusMenu()
            }
        share.startIfEnabled()

        clipboardSettingCancellable = settingsStore.$clipboardHistoryEnabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                self?.clipboardWatcher.setCaptureEnabled(enabled)
            }

        activationController = ActivationController()
        activationController?.useToggleLockProvider = { [weak self] in
            self?.settingsStore.useToggleLock ?? false
        }
        activationController?.voiceEditEnabledProvider = { [weak self] in
            self?.settingsStore.voiceEditSelectedText ?? true
        }
        // Missing Input Monitoring: first-run onboarding covers it (with a
        // Restart button); after onboarding, a notice that never quits.
        activationController?.shouldShowInputMonitoringAlert = { OnboardingStore.isComplete }
        activationController?.start()

        hotkeyController = HotkeyController()
        hotkeyController?.transformProvider = { [weak self] in
            guard let self else { return nil }
            if let id = self.transformsStore.autoRunTransformID {
                return self.transformsStore.transform(withID: id)
            }
            return self.transformsStore.transforms.first
        }
        hotkeyController?.lastDictationProvider = { [weak self] in
            self?.historyStore.lastSuccessfulTranscript?.text
        }
        hotkeyController?.transformCredentialsProvider = { [weak self] in
            self?.settingsStore.transformCredentials() ?? .unavailable
        }
        hotkeyController?.onResult = { [weak self] outcome in
            switch outcome {
            case .copiedToClipboard:
                self?.activationController?.audioRecorder.hud.showClipboardFlashThenHide()
            case .failed(let message):
                self?.activationController?.audioRecorder.hud.showError(message)
            }
        }
        hotkeyController?.start()

        // Wire the settings store to the live activation/ASR components so
        // Settings changes apply immediately, then push any persisted
        // settings onto them (they otherwise start with hardcoded defaults).
        // This single `asrEngineSelector` wire-up covers BOTH the local model
        // (selectedModel) and the cloud engine hooks (cloudModel +
        // apiKeyProvider, applied via SettingsStore.applyCloudSettings()) —
        // applyOnLaunch() below pushes all of it onto the live selector in
        // one pass, so cloud state (Keychain-backed key lookup + persisted
        // Local/Cloud toggle) is live from first launch, not just after a
        // Settings change.
        settingsStore.activationController = activationController
        settingsStore.asrEngineSelector = activationController?.audioRecorder.asrSelector
        settingsStore.audioRecorder = activationController?.audioRecorder
        settingsStore.microphoneDeviceProvider = { AudioRecorder.availableInputDevices() }
        settingsStore.modelManager = modelManager
        // History must be wired before applyOnLaunch so budget prune can
        // protect failed-retry audio paths (empty keep list = data loss).
        settingsStore.historyStore = historyStore

        // Keep failed-history audio when pruning the retention ring.
        // Snapshot only — never mutate HistoryStore from the audio IO queue.
        activationController?.audioRecorder.protectedAudioPathsProvider = { [weak self] in
            self?.historyStore.protectedAudioPathsSnapshot() ?? []
        }
        activationController?.audioRecorder.recordingBudgetBytesProvider = { [weak self] in
            self?.settingsStore.recordingBudgetBytes
                ?? Int64(RecordingRetention.defaultBudgetMB) * 1024 * 1024
        }
        activationController?.audioRecorder.preferredInputDeviceUIDProvider = { [weak self] in
            self?.settingsStore.preferredInputDeviceUID
        }
        activationController?.audioRecorder.excludedInputDeviceUIDsProvider = { [weak self] in
            self?.settingsStore.excludedInputDeviceUIDs ?? []
        }

        settingsStore.applyOnLaunch()

        // Style profile is pushed the same way as the cleanup settings above —
        // it's an instruction the cleanup LLM consumes, not a separate pass,
        // so it rides the same `asrEngineSelector` wire.
        styleStore.asrEngineSelector = activationController?.audioRecorder.asrSelector
        styleStore.applyOnLaunch()

        transformsStore.asrEngineSelector = activationController?.audioRecorder.asrSelector
        transformsStore.applyOnLaunch()

        activationController?.audioRecorder.asrSelector.transformCredentialsProvider = { [weak settingsStore] in
            settingsStore?.transformCredentials() ?? .unavailable
        }

        activationController?.audioRecorder.asrSelector.onRecordingStart = { [weak self] in
            self?.refreshProviderNotice()
            self?.styleStore.applyStyleForFrontmostApp()
            self?.correctionWatcher.endWatchForNewRecording()
        }

        activationController?.audioRecorder.asrSelector.onInterimTranscript = { [weak self] text in
            self?.activationController?.audioRecorder.hud.showInterimText(text)
        }

        // Wire transcription completion into History + Dictionary so every
        // transcript is captured (and corrected) before/regardless of
        // injection outcome. See ASREngineSelector.onTranscription.
        activationController?.audioRecorder.asrSelector.onTranscription = { [weak self] text, engineID in
            guard let self = self else { return (text, []) }
            return self.dictionaryStore.correct(text)
        }
        activationController?.audioRecorder.asrSelector.onCorrectionsRecorded = { [weak self] records in
            guard let self = self else { return }
            self.correctionsLog.append(records)
            self.activationController?.audioRecorder.hud.setPendingCorrectionCount(records.count)
        }
        activationController?.audioRecorder.asrSelector.onSnippetExpand = { [weak self] text in
            guard let self = self else { return text }
            return self.snippetsStore.expand(text)
        }
        activationController?.audioRecorder.asrSelector.onTextInserted = { [weak self] delivered in
            self?.correctionWatcher.beginWatch(deliveredText: delivered)
        }

        correctionWatcher.onLearn = { [weak self] oldText, newText in
            _ = self?.dictionaryStore.learn(from: oldText, to: newText, userInitiated: false)
        }
        settingsStore.correctionWatcher = correctionWatcher
        correctionWatcher.isEnabled = settingsStore.learnFromInlineCorrections

        wireLearnToast()

        // Feeds the learned dictionary's canonical terms into ElevenLabs'
        // `keyterms` vocabulary bias (plan 014) — read fresh on every
        // streaming-session build so newly-learned terms apply immediately,
        // with no separate cache/invalidation to keep in sync.
        activationController?.audioRecorder.asrSelector.keytermsProvider = { [weak self] in
            guard let self = self else { return [] }
            return ElevenLabsRealtimeTranscriber.selectKeyterms(from: self.dictionaryStore.activeEntries)
        }
        activationController?.audioRecorder.asrSelector.geminiVocabularyProvider = { [weak self] in
            guard let self = self else { return [] }
            return GeminiLiveTranscriber.selectVocabulary(from: self.dictionaryStore.activeEntries)
        }
        activationController?.audioRecorder.asrSelector.museKeywordsProvider = { [weak self] in
            guard let self = self else { return [] }
            return MuseLiveTranscriber.selectKeywords(from: self.dictionaryStore.activeEntries)
        }
        activationController?.audioRecorder.asrSelector.capitalizedDictionaryTermsProvider = { [weak self] in
            guard let self = self else { return [] }
            return Set(
                self.dictionaryStore.activeEntries
                    .map(\.term)
                    .filter { term in
                        guard let first = term.first else { return false }
                        return first.isLetter && first.isUppercase
                    }
            )
        }
        activationController?.audioRecorder.asrSelector.onTranscriptionLogged = { [weak self] text, engineID, injected, audioPath, failed, replaceEntryID in
            self?.historyStore.append(
                text: text,
                engine: engineID,
                injected: injected,
                audioPath: audioPath,
                failed: failed,
                replaceEntryID: replaceEntryID
            )
        }
        activationController?.audioRecorder.asrSelector.onVoiceEditLogged = { [weak self] result, instruction, engineID, injected, savedWithoutInsertion in
            self?.historyStore.append(
                text: result,
                engine: engineID,
                injected: injected,
                savedWithoutInsertion: savedWithoutInsertion,
                kind: .edit,
                instruction: instruction
            )
        }
        activationController?.audioRecorder.asrSelector.onAbandonedHoldSaved = { [weak self] text, engineID, audioPath in
            self?.historyStore.append(
                text: text,
                engine: engineID,
                injected: false,
                audioPath: audioPath,
                savedWithoutInsertion: true
            )
        }

        wireFailureReporting()
        wireHUDMenuBarSync()
        wireProviderHealth()

        // Subtle start/stop feedback sound, gated on the persisted Settings
        // toggle — read fresh on every call rather than pushed once, so a
        // live Settings change takes effect on the very next recording.
        activationController?.audioRecorder.playDictationSoundProvider = { [weak self] in
            self?.settingsStore.playDictationSound ?? false
        }
        activationController?.audioRecorder.allowLastResortInputFallbackProvider = { [weak self] in
            self?.settingsStore.allowLastResortInputFallback ?? false
        }
        activationController?.audioRecorder.voiceIsolationProvider = { [weak self] in
            self?.settingsStore.voiceIsolation ?? false
        }

        activationController?.audioRecorder.activationKeyLabelProvider = { [weak self] in
            self?.settingsStore.activationKeyOption.hudLabel ?? "fn"
        }

        // Pre-warm the selected local model in the background so the first
        // dictation after launch isn't blocked on a ~3s cold CoreML load.
        // No-op in cloud mode. Runs after applyOnLaunch (cloudModel/selectedModel
        // are set) so it warms the model that will actually be used.
        activationController?.audioRecorder.asrSelector.prewarmSelectedModelIfLocal()

        if !OnboardingStore.isComplete {
            showOnboarding()
        } else {
            openMainWindow()
        }
    }

    /// Orphan files under Contents/ (e.g. merge-install `*.bak`) invalidate the
    /// sealed signature. Updates stay grey and Accessibility often stops
    /// trusting the binary until a clean reinstall.
    private func presentBrokenSignatureAlert() {
        let alert = NSAlert()
        alert.messageText = "Murmur’s app signature is broken"
        alert.informativeText = """
            Extra files were left inside the app bundle (usually from a merge \
            install). Until you reinstall cleanly, Check for Updates stays \
            disabled and text injection can fail.

            Fix: quit Murmur, then run:
            bash scripts/install-local.sh
            """
        alert.alertStyle = .critical
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Window management

    /// Shows (or refocuses) the main window. Called on launch, on Dock icon
    /// click (via `applicationShouldHandleReopen`), and from the "Open Murmur"
    /// menu-bar item.
    private func openMainWindow() {
        mainWindowController.showAndFocus()
    }

    /// Clicking the Dock icon (app running, no visible windows) reopens the
    /// main window instead of doing nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openMainWindow()
        }
        return true
    }

    /// Closing the window (red button) just hides it — the app keeps running
    /// for global dictation via the menu-bar item / fn tap. Reopen via Dock
    /// click. Cmd-Q / Dock → Quit still fully quit (unaffected by this).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let quitShortcutMonitor { NSEvent.removeMonitor(quitShortcutMonitor) }
        // A busy or hung Cohere worker must not outlive the app.
        CohereWorker.shared.terminateForAppExit()
        modelManager?.abandonInFlightDownloads()
        clipboardWatcher.stop()
        clipboardStore.flush()
        historyStore.flush()
        dictionaryStore.flush()
        correctionsLog.flush()
        snippetsStore.flush()
        transformsStore.flush()
        scratchpadStore.flush()
    }

    // MARK: - Main Menu

    /// A nib-less AppKit app has no main menu by default, so standard shortcuts
    /// like Cmd-Q don't work. Build a minimal application menu with a Quit item
    /// so the app behaves like a normal Dock app: Cmd-Q (and Dock → Quit) fully
    /// exit it.
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "About Murmur",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(
            withTitle: "Settings…",
            action: #selector(openSettingsMenuItemClicked),
            keyEquivalent: ","
        ).target = self
        appMenu.addItem(NSMenuItem.separator())
        let updatesEnabled = SparkleSupport.isEnabled && updaterController != nil
        let updateTitle =
            SparkleSupport.status == .brokenSignature
            ? "Check for Updates… (signature broken)"
            : "Check for Updates…"
        let updateItem = appMenu.addItem(
            withTitle: updateTitle,
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        updateItem.target = updaterController
        updateItem.isEnabled = updatesEnabled
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(
            withTitle: "Quit Murmur",
            action: #selector(requestQuit(_:)),
            keyEquivalent: "q"
        ).target = self
        appMenuItem.submenu = appMenu

        // Standard Edit menu. A nib-less AppKit app has NO Edit menu by
        // default, and the Cut/Copy/Paste/Select-All keyboard shortcuts are
        // dispatched THROUGH those menu items (nil-target actions routed to the
        // first responder). Without them, Cmd-C/V/X/A do nothing in any text
        // field — e.g. pasting an API key into Settings.
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: Selector(("cut:")), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: Selector(("copy:")), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: Selector(("paste:")), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: Selector(("selectAll:")), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu

        // AppKit can suppress the menu's Cmd-Q while a sheet is up. Route
        // that same shortcut inside Murmur (never in other apps) through the
        // quit preparation that can dismiss the sheet and save the takes.
        quitShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad])
            guard let self, modifiers == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "q" else {
                return event
            }
            MainActor.assumeIsolated { self.requestQuit(nil) }
            return nil
        }
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menuBarButton = statusItem?.button

        setMenuBarIcon(.idle)
        rebuildStatusMenu()
    }

    private func rebuildStatusMenu() {
        let updatesEnabled = SparkleSupport.isEnabled && updaterController != nil
        let updateTitle = SparkleSupport.status == .brokenSignature
            ? "Check for Updates… (signature broken)" : "Check for Updates…"
        statusItem?.menu = Self.makeStatusMenu(
            versionTitle: Self.versionMenuTitle(),
            isPaused: isDictationPaused,
            updateTitle: updateTitle,
            updatesEnabled: updatesEnabled,
            target: self,
            updater: updaterController,
            outage: outageNotice,
            downloadTitle: modelDownloadMenuTitle,
            serverFallbackTitle: serverFallbackMenuTitle,
            shareTitles: shareMenuTitles,
            engineTitle: engineMenuTitle
        )
    }

    /// The server may have changed port or address (DHCP, port clash). A short
    /// Bonjour look updates the saved address so the next dictation reaches it.
    private func lookForMovedServer() {
        guard VoiceDefaults.shared.string(forKey: MacShare.pairedServerIDKey) != nil else { return }
        serverFinder.start()
        serverFinderStop?.cancel()
        serverFinderStop = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.serverFinder.stop()
        }
    }

    private func clearServerFallbackMenuLine() {
        guard serverFallbackMenuTitle != nil else { return }
        serverFallbackMenuTitle = nil
        rebuildStatusMenu()
    }

    nonisolated static func shareMenuTitles(status: MacShareServer.Status, pairedCount: Int, pairing: PairingWindow?) -> [String] {
        var titles: [String]
        switch status {
        case .off: return []
        case .starting: titles = ["Sharing this Mac · starting…"]
        case .on: titles = ["Sharing this Mac · \(pairedCount) paired"]
        case .failed: titles = ["Sharing this Mac stopped · open Settings → My Mac Server"]
        }
        if let pairing, pairing.isActive() {
            titles.append("Pairing code \(pairing.code.prefix(3)) \(pairing.code.suffix(3))")
        }
        return titles
    }

    nonisolated static let serverFallbackMenuLine = "Mac server unreachable · using this Mac"
    nonisolated static let serverRepairMenuLine = "Mac server needs re-pairing · using this Mac"

    /// The fallback line to show with no dictation yet this run: the repair
    /// line while the saved server is the route and has turned this Mac down.
    nonisolated static func launchServerMenuTitle(_ defaults: UserDefaults) -> String? {
        guard EngineRouteStore.route(defaults) == .myMac,
              defaults.string(forKey: SelfHostedConnection.addressKey) != nil,
              SelfHostedConnection.isRefused(defaults) else { return nil }
        return serverRepairMenuLine
    }

    /// The fallback line after the refusal flag flips: the repair line while
    /// refused; once accepted again, a repair line goes and any other stays.
    nonisolated static func refusalMenuTitle(current: String?, defaults: UserDefaults) -> String? {
        if let refused = launchServerMenuTitle(defaults) { return refused }
        return current == serverRepairMenuLine ? nil : current
    }

    /// "Downloading Cohere Transcribe 2 (MLX) · 42%" while any local model is
    /// downloading, else nil. Whole percents, so the menu rebuilds at most
    /// 100 times per download.
    nonisolated static func modelDownloadMenuTitle(
        progress: [LocalModel: Double],
        state: [LocalModel: ModelDownloadState]
    ) -> String? {
        guard let model = LocalModel.allCases.first(where: { state[$0] == .downloading }) else { return nil }
        let percent = Int((min(max(progress[model] ?? 0, 0), 1) * 100).rounded(.down))
        return "Downloading \(model.displayName) · \(percent)%"
    }

    static func makeStatusMenu(
        versionTitle: String,
        isPaused: Bool,
        updateTitle: String,
        updatesEnabled: Bool,
        target: AnyObject?,
        updater: AnyObject?,
        outage: ProviderNotice? = nil,
        downloadTitle: String? = nil,
        serverFallbackTitle: String? = nil,
        shareTitles: [String] = [],
        engineTitle: String? = nil
    ) -> NSMenu {
        let menu = NSMenu()
        if let outage, let title = outage.menuTitle {
            let item = menu.addItem(withTitle: title, action: #selector(openProviderRemedyMenuItemClicked(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = outage.remedyURL
            item.attributedTitle = NSAttributedString(
                string: title,
                attributes: [.foregroundColor: NSColor(Theme.amberBorder), .font: NSFont.menuFont(ofSize: 0)])
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: versionTitle, action: nil, keyEquivalent: "").isEnabled = false
        if let engineTitle {
            menu.addItem(withTitle: engineTitle, action: nil, keyEquivalent: "").isEnabled = false
        }
        if let downloadTitle {
            menu.addItem(withTitle: downloadTitle, action: nil, keyEquivalent: "").isEnabled = false
        }
        if let serverFallbackTitle {
            menu.addItem(withTitle: serverFallbackTitle, action: nil, keyEquivalent: "").isEnabled = false
        }
        for title in shareTitles {
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
        menu.addItem(.separator())
        let open = menu.addItem(withTitle: "Open Murmur", action: #selector(openVoiceMenuItemClicked), keyEquivalent: "")
        open.target = target
        let settings = menu.addItem(withTitle: "Settings…", action: #selector(openSettingsMenuItemClicked), keyEquivalent: ",")
        settings.target = target
        settings.keyEquivalentModifierMask = .command
        menu.addItem(.separator())
        let pause = menu.addItem(withTitle: isPaused ? "Resume dictation" : "Pause dictation", action: #selector(toggleDictationPause), keyEquivalent: "")
        pause.target = target
        let update = menu.addItem(withTitle: updateTitle, action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        update.target = updater
        update.isEnabled = updatesEnabled
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Murmur", action: #selector(requestQuit(_:)), keyEquivalent: "q").target = target
        return menu
    }

    /// Menu-bar header line. Read from the bundle rather than written inline —
    /// a literal here went stale at "v0.1" across twenty-eight releases, and it
    /// is exactly the string a user quotes when reporting a bug.
    ///
    /// `nonisolated`: reading a bundle's Info.plist needs no main-actor hop, and
    /// the delegate being `@MainActor` would otherwise make this pure helper
    /// untestable from a synchronous test.
    nonisolated static func versionMenuTitle(bundle: Bundle = .main) -> String {
        let short = bundle.infoDictionary?["CFBundleShortVersionString"] as? String
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String
        switch (short, build) {
        case let (short?, build?): return "Murmur \(short) (\(build))"
        case let (short?, nil):    return "Murmur \(short)"
        default:                   return "Murmur"
        }
    }

    @objc private func openVoiceMenuItemClicked() {
        openMainWindow()
    }

    @objc private func openSettingsMenuItemClicked() {
        mainWindowController.showSettingsTab()
    }

    @objc private func openProviderRemedyMenuItemClicked(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    @objc private func toggleDictationPause() {
        isDictationPaused.toggle()
        activationController?.isPaused = isDictationPaused
        hotkeyController?.isPaused = isDictationPaused
        setMenuBarIcon(isDictationPaused ? .paused : restingMenuBarIcon())
        rebuildStatusMenu()
    }

    private func setMenuBarIcon(_ icon: MenuBarIcon) {
        guard let button = menuBarButton else { return }
        button.image = icon.image
        if icon == .error, !isShowingMenuBarErrorBadge, let outageNotice {
            button.setAccessibilityLabel("Murmur, provider problem. \(outageNotice.title)")
        } else {
            button.setAccessibilityLabel(icon.accessibilityDescription)
        }
    }

    /// The icon shown when nothing else is happening: the error badge while a
    /// provider is refusing (no expiry), otherwise idle.
    private func restingMenuBarIcon() -> MenuBarIcon {
        outageNotice != nil ? .error : .idle
    }

    // MARK: - Provider outage (plan 034)

    private func wireProviderHealth() {
        providerHealthObserver = NotificationCenter.default.addObserver(
            forName: .providerHealthDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshProviderNotice() }
        }
        settingsStore.onCloudSettingsApplied = { [weak self] in
            self?.refreshProviderNotice()
            self?.refreshEngineMenuLine()
        }
        engineRouteObserver = NotificationCenter.default.addObserver(
            forName: .murmurEngineRouteChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshEngineMenuLine() }
        }
        refreshProviderNotice()
        refreshEngineMenuLine()
    }

    /// Re-reads where the next dictation goes for the menu-bar line.
    func refreshEngineMenuLine() {
        let title = settingsStore.engineRouteStatus().menuLine
        guard title != engineMenuTitle else { return }
        engineMenuTitle = title
        rebuildStatusMenu()
    }

    /// Re-derives the HUD notice, menu item and badge from the selected
    /// provider's health. Cheap; safe to call often.
    func refreshProviderNotice() {
        let selector = activationController?.audioRecorder.asrSelector
        let notice = selector?.cloudModel.flatMap { selector?.providerHealth.notice(for: $0.provider) }
        activationController?.audioRecorder.hud.setProviderNotice(notice)
        let refusal = (notice?.kind.isRefusal == true) ? notice : nil
        guard refusal != outageNotice else { return }
        outageNotice = refusal
        rebuildStatusMenu()
        if !isDictationPaused, !isShowingMenuBarErrorBadge,
           activationController?.audioRecorder.hud.isVisible != true {
            setMenuBarIcon(restingMenuBarIcon())
        }
    }

    // MARK: - Onboarding

    private func showOnboarding() {
        if let existing = onboardingWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let initialStep = OnboardingStore.resumeStep ?? .engine
        OnboardingStore.clearResumeStep()
        let hosting = NSHostingController(rootView: OnboardingView(
            onComplete: { [weak self] in
                // Clear the reference first so the willClose observer below
                // knows this close is the normal finish, not the red X.
                let window = self?.onboardingWindow
                self?.onboardingWindow = nil
                window?.close()
                self?.openMainWindow()
                // Skipped or finished with a dead push-to-talk key: say so now.
                self?.activationController?.presentInputMonitoringNoticeIfNeeded()
            },
            settingsStore: settingsStore,
            modelManager: modelManager,
            historyStore: historyStore,
            isHotkeyListening: { [weak self] in self?.activationController?.isListening ?? false },
            initialStep: initialStep
        ))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Welcome to Murmur"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 520, height: 500))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.center()
        onboardingWindow = window
        // Closing with the red X counts as skipping. Otherwise onboarding
        // stays "incomplete" forever: it re-opens on every launch and the
        // dead-push-to-talk-key notice (gated on completion) never shows.
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            guard let self, let window, self.onboardingWindow === window else { return }
            self.onboardingWindow = nil
            // A permission restart writes the resume step and then terminates,
            // which closes this window too. That is not a skip: leave the
            // flow incomplete so the relaunched copy resumes it.
            guard OnboardingStore.resumeStep == nil else { return }
            VoiceDefaults.shared.set(true, forKey: OnboardingStore.completeKey)
            OnboardingStore.clearResumeStep()
            self.openMainWindow()
            self.activationController?.presentInputMonitoringNoticeIfNeeded()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Failure reporting

    private func wireFailureReporting() {
        guard let recorder = activationController?.audioRecorder else { return }
        recorder.asrSelector.onFailure = { [weak self] failure in
            self?.handleDictationFailure(failure)
        }
    }

    func handleDictationFailure(_ failure: DictationFailure) {
        switch failure {
        case .injectionFailed:
            activationController?.audioRecorder.hud.showClipboardFlashThenHide()
        default:
            activationController?.audioRecorder.hud.showError(failure.message)
            activationController?.audioRecorder.playFailureSound()
            isShowingMenuBarErrorBadge = true
            menuBarErrorBadgeGeneration &+= 1
            let generation = menuBarErrorBadgeGeneration
            setMenuBarErrorBadge(true)
            scheduleMenuBarErrorBadgeExpiry { [weak self] in
                guard let self, self.menuBarErrorBadgeGeneration == generation else { return }
                self.isShowingMenuBarErrorBadge = false
                self.setMenuBarErrorBadge(false)
            }
        }
    }

    private func wireHUDMenuBarSync() {
        activationController?.audioRecorder.hud.onStateChange = { [weak self] state in
            self?.updateMenuBarIcon(for: state)
        }
        // hide() is the only reliable "back to idle" signal — reachable from
        // every terminal path (silence, early failures, post-flash) without
        // necessarily passing through a state onStateChange already handles.
        // onHide fires at hide() start (menu-bar idle); LearnToast returns
        // from onLayoutChange after the fade clears isVisible.
        activationController?.audioRecorder.hud.onHide = { [weak self] in
            self?.resetMenuBarIconToIdle()
        }
    }

    private func wireLearnToast() {
        let hud = activationController?.audioRecorder.hud
        learnToast.recordingHUD = hud
        // Show/hide/resize of the recording HUD: hide learn suggestions while
        // a dictation records or processes, bring them back after.
        hud?.onLayoutChange = { [weak self] in
            self?.learnToast.recordingLayoutChanged()
        }

        let coordinator = LearnEventsCoordinator(
            correctionsLog: correctionsLog,
            dictionaryStore: dictionaryStore,
            learnToast: learnToast
        )
        coordinator.bind()
        learnEventsCoordinator = coordinator
    }

    private func resetMenuBarIconToIdle() {
        // Don't stamp over a live error badge (e.g. H7's click-to-dismiss
        // firing hide() well before the badge's own independent 3s clear) —
        // let setMenuBarErrorBadge(false) own that transition, unchanged.
        guard !isShowingMenuBarErrorBadge, !isDictationPaused else { return }
        setMenuBarIcon(restingMenuBarIcon())
    }

    func updateMenuBarIcon(for state: RecordingHUD.State) {
        guard !isDictationPaused else { return }
        switch state {
        case .listening, .editingSelection, .microphoneNoAudio, .microphoneLowLevel:
            menuBarErrorBadgeGeneration &+= 1
            isShowingMenuBarErrorBadge = false
            setMenuBarIcon(.listening)
        case .processing:
            setMenuBarIcon(.processing)
        case .success, .clipboardFlash:
            setMenuBarIcon(restingMenuBarIcon())
        case .error:
            return
        }
    }

    func replayOnboarding() {
        VoiceDefaults.shared.set(false, forKey: OnboardingStore.completeKey)
        showOnboarding()
    }

    /// Shows the error glyph in the menu bar when `show` is true.
    func setMenuBarErrorBadge(_ show: Bool) {
        guard menuBarButton != nil else { return }
        if isDictationPaused {
            setMenuBarIcon(.paused)
            return
        }
        if show {
            setMenuBarIcon(.error)
        } else {
            setMenuBarIcon(restingMenuBarIcon())
        }
    }
}

/// Ends whatever UI would make AppKit cancel a programmatic quit.
enum QuitRequest {
    static let willDismissBlockingUI = Notification.Name("MurmurWillDismissBlockingQuitUI")

    @MainActor
    static var hasBlockingUI: Bool {
        NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
    }

    @MainActor
    static func dismissBlockingUI() {
        NotificationCenter.default.post(name: willDismissBlockingUI, object: nil)
        for window in NSApp.windows {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .abort)
            }
        }
        if NSApp.modalWindow != nil {
            NSApp.abortModal()
        }
    }
}

/// Keep the ordinary quit timeout unless a local Cohere take needs time
/// for both a cold model load and its duration-dependent decode.
enum TakeQuitGate {
    static let timeout: TimeInterval = CohereWorker.transcribeTimeoutSeconds + 30
    static let pollInterval: TimeInterval = 0.25

    static func waitLimit(decodeBudget: TimeInterval?) -> TimeInterval {
        guard let decodeBudget else { return timeout }
        return max(timeout, CohereWorker.loadTimeoutSeconds + decodeBudget + 30)
    }

    static func shouldKeepWaiting(takeInFlight: Bool, elapsed: TimeInterval, limit: TimeInterval = timeout) -> Bool {
        takeInFlight && elapsed < limit
    }
}
