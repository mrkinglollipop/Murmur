import Foundation

// MARK: - Engine route (audit batch 2, H3)

/// Where dictation runs. Derived in one place (`EngineRouteStore`); the
/// pipeline and every status line (server card, HUD, menu bar) read it, so
/// Cloud can no longer silently outrank My Mac server while the server card
/// says "Dictating with <Mac>".
enum EngineRoute: String, CaseIterable, Identifiable {
    /// The selected local model on this Mac.
    case thisMac
    /// The paired (or Advanced address + token) Murmur server Mac.
    case myMac
    /// The selected cloud provider.
    case cloud

    var id: String { rawValue }
}

/// Reads the route from the two saved switches Settings shows (option B of
/// the 2026-12-12 drawing): the Local/Cloud engine switch and the server
/// card's "Use it for dictation". Cloud wins, and the server card says so
/// while it is dimmed. This is the only place that combines them: the
/// pipeline (via `SelfHostedConnection.current` and the selector's
/// `cloudModel`) and every status line go through it.
enum EngineRouteStore {
    static let legacyCloudKey = "voice.settings.useCloudEngine"

    static func route(_ defaults: UserDefaults) -> EngineRoute {
        route(useCloud: defaults.bool(forKey: legacyCloudKey),
              serverOn: defaults.bool(forKey: SelfHostedConnection.useKey))
    }

    static func route(useCloud: Bool, serverOn: Bool) -> EngineRoute {
        if useCloud { return .cloud }
        return serverOn ? .myMac : .thisMac
    }
}

// MARK: - Status text

/// Where the next dictation goes, in words: the menu-bar line, and the
/// sentence Settings and Diagnose can show.
/// Pure so every state is testable; callers pass in what they know.
struct EngineRouteStatus: Equatable {
    enum Tone: Equatable {
        /// Green: dictation runs where the choice says.
        case ok
        /// Amber: audio leaves this Mac, or the choice can't run yet.
        case caution
    }

    let tone: Tone
    /// Lead phrase, shown bold ("Dictating with Mac mini.").
    let lead: String
    /// The rest of the sentence.
    let detail: String
    /// Short disabled menu-bar line ("Engine: My Mac server (Mac mini)").
    let menuLine: String

    var sentence: String { detail.isEmpty ? lead : "\(lead) \(detail)" }

    struct Inputs: Equatable {
        var route: EngineRoute
        var localModelName: String
        /// Display name of the paired server, or its host for an Advanced
        /// address; nil when no server is set up.
        var serverName: String?
        /// Paired but the pairing key can't be read: nothing is sent there.
        var serverNeedsRepair = false
        /// The server turned this Mac's last dictation down (HTTP 401): not
        /// paired with it, pairing removed there, or a wrong Advanced token.
        var serverRefused = false
        var serverFallbackToLocal = true
        var cloudProviderName: String
        var cloudKeyPresent: Bool
    }

    static func make(_ inputs: Inputs) -> EngineRouteStatus {
        let local = inputs.localModelName
        switch inputs.route {
        case .thisMac:
            return EngineRouteStatus(
                tone: .ok,
                lead: "Dictating on this Mac with \(local).",
                detail: "Audio stays on this Mac.",
                menuLine: "Engine: this Mac (\(local))")
        case .myMac:
            guard let name = inputs.serverName else {
                return EngineRouteStatus(
                    tone: .caution,
                    lead: "No server Mac paired yet.",
                    detail: "Until you pair one, dictation runs on this Mac.",
                    menuLine: "Engine: this Mac · no server paired")
            }
            if inputs.serverNeedsRepair {
                return EngineRouteStatus(
                    tone: .caution,
                    lead: "\(name) needs pairing again.",
                    detail: inputs.serverFallbackToLocal
                        ? "Nothing is sent there until you do; this Mac takes over."
                        : "Nothing is sent there until you do, so dictation stops.",
                    menuLine: "Engine: \(name) · needs re-pairing")
            }
            if inputs.serverRefused {
                return EngineRouteStatus(
                    tone: .caution,
                    lead: "\(name) isn't accepting this Mac.",
                    detail: inputs.serverFallbackToLocal
                        ? "Pair again in Settings → My Mac Server; until then this Mac does the dictation with \(local)."
                        : "Pair again in Settings → My Mac Server; until then dictation fails.",
                    menuLine: "Engine: this Mac · \(name) needs pairing")
            }
            return EngineRouteStatus(
                tone: .ok,
                lead: "Dictating with \(name).",
                detail: inputs.serverFallbackToLocal
                    ? "If it can't be reached, this Mac takes over with \(local)."
                    : "If it can't be reached, dictation fails instead of using this Mac.",
                menuLine: "Engine: My Mac server (\(name))")
        case .cloud:
            let provider = inputs.cloudProviderName
            guard inputs.cloudKeyPresent else {
                return EngineRouteStatus(
                    tone: .caution,
                    lead: "No \(provider) key yet.",
                    detail: "Until you add one, dictation runs on this Mac.",
                    menuLine: "Engine: this Mac · no \(provider) key")
            }
            return EngineRouteStatus(
                tone: .caution,
                lead: "Dictating with \(provider).",
                detail: "Audio leaves this Mac. If \(provider) refuses, this Mac takes over.",
                menuLine: "Engine: \(provider) (cloud)")
        }
    }
}

