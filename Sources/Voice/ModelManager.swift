import Foundation
import os.log
import Speech

/// Narrow system boundary so asset lifecycle tests never contact Apple's service.
@MainActor
protocol AppleSpeechAssetInventory {
    func locale(for language: String) async throws -> Locale
    func status(for locale: Locale) async -> AssetInventory.Status
    func installationRequest(for locale: Locale) async throws -> AssetInstallationRequest?
    var reservedLocales: [Locale] { get async }
    func release(_ locale: Locale) async
}

@MainActor
struct SystemAppleSpeechAssetInventory: AppleSpeechAssetInventory {
    func locale(for language: String) async throws -> Locale {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
            throw AppleSpeechEngineError.unsupportedLanguage(language)
        }
        return locale
    }

    func status(for locale: Locale) async -> AssetInventory.Status {
        await AssetInventory.status(forModules: [SpeechTranscriber(locale: locale, preset: .transcription)])
    }

    func installationRequest(for locale: Locale) async throws -> AssetInstallationRequest? {
        try await AssetInventory.assetInstallationRequest(
            supporting: [SpeechTranscriber(locale: locale, preset: .transcription)]
        )
    }

    var reservedLocales: [Locale] { get async { await AssetInventory.reservedLocales } }

    func release(_ locale: Locale) async {
        await AssetInventory.release(reservedLocale: locale)
    }
}

/// Serializes reservation release against transcription start. A lease belongs
/// to the decoder operation, which can outlive the caller's timeout.
actor AppleSpeechAssetUsage {
    static let shared = AppleSpeechAssetUsage()
    private var activeLanguages: [String: Int] = [:]
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func lock() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func unlock() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    func withTranscription(
        language: String,
        operation: @Sendable () async throws -> String
    ) async throws -> String {
        await lock()
        activeLanguages[language, default: 0] += 1
        unlock()
        defer {
            let remaining = activeLanguages[language, default: 1] - 1
            activeLanguages[language] = remaining == 0 ? nil : remaining
        }
        try Task.checkCancellation()
        return try await operation()
    }

    func releaseUnused(
        inventory: any AppleSpeechAssetInventory,
        selectedLanguage: @MainActor () -> String
    ) async throws {
        await lock()
        defer { unlock() }
        let reservations = await inventory.reservedLocales
        for reserved in reservations {
            // Resolve aliases through the same API as the transcription module.
            // Re-read selection after suspension; Settings can change mid-scan.
            let selected = await selectedLanguage()
            var retained = Set<Locale>()
            for language in Set(activeLanguages.keys).union([selected]) {
                retained.insert(try await inventory.locale(for: language))
            }
            let canonical = try await inventory.locale(for: reserved.identifier)
            guard await selectedLanguage() == selected else { return }
            if !retained.contains(canonical) {
                await inventory.release(reserved)
            }
        }
    }
}

// MARK: - Per-model download / storage state

/// Lifecycle state for an individual model's on-disk presence, published by
/// `ModelManager` and consumed by Settings UI.
enum ModelDownloadState: Equatable {
    case idle
    case downloading
    case failed(String)
}

/// Progress of the "Reinstall local engine" repair, shown in Settings.
enum CohereRepairState: Equatable {
    case idle
    case working(String)
    case finished(String)
    case failed(String)

    var isWorking: Bool { if case .working = self { return true } else { return false } }
}

// MARK: - Download ticket book

/// Tags each download with an id so a task that was cancelled (or superseded
/// by a newer download of the same model) can tell it no longer owns the
/// model's state or folder. Without this, a cancelled task's late `catch`
/// deletes the folder and sets `.failed` under a re-download started meanwhile.
struct DownloadTicketBook {
    private var current: [LocalModel: UUID] = [:]

    /// Issues a fresh ticket for `model`, superseding any earlier one.
    mutating func issue(for model: LocalModel) -> UUID {
        let id = UUID()
        current[model] = id
        return id
    }

    func isCurrent(_ id: UUID, for model: LocalModel) -> Bool {
        current[model] == id
    }

    /// Invalidates whatever ticket is outstanding for `model`.
    mutating func revoke(for model: LocalModel) {
        current[model] = nil
    }

