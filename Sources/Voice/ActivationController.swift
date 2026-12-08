import AppKit
import CoreGraphics
import Foundation
import os.log

// Diagnostic logging lives in `VoiceLog.swift` (`vlog`). Never pass
// user-dictated transcript text to `vlog` — content stays private.

// MARK: - Activation key

/// Which modifier key triggers push-to-talk.
enum ActivationKey {
    /// fn / Globe key (held).  Detected via `.maskSecondaryFn` on a
    /// `.cghidEventTap` + `.defaultTap` (active) tap — the same HID layer that
    /// Karabiner-Elements uses.  This IS reliable with Input Monitoring granted.
    ///
    /// When `consumeFnEvents` is true (the default), standalone fn press/release
    /// events are consumed (callback returns nil) so the OS never triggers the
    /// emoji/dictation picker.  fn+key combos (F-keys, arrows, Delete) pass
    /// through unconsumed.
    case fnGlobe

    /// Right Option key (key code 61).  Fallback / user preference.
    case rightOption
}

// MARK: - Controller

/// Manages global push-to-talk activation via a CGEvent tap.
///
/// ACTIVATION APPROACH — fn / Globe key (default):
///
/// The fn key is visible at the HID event tap level (`.cghidEventTap`) with
/// `.defaultTap` (active) and `.headInsertEventTap`.  The flag is
/// `.maskSecondaryFn`.  This is the same approach used by Karabiner-Elements
/// and confirmed against its open-source callback.
///
/// The earlier comment claiming fn is invisible to CGEvent taps was testing
/// `.cgSessionEventTap` with `.defaultTap` — that level does not receive fn
/// because the system consumes it before coalescing.  `.cghidEventTap` fires
/// BEFORE system coalescing and sees the raw HID event.
///
/// FN-CONSUMPTION (suppressing the Globe/emoji picker):
///
/// By default (`consumeFnEvents == true`) the callback returns `nil` for
/// *standalone* fn `.flagsChanged` transitions, consuming the event so the OS
/// never fires the emoji/dictation picker.  Only pure fn transitions are
/// consumed; the callback never touches `.keyDown`/`.keyUp` events, and it
/// never consumes a `.flagsChanged` event when other modifier flags are
/// simultaneously active (ensuring fn+Shift, fn+Ctrl etc. pass through).
/// Ordinary fn+F-key / fn+arrow / fn+Delete combos generate their own
/// `.keyDown` events which are not in our event mask, so they are never
/// intercepted.
///
/// FALLBACK — if fn-consumption causes misbehaviour on an unusual keyboard
/// layout, set `consumeFnEvents = false`.  The tap then reverts to listen-only
/// behaviour and you must set System Settings → Keyboard →
/// "Press 🌐 (Globe) key to: Do Nothing" manually.
///
/// Right Option (key code 61) is available as `ActivationKey.rightOption` and
/// can be set via `activationKey` for users who prefer it (listen-only, no
/// consumption needed).

final class ActivationController {

    static func shouldProcessActivationEvent(isPaused: Bool, hasActiveRecording: Bool) -> Bool {
        !isPaused || hasActiveRecording
    }

    static func isShiftHeld(_ flags: CGEventFlags) -> Bool {
        flags.contains(.maskShift)
    }

    /// Pure guard for scheduled hold-timer work items — rejects stale/cancelled
    /// timers and fires after `stop()` tears down the event tap.
    static func shouldFireHoldTimer(
        work: DispatchWorkItem,
        current: DispatchWorkItem?,
        tapAlive: Bool
    ) -> Bool {
        guard tapAlive, let current, !work.isCancelled, current === work else {
            return false
        }
        return true
    }

    // MARK: - Configuration

    /// Change this to `.rightOption` to use Right Option instead of fn/Globe.
    var activationKey: ActivationKey = .fnGlobe

    /// When `true` (default), standalone fn press/release events are consumed
    /// so the OS never triggers the emoji/dictation picker.  No System Settings
    /// change is required.
    ///
    /// Set to `false` to revert to listen-only behaviour; you must then set
    /// System Settings → Keyboard → "Press 🌐 key to: Do Nothing" manually.
    var consumeFnEvents: Bool = true