// MARK: - Route per take (audit batch 2, H4)

/// Where one take goes, frozen when recording starts. The pipeline, its
/// cloud-to-local recovery and stream-to-batch fallbacks all use the take's
/// route, so changing Settings while a take is processing can't send audio
/// recorded for this Mac to a cloud provider or a server.
struct TakeRoute: Equatable {
    var route: EngineRoute
    /// Set only for `.cloud`.
    var cloudModel: CloudModel?
    /// Set only for `.myMac` with a saved server.
    var server: SelfHostedConfig?
    var fallbackToLocal: Bool
    var localModel: LocalModel

    static func thisMac(_ model: LocalModel) -> TakeRoute {
        TakeRoute(route: .thisMac, cloudModel: nil, server: nil, fallbackToLocal: true, localModel: model)
    }

    /// Where a finished take went, read back from the engine id History
    /// stored: "cloud:<provider>[-streaming]", "server:…", else a local
    /// engine. A take that fell back to this Mac stored the local engine's
    /// id, so a retry never sends audio further than it already went.
    static func recorded(engineID: String, localModel: LocalModel, savedServer: () -> SelfHostedConfig?,
                         fallbackToLocal: Bool, preferredCloudModel: CloudModel?) -> TakeRoute {
        if engineID.hasPrefix("cloud:") {
            var name = String(engineID.dropFirst("cloud:".count)).lowercased()
            if name.hasSuffix("-streaming") { name.removeLast("-streaming".count) }
            if let provider = CloudProvider.allCases.first(where: { $0.rawValue.lowercased() == name }) {
                let model = preferredCloudModel.flatMap { $0.provider == provider ? $0 : nil }
                    ?? CloudModel.selectable.first { $0.provider == provider }
                    ?? CloudModel.allCases.first { $0.provider == provider }
                if let model {
                    return TakeRoute(route: .cloud, cloudModel: model, server: nil,
                                     fallbackToLocal: true, localModel: localModel)
                }
            }
        }
        // Read lazily: it touches the Keychain, and History asks per row.
        if engineID.hasPrefix("server:"), let savedServer = savedServer() {
            return TakeRoute(route: .myMac, cloudModel: nil, server: savedServer,
                             fallbackToLocal: fallbackToLocal, localModel: localModel)
        }
        return .thisMac(localModel)
    }

    /// Same destination (ignores the local model, which never leaves this Mac).
    func sameDestination(as other: TakeRoute) -> Bool {
        route == other.route && cloudModel?.provider == other.cloudModel?.provider
            && server?.baseURL == other.server?.baseURL
    }

    /// History retry menu wording.
    func retryTitle(asBefore: Bool, serverName: String?) -> String {
        let suffix = asBefore ? " (as before)" : ""
        switch route {
        case .thisMac:
            return "Retry on this Mac" + suffix
        case .myMac:
            return "Retry with \(serverName ?? "My Mac server")" + suffix
        case .cloud:
            let name = cloudModel?.provider.shortName ?? "the cloud"
            return "Retry with \(name)" + suffix + " · audio leaves this Mac"
        }
    }
}