    /// Clears `model`'s ticket only if `id` still owns it. True when it did.
    @discardableResult
    mutating func retire(_ id: UUID, for model: LocalModel) -> Bool {
        guard current[model] == id else { return false }
        current[model] = nil
        return true
    }
}

// MARK: - Model Manager

/// Owns per-model on-disk storage management for the downloadable local
/// models: checking whether a model is present, its disk footprint,
/// triggering an explicit (progress-reporting) download, and deleting an
/// individual model's files. Cohere models download through `CohereRuntime`;
/// Apple speech assets go through the system installer; Parakeet is managed
/// by its sidecar's own cache.
@MainActor
final class ModelManager: ObservableObject {

    /// 0...1 progress per in-flight download. Absence of a key means "not
    /// currently downloading" (check `state` for idle/failed distinction).
    @Published private(set) var downloadProgress: [LocalModel: Double] = [:]

    /// Per-model lifecycle state.
    @Published private(set) var state: [LocalModel: ModelDownloadState] = [:]

    /// Cached disk size in bytes per model, refreshed by `refreshStatus`.
    @Published private(set) var diskSize: [LocalModel: Int64] = [:]

    /// Cached downloaded/not-downloaded flag per model, refreshed by
    /// `refreshStatus`.
    @Published private(set) var downloaded: [LocalModel: Bool] = [:]

    /// State of the Cohere engine repair (`repairCohereEngine`).
    @Published private(set) var cohereRepair: CohereRepairState = .idle
    private var cohereRepairTask: Task<Void, Never>?

    private let logger = Logger(subsystem: "com.matt.voice-dictation", category: "model-manager")

    private nonisolated static let cleanupLogger = Logger(
        subsystem: "com.matt.voice-dictation",
        category: "model-manager-cleanup"
    )

    /// In-flight download tasks, keyed by model, so a second `download(_:)`
    /// call for the same model awaits the existing task instead of racing a
    /// second download of the same files.
    private var downloadTasks: [LocalModel: Task<Void, Never>] = [:]
    private var downloadTickets = DownloadTicketBook()
    private var systemAssetRequests: [LocalModel: AssetInstallationRequest] = [:]
    private var systemAssetProgressObservers: [LocalModel: NSKeyValueObservation] = [:]
    private var appleSpeechLanguage = "en"
    private let appleSpeechInventory: any AppleSpeechAssetInventory
    private let appleSpeechUsage: AppleSpeechAssetUsage

    init(
        loadDiskState: Bool = true,
        appleSpeechInventory: (any AppleSpeechAssetInventory)? = nil,
        appleSpeechUsage: AppleSpeechAssetUsage = .shared
    ) {
        self.appleSpeechInventory = appleSpeechInventory ?? SystemAppleSpeechAssetInventory()
        self.appleSpeechUsage = appleSpeechUsage
        guard loadDiskState else { return }
        VoicePaths.prepareApplicationSupportVoiceDirectory()
        refreshAllStatus()
        // Whisper was removed (2026-12): delete its old model files in the
        // background. Settings has already moved the saved choice to Cohere.
        Task.detached(priority: .background) {
            Self.removeLegacyWhisperModels(in: VoicePaths.legacyWhisperModelsDirectory)
        }
        // Check the Cohere runtime once per launch, retire superseded copies and
        // quietly build the pinned one beside an older runtime. Never blocks launch.
        Task(priority: .utility) { [weak self] in
            await CohereRuntime.maintain()
            guard let self else { return }
            for model in LocalModel.allCases where model.engineID == .cohere { self.refreshStatus(model) }
        }
    }

    // MARK: - Legacy Whisper cleanup