    // Paused input passes through; active recordings may receive their release.
    var isPaused = false {
        didSet {
            if isPaused {
                holdTimer?.cancel()
                holdTimer = nil
                FnActivationLogic.prepareForPause(state: &fnLogicState)
            } else if case .fnGlobe = activationKey {
                let flags = CGEventSource.flagsState(.combinedSessionState)
                    .subtracting(.maskNonCoalesced)
                lastFlags = flags
                FnActivationLogic.reconcilePhysicalDownAfterRestart(
                    state: &fnLogicState,
                    fnHeld: flags.contains(.maskSecondaryFn)
                )
            }
        }
    }

    // MARK: - Private state

    private let logger = Logger(subsystem: "com.matt.voice-dictation", category: "activation")

    private var eventTap: CFMachPort?

    /// True while the push-to-talk event tap is installed.
    var isListening: Bool { eventTap != nil }

    /// Whether a failed tap install should show the Input Monitoring notice.
    /// `AppDelegate` returns false during first-run onboarding, which shows
    /// the permission inline instead.
    var shouldShowInputMonitoringAlert: () -> Bool = { true }

    /// The notice shows at most once per launch.
    private var didShowInputMonitoringAlert = false
    private var inputMonitoringGrantTimer: Timer?
    /// Polls for Accessibility while the tap is listen-only, so the fn press
    /// starts being consumed (no emoji picker) as soon as it is granted.
    private var accessibilityUpgradeTimer: Timer?
    private var accessibilityUpgradeAttempted = false
    private var runLoopSource: CFRunLoopSource?

    private var fnLogicState = FnActivationLogic.State()

    /// Right Option PTT recording — separate from fn toggle-lock state machine.
    private var rightOptionRecording = false

    /// Read fresh from Settings — enables double-tap fn toggle-lock mode.
    var useToggleLockProvider: (() -> Bool)?

    /// Read fresh at hold start so changing the setting applies to the next hold.
    var voiceEditEnabledProvider: (() -> Bool)?

    /// Captured from the activation edge that began the hold. The delayed Fn
    /// hold timer must not perform a second event-state read for this modifier.
    private var shiftHeldAtActivation = false

    private var holdTimer: DispatchWorkItem?

    /// Previous `.flagsChanged` state, normalized (`.maskNonCoalesced` stripped),
    /// captured at the end of every callback invocation.  Used to compute the
    /// delta (symmetric difference) driving fn-consumption — see
    /// `handleFlagsChanged`.
    private var lastFlags: CGEventFlags = []

    /// Retained pointer to self — released if tap creation fails.
    private var selfPtr: Unmanaged<ActivationController>?

    private let recorder: AudioRecorder

    init(recorder: AudioRecorder = AudioRecorder()) {
        self.recorder = recorder
        recorder.onTerminalCaptureFailure = { [weak self] in
            self?.resetAfterCaptureFailure()
        }
    }

    private func resetAfterCaptureFailure() {
        // The failure callback runs a main-queue turn late. A press that
        // arrived in between has armed this timer but not started capture
        // (wantsRecording is still false); resetting now would cancel it and
        // swallow that press.
        guard holdTimer == nil else { return }
        holdTimer?.cancel()
        holdTimer = nil
        FnActivationLogic.resetAfterCaptureFailure(state: &fnLogicState)
    }

    #if DEBUG
    /// Exercises the controller-owned latch without installing a global HID tap.
    func fnTransitionForTesting(down: Bool, now: Date) -> [FnActivationLogic.Effect] {
        FnActivationLogic.handle(state: &fnLogicState, fnDown: down, useToggleLock: true, now: now)
    }

    func fnHoldTimerForTesting(now: Date) -> [FnActivationLogic.Effect] {
        FnActivationLogic.handleHoldTimerFired(state: &fnLogicState, useToggleLock: true, now: now)
    }

    var fnStateForTesting: FnActivationLogic.State { fnLogicState }
    #endif

