import AppKit
import Foundation

/// Persists the selected Style profile and pushes its formality instruction
/// onto the live `ASREngineSelector` — same UserDefaults + push pattern as
/// `SettingsStore`'s `codeAwareMode`. Supports optional per-app overrides
/// keyed by bundle identifier.
@MainActor
final class StyleStore: ObservableObject {

    private enum Keys {
        static let selectedStyle = "voice.settings.selectedStyle"
        static let appProfileMap = "voice.settings.appStyleProfiles"
    }

    @Published var selected: StyleProfile {
        didSet {
            VoiceDefaults.shared.set(selected.rawValue, forKey: Keys.selectedStyle)
            applyGlobalStyle()
        }
    }

    /// bundleID → StyleProfile raw value
    @Published private(set) var appProfileMap: [String: StyleProfile] = [:]

    /// The most recently active app that is NOT Murmur itself. The Style tab
    /// assigns per-app profiles against this: `frontmostApplication` at
    /// click time is always Murmur (normal Dock app), so assigning to the
    /// frontmost app would always self-target.
    struct ExternalApp: Equatable {
        let bundleID: String
        let name: String
        var pid: pid_t = 0
    }

    @Published private(set) var lastExternalApp: ExternalApp?

    private var workspaceObserver: NSObjectProtocol?

    /// Weak reference to the live selector, wired in by `AppDelegate` — same
    /// wiring shape as `SettingsStore.asrEngineSelector`.
    weak var asrEngineSelector: ASREngineSelector?

    init() {
        if let raw = VoiceDefaults.shared.string(forKey: Keys.selectedStyle),
           let profile = StyleProfile(rawValue: raw) {
            selected = profile
        } else {
            selected = .casual
        }

        if let data = VoiceDefaults.shared.data(forKey: Keys.appProfileMap),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            appProfileMap = decoded.compactMapValues { StyleProfile(rawValue: $0) }
        }

        if let app = NSWorkspace.shared.frontmostApplication {
            noteActivatedApp(app)
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor in
                self?.noteActivatedApp(app)
            }
        }
    }

    deinit {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    /// Records the activated app as the per-app assign target, skipping
    /// Murmur itself so opening the Style tab doesn't clobber the target.
    private func noteActivatedApp(_ app: NSRunningApplication) {
        guard var candidate = Self.externalApp(
            bundleID: app.bundleIdentifier,
            name: app.localizedName,
            activationPolicy: app.activationPolicy
        ) else { return }
        candidate.pid = app.processIdentifier
        if candidate != lastExternalApp {
            lastExternalApp = candidate
        }
    }

    static func externalApp(
        bundleID: String?,
        name: String?,
        activationPolicy: NSApplication.ActivationPolicy,
        ownBundleID: String? = Bundle.main.bundleIdentifier
    ) -> ExternalApp? {
        guard activationPolicy == .regular,
              let bundleID,
              bundleID != ownBundleID else { return nil }
        return ExternalApp(bundleID: bundleID, name: name ?? bundleID)
    }

    /// Pushes the persisted selection onto the live selector. Call once after
    /// `asrEngineSelector` is wired, mirroring `SettingsStore.applyOnLaunch()`.
    func applyOnLaunch() {
        applyGlobalStyle()
    }

    /// Applies the global selected profile instruction.
    func applyGlobalStyle() {
        asrEngineSelector?.styleInstruction = selected.instruction
    }

    /// Reads the frontmost app's bundle ID and applies a matching per-app
    /// style instruction when one exists; otherwise falls back to global.
    func applyStyleForFrontmostApp() {
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            applyGlobalStyle()
            return
        }
        if let profile = appProfileMap[bundleID] {
            asrEngineSelector?.styleInstruction = profile.instruction
        } else {
            applyGlobalStyle()
        }
    }

    /// Assigns `profile` to the given app bundle identifier.
    func assignProfile(_ profile: StyleProfile, toBundleID bundleID: String) {
        appProfileMap[bundleID] = profile
        persistAppMap()
    }

    /// Removes a per-app override.
    func removeAssignment(forBundleID bundleID: String) {
        appProfileMap.removeValue(forKey: bundleID)
        persistAppMap()
    }

    /// Human-readable name for a bundle identifier, when available.
    func appDisplayName(for bundleID: String) -> String {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            return app.localizedName ?? bundleID
        }
        return bundleID
    }

    private func persistAppMap() {
        let raw = appProfileMap.mapValues { $0.rawValue }
        if let data = try? JSONEncoder().encode(raw) {
            VoiceDefaults.shared.set(data, forKey: Keys.appProfileMap)
        }
    }
}