    /// Removes the files the removed Whisper engine downloaded under
    /// `modelsDirectory` (`Application Support/Voice/Models`): exactly the
    /// `models/argmaxinc/whisperkit-coreml` folder and its migration marker,
    /// then any of `argmaxinc`, `models` and `Models` left empty. Nothing else
    /// is touched. A symlink in that chain is never followed: if one is found
    /// where a folder should be, only the link itself may be removed (when it
    /// is the `whisperkit-coreml` entry) and the walk stops. Safe to run every
    /// launch: once the files are gone it only checks that they are absent.
    /// Logs counts only. Returns the number of items removed.
    @discardableResult
    nonisolated static func removeLegacyWhisperModels(in modelsDirectory: URL) -> Int {
        let fm = FileManager.default
        let models = modelsDirectory.appendingPathComponent("models", isDirectory: true)
        let vendor = models.appendingPathComponent("argmaxinc", isDirectory: true)
        let repo = vendor.appendingPathComponent("whisperkit-coreml", isDirectory: true)
        let marker = vendor.appendingPathComponent(".whisperkit-coreml-migration-complete", isDirectory: false)

        // Parents must be real folders (not links that lead elsewhere).
        for parent in [modelsDirectory, models, vendor] {
            switch entryKind(parent) {
            case .directory: continue
            case .missing, .symlink, .other: return 0
            }
        }

        var removed = 0
        switch entryKind(repo) {
        case .directory, .symlink:
            // removeItem unlinks a symlink and never descends through links
            // inside a folder, so nothing outside `repo` can be deleted.
            do {
                try fm.removeItem(at: repo)
                removed += 1
            } catch {
                cleanupLogger.error("Whisper cleanup: could not remove model folder (\(error.localizedDescription, privacy: .public))")
                return removed
            }
        case .missing, .other:
            break
        }
        if entryKind(marker) == .other, (try? fm.removeItem(at: marker)) != nil {
            removed += 1
        }
        for dir in [vendor, models, modelsDirectory] {
            guard let children = try? fm.contentsOfDirectory(atPath: dir.path), children.isEmpty,
                  (try? fm.removeItem(at: dir)) != nil else { break }
            removed += 1
        }
        if removed > 0 {
            cleanupLogger.info("Whisper cleanup: removed \(removed, privacy: .public) item(s)")
        }
        return removed
    }

    private enum EntryKind { case missing, directory, symlink, other }