    /// Read-only access to the underlying recorder (and, via it, the ASR
    /// selector) for UI wiring — e.g. Settings needs to reach the live
    /// `ASREngineSelector`, and AppDelegate wires History/Dictionary capture
    /// into `ASREngineSelector`'s transcription hooks. Does not touch any
    /// fn-detection/recording logic.
    var audioRecorder: AudioRecorder { recorder }

    // MARK: - Start / stop

    func start() {
        checkInputMonitoringPermission()
        installEventTap()
    }

    func stop() {
        accessibilityUpgradeTimer?.invalidate()
        accessibilityUpgradeTimer = nil
        holdTimer?.cancel()
        holdTimer = nil

        if fnLogicState.isRecording || rightOptionRecording {
            recorder.stopRecording()
        }
        fnLogicState = FnActivationLogic.State()
        rightOptionRecording = false

        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        // Release the retained self pointer if it was never released by a tap failure.
        selfPtr?.release()
        selfPtr = nil
    }

    // MARK: - Input Monitoring permission

    private func checkInputMonitoringPermission() {
        // Input Monitoring access is checked implicitly when tapCreate fires.
        // Log accessibility trust for diagnostics; it is separate from IM.
        let trusted = AXIsProcessTrusted()
        logger.info("Accessibility trusted: \(trusted) (separate from Input Monitoring)")
    }

    // MARK: - CGEvent tap installation

    private func installEventTap(showNoticeOnFailure: Bool = true) {
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)

        // Bridge self into a C-compatible refcon.  Released in stop() or on failure.
        let ptr = Unmanaged.passRetained(self)
        selfPtr = ptr

        // .cghidEventTap — fires at the HID layer, before system coalescing.
        // This is the only level at which .maskSecondaryFn (fn/Globe) is visible.
        //
        // .defaultTap (active) — allows the callback to return nil to consume
        // events.  We only consume standalone fn flagsChanged events when
        // consumeFnEvents is true; all other events are passed through.
        //
        // .headInsertEventTap — insert at the head of the tap chain so we see
        // events before any other tap (e.g. Karabiner-Elements).
        // An ACTIVE tap (.defaultTap) is required to CONSUME the standalone fn
        // press (suppressing the emoji/dictation picker) — but active taps
        // require ACCESSIBILITY permission. A LISTEN-ONLY tap only needs Input
        // Monitoring. Try the active tap first when we want to consume; if it
        // fails (Accessibility not granted), fall back to listen-only so the
        // app still works with just Input Monitoring — fn is detected, just not
        // suppressed (the user then needs Globe→"Do Nothing", or can grant
        // Accessibility to restore suppression).
        let wantConsume = consumeFnEvents && activationKey == .fnGlobe
        var tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: wantConsume ? .defaultTap : .listenOnly,
            eventsOfInterest: mask,
            callback: activationEventCallback,
            userInfo: ptr.toOpaque()
        )

        if tap == nil && wantConsume {
            vlog("Active tap failed — Accessibility not granted. Falling back to listen-only; fn consumption OFF.")
            // Do not write `consumeFnEvents = false` here: that would downgrade
            // every later start() until relaunch, even after the user grants
            // Accessibility. A listen-only tap ignores the callback's return
            // value, so leaving the preference on is harmless.
            tap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: activationEventCallback,
                userInfo: ptr.toOpaque()
            )
            if tap != nil {
                // One rebuild attempt per grant: if the consuming tap still
                // cannot be created after Accessibility reads as trusted,
                // stay listen-only instead of tearing the tap down forever.
                if !AXIsProcessTrusted() { accessibilityUpgradeAttempted = false }
                if !accessibilityUpgradeAttempted { watchForAccessibilityUpgrade() }
            }
        }

        guard let tap = tap else {
            logger.error("""
                CGEvent tap creation failed — Input Monitoring permission \
                not granted.  Go to System Settings → Privacy & Security → \
                Input Monitoring and enable Murmur, then relaunch.
                """)
            vlog("TAP INSTALL FAILED — tapCreate returned nil (Input Monitoring not effective for this process)")
            if showNoticeOnFailure, shouldShowInputMonitoringAlert() {
                presentInputMonitoringNoticeIfNeeded()
            }
            ptr.release()
            selfPtr = nil
            return
        }

        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = src

        // Seed the delta baseline from the live modifier state so the first
        // event after launch is classified correctly (e.g. Caps Lock already
        // on, or fn already held while the app starts).
        lastFlags = CGEventSource.flagsState(.combinedSessionState)
            .subtracting(.maskNonCoalesced)

        if case .fnGlobe = activationKey {
            // Restart does not start recording; only syncs physical-down for correct edges.
            let fnHeld = lastFlags.contains(.maskSecondaryFn)
            FnActivationLogic.reconcilePhysicalDownAfterRestart(
                state: &fnLogicState,
                fnHeld: fnHeld
            )
        }

        let keyName: String
        switch activationKey {
        case .fnGlobe:
            let consumeNote = consumeFnEvents ? ", consuming standalone fn" : ", listen-only (set Globe→Do Nothing)"
            keyName = "fn / Globe (held)\(consumeNote)"
        case .rightOption:
            keyName = "Right Option (held)"
        }
        logger.info("CGEvent tap installed at HID level — push-to-talk: \(keyName)")
        vlog("TAP INSTALLED — \(keyName)")
    }

    // MARK: - Flag-change handling (called from C callback below)

    // MARK: - Fn consumption + recording hooks

    private func onRecordingWillStart(shiftHeld: Bool) -> UInt64 {
        let hop: () -> UInt64 = { [weak self] in
            guard let self else { return 0 }
            let token = self.recorder.asrSelector.holdCaretSnapshotFromRecordingWillStart(
                voiceEditEnabled: self.voiceEditEnabledProvider?() ?? true,
                shiftHeld: shiftHeld
            )
            self.recorder.hud.prepareForRecording(
                editingSelection: self.recorder.asrSelector.isVoiceEditHold(token)
            )
            self.recorder.asrSelector.onRecordingStart?()
            return token
        }
        if Thread.isMainThread {
            return hop()
        } else {
            return DispatchQueue.main.sync(execute: hop)
        }
    }

    private func applyFnEffects(_ effects: [FnActivationLogic.Effect]) {
        for effect in effects {
            switch effect {
            case .startRecording:
                let heldToken = onRecordingWillStart(shiftHeld: shiftHeldAtActivation)
                recorder.startRecording(heldCaretToken: heldToken)
            case .stopRecording:
                recorder.stopRecording()
            case .scheduleHoldTimer(let deadline):
                holdTimer?.cancel()
                // Weak box, assigned after creation: `self.holdTimer` owns the item,
                // and the closure must not own itself (retain cycle).
                weak var weakWork: DispatchWorkItem?
                let work = DispatchWorkItem { [weak self] in
                    guard let self, let work = weakWork else { return }
                    guard Self.shouldFireHoldTimer(
                        work: work,
                        current: self.holdTimer,
                        tapAlive: self.eventTap != nil
                    ) else {
                        return
                    }
                    let now = Date()
                    let useToggleLock = self.useToggleLockProvider?() ?? false
                    let timerEffects = FnActivationLogic.handleHoldTimerFired(
                        state: &self.fnLogicState,
                        useToggleLock: useToggleLock,
                        now: now
                    )
                    self.applyFnEffects(timerEffects)
                    if timerEffects.contains(.startRecording) {
                        if useToggleLock {
                            self.logger.info("Toggle-lock: hold past threshold → PTT recording")
                            vlog("fn HOLD → startRecording()")
                        } else {
                            self.logger.info("Push-to-talk: hold past threshold → starting recording")
                            vlog("fn DOWN → startRecording()")
                        }
                    }
                }
                weakWork = work
                holdTimer = work
                let delay = max(0, deadline.timeIntervalSinceNow)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            case .cancelHoldTimer:
                holdTimer?.cancel()
                holdTimer = nil
            }
        }
    }

    /// Returns nil to consume a standalone fn transition when configured.
    private func consumeFnIfNeeded(event: CGEvent, normalizedCurrent: CGEventFlags) -> Unmanaged<CGEvent>? {
        let delta = CGEventFlags(rawValue: lastFlags.rawValue ^ normalizedCurrent.rawValue)
        let isPureFnTransition = delta.rawValue == CGEventFlags.maskSecondaryFn.rawValue
        if consumeFnEvents && isPureFnTransition {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    /// Processes a `.flagsChanged` event.  Returns `nil` to consume the event
    /// (suppressing the emoji picker) or the original event to pass it through.
    fileprivate func handleFlagsChanged(
        event: CGEvent,
        type: CGEventType
    ) -> Unmanaged<CGEvent>? {

        // Re-enable the tap if the system disabled it due to timeout or user input.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput,
           let tap = eventTap {
            let reason = type == .tapDisabledByTimeout ? "timeout" : "user input"
            logger.warning("CGEvent tap disabled by \(reason) — re-enabling.")
            CGEvent.tapEnable(tap: tap, enable: true)

            if case .fnGlobe = activationKey {
                let sessionFlags = CGEventSource.flagsState(.combinedSessionState)
                let fnHeld = sessionFlags.contains(.maskSecondaryFn)
                let resyncEffects = FnActivationLogic.resyncAfterTapReenable(
                    state: &fnLogicState,
                    fnHeld: fnHeld
                )
                for effect in resyncEffects {
                    switch effect {
                    case .cancelHoldTimer:
                        holdTimer?.cancel()
                        holdTimer = nil
                    case .stopStuckPTTRecording:
                        logger.warning("Resync after tap re-enable: fn not held — stopping stuck recording.")
                        recorder.stopRecording()
                    case .logStuckToggleLockRecording:
                        logger.warning(
                            """
                            Resync after tap re-enable: toggle-locked recording still active \
                            (fn-up is not unlock; user must tap again).
                            """
                        )
                    }
                }
            }
            if rightOptionRecording {
                let sessionFlags = CGEventSource.flagsState(.combinedSessionState)
                // Device-dependent right-Option bit; `.maskAlternate` alone stays
                // set while Left Option is held.
                if sessionFlags.rawValue & 0x40 == 0 {
                    rightOptionRecording = false
                    logger.warning("Resync after tap re-enable: Right Option not held — stopping stuck recording.")
                    recorder.stopRecording()
                }
            }

            return Unmanaged.passUnretained(event)
        }

        // Paused input passes through; an active recording may still receive its release.
        let hasActiveRecording = fnLogicState.isRecording || rightOptionRecording
        guard Self.shouldProcessActivationEvent(isPaused: isPaused, hasActiveRecording: hasActiveRecording) else {
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags

        switch activationKey {

        case .fnGlobe:
            let fnDown = flags.contains(.maskSecondaryFn)
            if fnDown && !fnLogicState.fnPhysicallyDown {
                shiftHeldAtActivation = Self.isShiftHeld(flags)
            }
            let useToggleLock = useToggleLockProvider?() ?? false
            let now = Date()
            let effects = FnActivationLogic.handle(
                state: &fnLogicState,
                fnDown: fnDown,
                useToggleLock: useToggleLock,
                now: now
            )

            for effect in effects {
                switch effect {
                case .startRecording:
                    if fnLogicState.isToggleLocked {
                        logger.info("Toggle-lock: double-tap → starting locked recording")
                        vlog("fn LOCK → startRecording()")
                    } else {
                        logger.info("Push-to-talk: fn DOWN → starting recording")
                        vlog("fn DOWN → startRecording()")
                    }
                case .stopRecording:
                    if fnDown && useToggleLock {
                        logger.info("Toggle-lock: tap while locked → stopping")
                        vlog("fn LOCK TAP → stopRecording()")
                    } else {
                        logger.info("Push-to-talk: fn RELEASE → stopping recording")
                        vlog("fn RELEASE → stopRecording()")
                    }
                case .scheduleHoldTimer, .cancelHoldTimer:
                    break
                }
            }

            applyFnEffects(effects)

            let normalizedCurrent = flags.subtracting(.maskNonCoalesced)
            let result = isPaused
                ? Unmanaged.passUnretained(event)
                : consumeFnIfNeeded(event: event, normalizedCurrent: normalizedCurrent)
            lastFlags = normalizedCurrent
            return result

        case .rightOption:
            // Right Option: listen-only behaviour — no consumption needed.
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            guard keyCode == 61 else {
                return Unmanaged.passUnretained(event)
            }
            // `.maskAlternate` stays set while Left Option is also down, so
            // read the device-dependent right-Option bit (NX_DEVICERALTKEYMASK).
            let keyDown = flags.rawValue & 0x40 != 0
            if keyDown && !rightOptionRecording {
                shiftHeldAtActivation = Self.isShiftHeld(flags)
                rightOptionRecording = true
                logger.info("Push-to-talk: Right Option DOWN → starting recording")
                vlog("rightOption DOWN → startRecording()")
                let heldToken = onRecordingWillStart(shiftHeld: shiftHeldAtActivation)
                recorder.startRecording(heldCaretToken: heldToken)
            } else if !keyDown && rightOptionRecording {
                rightOptionRecording = false
                logger.info("Push-to-talk: Right Option RELEASE → stopping recording")
                vlog("rightOption RELEASE → stopRecording()")
                recorder.stopRecording()
            }
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: - Alerts

    /// Shows the Input Monitoring notice when the push-to-talk tap is not
    /// installed, once per launch. Never quits: Settings, History and the
    /// rest stay usable.
    func presentInputMonitoringNoticeIfNeeded() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isListening, !self.didShowInputMonitoringAlert else { return }
            self.didShowInputMonitoringAlert = true
            let alert = NSAlert()
            alert.messageText = "Murmur can't hear your push-to-talk key"
            alert.informativeText = """
                Allow Murmur in System Settings → Privacy & Security → \
                Input Monitoring. Murmur offers to restart once you have.
                """
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Restart Murmur")
            alert.addButton(withTitle: "Later")

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                NSWorkspace.shared.open(PermissionDestination.inputMonitoring.url)
                self.watchForInputMonitoringGrant()
            case .alertSecondButtonReturn:
                MainActor.assumeIsolated { AppRelauncher.relaunch() }
            default:
                break
            }
        }
    }

    /// The listen-only fallback never consumes fn on its own. Once
    /// Accessibility is granted, rebuild the tap (when idle) so it does.
    private func watchForAccessibilityUpgrade() {
        accessibilityUpgradeTimer?.invalidate()
        accessibilityUpgradeTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard AXIsProcessTrusted() else { return }
            // Never tear the tap down mid-hold; try again on the next tick.
            guard !self.fnLogicState.isRecording, !self.rightOptionRecording else { return }
            timer.invalidate()
            self.accessibilityUpgradeTimer = nil
            self.accessibilityUpgradeAttempted = true
            self.stop()
            self.start()
        }
    }

    /// After "Open System Settings": once the permission is granted, try the
    /// tap again; if macOS still refuses it in this process, offer a restart.
    private func watchForInputMonitoringGrant() {
        inputMonitoringGrantTimer?.invalidate()
        inputMonitoringGrantTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard !self.isListening else { timer.invalidate(); return }
            guard InputMonitoringPermission.isGranted() else { return }
            timer.invalidate()
            self.inputMonitoringGrantTimer = nil
            self.installEventTap(showNoticeOnFailure: false)
            guard !self.isListening else { return }
            let alert = NSAlert()
            alert.messageText = "Restart Murmur to finish"
            alert.informativeText = "macOS applies Input Monitoring after Murmur restarts."
            alert.addButton(withTitle: "Restart Murmur")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                MainActor.assumeIsolated { AppRelauncher.relaunch() }
            }
        }
    }

    deinit {
        stop()
    }
}

// MARK: - C callback (cannot be a closure; bridged via refcon)

/// CGEvent tap callback — must be a plain C function pointer, not a closure.
/// We recover the `ActivationController` from the `userInfo` refcon.
///
/// Returns `nil` to consume the event (suppressing the emoji picker for a
/// standalone fn press) or the original event to pass it through.
private func activationEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo = userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let controller = Unmanaged<ActivationController>
        .fromOpaque(userInfo)
        .takeUnretainedValue()
    return controller.handleFlagsChanged(event: event, type: type)
}