    /// What sits at `url`, without following a symlink.
    private nonisolated static func entryKind(_ url: URL) -> EntryKind {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return .missing }
        switch type {
        case .typeDirectory: return .directory
        case .typeSymbolicLink: return .symlink
        default: return .other
        }
    }

    // MARK: - Status queries

    /// Whether `model`'s files are already present on disk (from the cached
    /// scan; see `refreshStatus`). Cohere checks its runtime and pinned
    /// weights; Parakeet is handled best-effort via the HF cache (see
    /// `parakeetCacheInfo`) — never blocks on it.
    func isDownloaded(_ model: LocalModel) -> Bool {
        downloaded[model] ?? false
    }

    /// Human-readable size string (e.g. "1.6 GB"), or nil if unknown.
    func diskSizeDisplay(_ model: LocalModel) -> String? {
        guard let bytes = diskSize[model], bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Re-scans disk for every local model (off the main thread for the
    /// filesystem walk, hopped back to main to publish).
    func refreshAllStatus() {
        for model in LocalModel.allCases {
            refreshStatus(model)
        }
    }

    /// Checks disk fresh (not the cached `downloaded` dict, which may not
    /// have been populated/updated yet) and kicks off `download(_:)` if the
    /// model isn't present. This is the selection→download entry point used
    /// by `SettingsStore` — it never trusts a stale cache to decide whether
    /// a multi-GB download is needed.
    func downloadIfNeeded(_ model: LocalModel) {
        if model == .appleSpeech {
            refreshStatus(model)
            requestAppleSpeechAssetIfNeeded()
            return
        }
        guard !isSidecarManaged(model) else { return }
        Task {
            let (isPresent, bytes) = await Self.scanDisk(for: model)
            self.downloaded[model] = isPresent
            self.diskSize[model] = bytes
            if !isPresent {
                self.download(model)
            }
        }
    }

    func refreshStatus(_ model: LocalModel) {
        if model == .appleSpeech {
            refreshAppleSpeechAssetStatus()
            return
        }
        Task {
            let (isPresent, bytes) = await Self.scanDisk(for: model)
            self.downloaded[model] = isPresent
            self.diskSize[model] = bytes
        }
    }

    /// Filesystem scan, off the main actor. Returns (present, totalBytes).
    private nonisolated static func scanDisk(for model: LocalModel) async -> (Bool, Int64?) {
        if model.engineID == .cohere {
            // Import check once per launch, so a damaged runtime stops
            // reading as "installed" and the Download / Reinstall buttons repair it.
            await CohereRuntime.verifyActiveRuntime()
            return CohereRuntime.isReady(model)
        }
        // Parakeet: validate its HF snapshot.
        return parakeetCacheInfo()
    }

    /// Sums file sizes recursively under `url`. Off-main, synchronous I/O —
    /// callers must invoke from a background context.
    private nonisolated static func directorySize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    /// The sidecar loads mlx-community/parakeet-tdt-0.6b-v3 at revision main.
    /// Only that revision's readable config and weights establish readiness;
    /// other Parakeet repositories, stale snapshots and hub metadata do not.
    private nonisolated static func parakeetCacheInfo() -> (Bool, Int64?) {
        let fm = FileManager.default
        let parakeetDir = VoicePaths.huggingFaceHubDirectory
            .appendingPathComponent("models--mlx-community--parakeet-tdt-0.6b-v3", isDirectory: true)
        guard let ref = try? String(contentsOf: parakeetDir.appendingPathComponent("refs/main"), encoding: .utf8) else {
            return (false, nil)
        }
        let revision = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard revision.count == 40, revision.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            return (false, nil)
        }

        let snapshot = parakeetDir.appendingPathComponent("snapshots/\(revision)", isDirectory: true)
        for name in ["config.json", "model.safetensors"] {
            // HF snapshots normally symlink to blobs; inspect the target so
            // broken links and unfinished downloads never count as payload.
            let file = snapshot.appendingPathComponent(name).resolvingSymlinksInPath()
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 0,
                  fm.isReadableFile(atPath: file.path) else {
                return (false, nil)
            }
        }
        guard let config = try? Data(contentsOf: snapshot.appendingPathComponent("config.json")),
              (try? JSONSerialization.jsonObject(with: config)) is [String: Any] else {
            return (false, nil)
        }
        return (true, directorySize(parakeetDir))
    }

    /// True for the Parakeet model — its storage is managed by the Python
    /// sidecar's own cache, not by this manager's download/delete flow.
    func isSidecarManaged(_ model: LocalModel) -> Bool {
        model.engineID == .parakeet
    }

    /// System-managed Apple speech assets follow the same published readiness
    /// dictionaries as downloaded models, but never use our filesystem or
    /// model downloader.
    func isSystemAssetManaged(_ model: LocalModel) -> Bool {
        model == .appleSpeech
    }

    /// Settings calls this whenever the dictation language changes so Apple
    /// asset readiness always describes the locale the engine will use.
    func updateAppleSpeechLanguage(_ language: String) {
        guard appleSpeechLanguage != language else { return }
        appleSpeechLanguage = language
        refreshStatus(.appleSpeech)
    }

    /// Returns an available model in picker order without downloading anything.
    nonisolated static func firstDownloadedModel() -> LocalModel? {
        firstDownloadedModel(skipping: nil)
    }

    /// Same, ignoring `skipped` (a model that is being deleted, whose files
    /// may still be on disk for a moment).
    nonisolated static func firstDownloadedModelOtherThan(_ skipped: LocalModel) -> LocalModel? {
        firstDownloadedModel(skipping: skipped)
    }

    private nonisolated static func firstDownloadedModel(skipping skipped: LocalModel?) -> LocalModel? {
        LocalModel.allCases.first { model in
            guard model != .appleSpeech, model != skipped else { return false }
            if model.engineID == .cohere { return CohereRuntime.isReady(model).ready }
            return parakeetCacheInfo().0
        }
    }

    private func refreshAppleSpeechAssetStatus() {
        let language = appleSpeechLanguage
        Task { [weak self] in
            guard let self else { return }
            do {
                let locale = try await self.appleSpeechInventory.locale(for: language)
                let status = await self.appleSpeechInventory.status(for: locale)
                guard self.appleSpeechLanguage == language else { return }
                self.applyAppleSpeechAssetStatus(status, language: language)
            } catch {
                guard self.appleSpeechLanguage == language else { return }
                self.downloaded[.appleSpeech] = false
                self.diskSize[.appleSpeech] = nil
                self.state[.appleSpeech] = .failed(error.localizedDescription)
            }
        }
    }

    private func applyAppleSpeechAssetStatus(
        _ status: AssetInventory.Status,
        language: String
    ) {
        guard appleSpeechLanguage == language else { return }
        switch status {
        case .installed:
            downloaded[.appleSpeech] = true
            diskSize[.appleSpeech] = nil
            state[.appleSpeech] = .idle
            downloadProgress[.appleSpeech] = nil
        case .downloading:
            downloaded[.appleSpeech] = false
            diskSize[.appleSpeech] = nil
            state[.appleSpeech] = .downloading
        case .supported:
            downloaded[.appleSpeech] = false
            diskSize[.appleSpeech] = nil
            state[.appleSpeech] = .idle
            downloadProgress[.appleSpeech] = nil
        case .unsupported:
            downloaded[.appleSpeech] = false
            diskSize[.appleSpeech] = nil
            state[.appleSpeech] = .failed("Apple speech is unavailable for \(language).")
            downloadProgress[.appleSpeech] = nil
        @unknown default:
            downloaded[.appleSpeech] = false
            diskSize[.appleSpeech] = nil
            state[.appleSpeech] = .failed("Apple speech asset status is unavailable.")
            downloadProgress[.appleSpeech] = nil
        }
    }

    /// Requests Apple's system asset installer for the selected locale. The
    /// request's own Progress drives the existing model status/progress path;
    /// no Murmur download or model folder is created.
    private func requestAppleSpeechAssetIfNeeded() {
        let model = LocalModel.appleSpeech
        guard downloadTasks[model] == nil else { return }
        let language = appleSpeechLanguage
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let locale = try await self.appleSpeechInventory.locale(for: language)
                try await self.appleSpeechUsage.releaseUnused(
                    inventory: self.appleSpeechInventory,
                    selectedLanguage: { self.appleSpeechLanguage }
                )
                let currentStatus = await self.appleSpeechInventory.status(for: locale)
                guard self.appleSpeechLanguage == language else {
                    self.finishAppleSpeechAssetRequest()
                    self.refreshAppleSpeechAssetStatus()
                    self.requestAppleSpeechAssetIfNeeded()
                    return
                }
                guard currentStatus != .installed else {
                    self.applyAppleSpeechAssetStatus(currentStatus, language: language)
                    self.downloadTasks[model] = nil
                    return
                }

                self.downloaded[model] = false
                self.state[model] = .downloading
                self.downloadProgress[model] = 0
                guard let request = try await self.appleSpeechInventory.installationRequest(for: locale) else {
                    self.downloadTasks[model] = nil
                    self.refreshAppleSpeechAssetStatus()
                    return
                }
                guard self.appleSpeechLanguage == language else {
                    self.finishAppleSpeechAssetRequest()
                    self.refreshAppleSpeechAssetStatus()
                    self.requestAppleSpeechAssetIfNeeded()
                    return
                }

                self.systemAssetRequests[model] = request
                self.systemAssetProgressObservers[model] = request.progress.observe(
                    \.fractionCompleted,
                    options: [.initial, .new]
                ) { [weak self] progress, _ in
                    Task { @MainActor in
                        guard let self, self.appleSpeechLanguage == language else { return }
                        self.downloadProgress[model] = progress.fractionCompleted
                    }
                }
                try await request.downloadAndInstall()
                let languageChanged = self.appleSpeechLanguage != language
                self.finishAppleSpeechAssetRequest()
                self.refreshAppleSpeechAssetStatus()
                if languageChanged {
                    self.requestAppleSpeechAssetIfNeeded()
                }
            } catch {
                let languageChanged = self.appleSpeechLanguage != language
                self.finishAppleSpeechAssetRequest()
                guard !languageChanged else {
                    self.refreshAppleSpeechAssetStatus()
                    self.requestAppleSpeechAssetIfNeeded()
                    return
                }
                self.downloaded[model] = false
                self.state[model] = .failed(error.localizedDescription)
                self.downloadProgress[model] = nil
            }
        }
        downloadTasks[model] = task
    }

    private func finishAppleSpeechAssetRequest() {
        let model = LocalModel.appleSpeech
        downloadTasks[model] = nil
        systemAssetProgressObservers[model] = nil
        systemAssetRequests[model] = nil
    }

    // MARK: - Download

    /// Triggers (or joins, if already in flight) a download of `model`'s
    /// files, publishing progress to `downloadProgress[model]`.
    /// No-op for Parakeet (sidecar-managed — see `isSidecarManaged`).
    func download(_ model: LocalModel) {
        if model == .appleSpeech {
            requestAppleSpeechAssetIfNeeded()
            return
        }
        guard !isSidecarManaged(model) else { return }
        if model.engineID == .cohere {
            downloadCohere(model)
        }
    }

    /// Share of the progress bar given to the one-time runtime install
    /// (private Python venv + pinned `mlx-audio`). The rest is the weights.
    nonisolated static let cohereRuntimeProgressShare = 0.15

    /// Cohere download: installs the private runtime when missing, then
    /// fetches the model weights through the worker's resumable downloader.
    /// Re-pressing Download on a model whose runtime was removed repairs it
    /// without re-fetching weights (the snapshot download is a no-op).
    private func downloadCohere(_ model: LocalModel) {
        if downloadTasks[model] != nil { return }  // already downloading

        state[model] = .downloading
        downloadProgress[model] = 0
        let ticket = downloadTickets.issue(for: model)
        let share = Self.cohereRuntimeProgressShare

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let needsRuntime = !CohereRuntime.isInstalled
                if needsRuntime {
                    try await CohereRuntime.ensureInstalled()
                    try Task.checkCancellation()
                    await MainActor.run {
                        guard self.downloadTickets.isCurrent(ticket, for: model) else { return }
                        self.downloadProgress[model] = share
                    }
                }
                let base = needsRuntime ? share : 0
                try await CohereRuntime.downloadModel(model) { fraction in
                    Task { @MainActor in
                        guard self.downloadTickets.isCurrent(ticket, for: model) else { return }
                        self.downloadProgress[model] = base + (1 - base) * fraction
                    }
                }
                try Task.checkCancellation()
                await MainActor.run {
                    guard self.downloadTickets.retire(ticket, for: model) else { return }
                    self.state[model] = .idle
                    self.downloadProgress[model] = 1.0
                    self.downloadTasks[model] = nil
                }
                self.refreshStatus(model)
                self.logger.info("ModelManager: download complete for \(model.rawValue, privacy: .public)")
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                self.logger.error("ModelManager: download failed for \(model.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    guard self.downloadTickets.retire(ticket, for: model) else { return }
                    // Partial blobs are kept: Hugging Face resumes them on retry.
                    self.state[model] = Self.downloadFailureState(cancelled: cancelled, message: error.localizedDescription)
                    self.downloadProgress[model] = nil
                    self.downloadTasks[model] = nil
                }
                self.refreshStatus(model)
            }
        }
        downloadTasks[model] = task
    }

    /// Re-attempts a failed download. Equivalent to calling `download(_:)`
    /// again once the prior failure has been cleaned up.
    func retry(_ model: LocalModel) {
        if model == .appleSpeech {
            state[model] = .idle
            requestAppleSpeechAssetIfNeeded()
            return
        }
        state[model] = .idle
        download(model)
    }

    func cancelDownload(_ model: LocalModel) {
        downloadTasks[model]?.cancel()
    }

    /// Models whose download is running now, in menu order. Only an explicit
    /// Cancel, Delete, quit or relaunch ends a download; switching engine
    /// (Local, Cloud or Mac server) never does.
    var activeDownloads: [LocalModel] {
        LocalModel.allCases.filter { state[$0] == .downloading }
    }

    /// Test seam: registers a stand-in download so tests can check what
    /// cancels it without a multi-GB transfer.
    func adoptDownloadTaskForTesting(_ task: Task<Void, Never>, model: LocalModel) {
        state[model] = .downloading
        downloadProgress[model] = 0.5
        downloadTasks[model] = task
    }

    func isDownloadTaskCancelledForTesting(_ model: LocalModel) -> Bool {
        downloadTasks[model]?.isCancelled ?? false
    }

    /// Quit or relaunch mid-download: cancel every in-flight download now,
    /// synchronously. Partial Cohere blobs are kept: Hugging Face resumes
    /// them next time.
    @discardableResult
    func abandonInFlightDownloads() -> Bool {
        let hadDownloads = !downloadTasks.isEmpty
        for (model, task) in downloadTasks {
            task.cancel()
            downloadTickets.revoke(for: model)
            state[model] = .idle
            downloadProgress[model] = nil
        }
        downloadTasks.removeAll()
        return hadDownloads
    }

    nonisolated static func downloadFailureState(cancelled: Bool, message: String) -> ModelDownloadState {
        cancelled ? .idle : .failed(message)
    }

    // MARK: - Delete

    /// Deletes ONLY `model`'s own files — never a bulk/all-models wipe.
    /// No-op for Parakeet (sidecar-managed) and Apple speech (system-managed).
    /// Updates `downloaded`/`diskSize` afterward so the UI reflects the removal.
    func delete(_ model: LocalModel) {
        guard model != .appleSpeech else { return }
        guard !isSidecarManaged(model) else { return }
        if model.engineID == .cohere {
            deleteCohere(model)
        }
    }

    // MARK: - Cohere engine repair

    /// "Reinstall local engine": builds a fresh runtime beside the current one
    /// and swaps it in only once it works (an offline or failed attempt leaves
    /// the existing engine untouched), then checks every downloaded Cohere
    /// model against its checksums and re-downloads any that are damaged.
    func repairCohereEngine() {
        guard !cohereRepair.isWorking else { return }
        guard !downloadTasks.keys.contains(where: { $0.engineID == .cohere }) else {
            cohereRepair = .failed("A Cohere download is still running. Wait for it to finish, then try again.")
            return
        }
        cohereRepair = .working("Reinstalling the local engine. This can take a few minutes.")
        cohereRepairTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await CohereRuntime.reinstall()
                await MainActor.run { self.cohereRepair = .working("Checking downloaded models…") }

                var damaged: [LocalModel] = []
                for model in LocalModel.allCases where model.engineID == .cohere {
                    guard let repo = model.cohereRepoID else { continue }
                    let revision = model.cohereRevision
                    let health = await Task.detached {
                        CohereRuntime.weightsHealth(repo: repo, hub: CohereRuntime.hubDirectory, revision: revision)
                    }.value
                    if health == .damaged { damaged.append(model) }
                }
                for model in damaged {
                    await CohereWorker.shared.shutdownIfHolding(model)
                    await Task.detached { CohereRuntime.deleteModel(model) }.value
                }
                await MainActor.run {
                    for model in LocalModel.allCases where model.engineID == .cohere { self.refreshStatus(model) }
                    for model in damaged { self.download(model) }
                    self.cohereRepair = .finished(damaged.isEmpty
                        ? "The local engine was reinstalled and your downloaded models checked out."
                        : "The local engine was reinstalled. Damaged model files were removed and are downloading again.")
                    self.cohereRepairTask = nil
                }
                self.logger.info("ModelManager: Cohere engine repaired (\(damaged.count) model(s) re-downloading)")
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                self.logger.error("ModelManager: Cohere repair failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    for model in LocalModel.allCases where model.engineID == .cohere { self.refreshStatus(model) }
                    self.cohereRepair = cancelled ? .idle : .failed(
                        error.localizedDescription + (CohereRuntime.isInstalled ? " Your existing engine was left as it was." : "")
                    )
                    self.cohereRepairTask = nil
                }
            }
        }
    }

    /// Deletes only this Cohere model's cached weights (never the shared
    /// runtime or the other Cohere model), after stopping the worker so no
    /// process is left holding the files.
    private func deleteCohere(_ model: LocalModel) {
        cancelDownload(model)
        downloadTasks[model] = nil
        downloadTickets.revoke(for: model)
        state[model] = .idle
        downloadProgress[model] = nil

        Task {
            await CohereWorker.shared.shutdownIfHolding(model)
            await Task.detached {
                CohereRuntime.deleteModel(model)
            }.value
            self.refreshStatus(model)
            self.logger.info("ModelManager: deleted \(model.rawValue, privacy: .public)")
        }
    }
}
