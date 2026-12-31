import Foundation
import AppKit
import os.log

/// A completed dictation or voice edit.
struct HistoryEntry: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case dictation = "Dictation"
        case edit = "Edit"
    }

    let id: UUID
    let date: Date
    var text: String
    var engine: String
    var kind: Kind
    /// The spoken instruction for an edit. The selected source text is never persisted.
    var instruction: String?
    /// Whether the text was successfully injected into a focused app.
    /// `false` means it was left on the clipboard for manual paste.
    var injected: Bool
    /// Path to the captured audio file, when retained for retry.
    var audioPath: String?
    /// Transcription never produced usable text — audio may be retried.
    var failed: Bool
    /// A retry was saved for review without typing into whichever app is focused.
    var savedWithoutInsertion: Bool

    /// Stand-in text for a failed row with no transcript. Not something the
    /// engine heard, so it must never seed dictionary learning.
    static let failedPlaceholderText = "Transcription failed"

    /// Earlier versions let users replace a failure placeholder by hand.
    /// Keep those edits visible and exportable without treating them as speech.
    var hasDisplayableText: Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && !(failed && value == Self.failedPlaceholderText)
    }

    /// Whether `text` is real recognizer output a user edit can teach the
    /// dictionary from.
    var isLearnableEditSource: Bool {
        !failed && text != Self.failedPlaceholderText
    }

    init(
        id: UUID = UUID(),
        date: Date = Date(),
        text: String,
        engine: String,
        injected: Bool,
        audioPath: String? = nil,
        failed: Bool = false,
        savedWithoutInsertion: Bool = false,
        kind: Kind = .dictation,
        instruction: String? = nil
    ) {
        self.id = id
        self.date = date
        self.text = text
        self.engine = engine
        self.kind = kind
        self.instruction = instruction
        self.injected = injected
        self.audioPath = audioPath
        self.failed = failed
        self.savedWithoutInsertion = savedWithoutInsertion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        date = try container.decode(Date.self, forKey: .date)
        text = try container.decode(String.self, forKey: .text)
        engine = try container.decode(String.self, forKey: .engine)
        instruction = try container.decodeIfPresent(String.self, forKey: .instruction)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? (instruction == nil ? .dictation : .edit)
        injected = try container.decode(Bool.self, forKey: .injected)
        audioPath = try container.decodeIfPresent(String.self, forKey: .audioPath)
        failed = try container.decodeIfPresent(Bool.self, forKey: .failed) ?? false
        savedWithoutInsertion = try container.decodeIfPresent(Bool.self, forKey: .savedWithoutInsertion) ?? false
    }
}

/// Persists every completed dictation to disk so nothing is ever lost, even
/// if text injection fails. Backed by a flat JSON file in Application Support.
///
/// PRIVACY: transcript text is stored ONLY in this app-owned JSON file. Never
/// pass transcript text to `vlog`, `os_log`, `print`, or any /tmp path.
final class HistoryStore: ObservableObject {

    @Published private(set) var saveFailure = SaveFailureNotice()

    /// Kept here rather than in HistoryView, which RootView replaces on tab changes.
    @Published private(set) var retries = HistoryRetryState()
    private var editedDuringRetry: Set<UUID> = []

    @Published private(set) var entries: [HistoryEntry] = [] {
        didSet {
            let paths = entries.compactMap { entry -> String? in
                guard entry.failed, let path = entry.audioPath, !path.isEmpty else { return nil }
                return path
            }
            protectedPathsLock.lock()
            protectedPaths = paths
            protectedPathsLock.unlock()
        }
    }
    private let protectedPathsLock = NSLock()
    private var protectedPaths: [String] = []
    /// Paths the current index removed but the on-disk index may still need.
    /// Guarded by protectedPathsLock, including reads by the audio IO queue.
    private var evictedAudioAwaitingSave: Set<String> = []

    var lastSuccessfulTranscript: HistoryEntry? {
        entries.first {
            $0.kind == .dictation && $0.isLearnableEditSource
                && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Lifetime counters for Insights. Unlike `entries` these are not capped
    /// and do not shrink when rows are deleted or roll off.
    @Published private(set) var usage = UsageStats()
    private let usageFileURL: URL

    /// Cap on retained entries — oldest are dropped past this count.
    private let maxEntries = 1000

    private let fileURL: URL
    private let logger = Logger(subsystem: "com.matt.voice-dictation", category: "history-store")

    private var saveWorkItem: DispatchWorkItem?

    /// Set when history.json exists but could not be read or quarantined.
    /// Saving then would overwrite recoverable user data with an empty list,
    /// so writes stay off for the rest of the session.
    private var savesBlocked = false

    /// False when history.json could not be read or was quarantined. Counters
    /// seeded from the then-empty list must not be persisted, or lifetime
    /// totals would be fixed at zero.
    private var historyLoadedCleanly = true

    init(fileURL: URL? = nil) {
        let resolved = fileURL ?? HistoryStore.defaultFileURL()
        self.fileURL = resolved
        self.usageFileURL = resolved.deletingPathExtension().appendingPathExtension("usage.json")
        load()
        loadUsage()
    }

    // MARK: - Paths

    private static func defaultFileURL() -> URL {
        VoicePaths.prepareApplicationSupportVoiceDirectory()
        return VoicePaths.applicationSupportVoiceDirectory.appendingPathComponent("history.json")
    }

    // MARK: - Load / save

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        guard let data = try? Data(contentsOf: fileURL) else {
            savesBlocked = true
            historyLoadedCleanly = false
            reportSaveFailure()
            logger.error("history.json exists but is unreadable — saves disabled this session")
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let lossy = try decoder.decode(LossyArray<HistoryEntry>.self, from: data)
            entries = lossy.elements
            if lossy.skippedCount > 0 {
                let backup = StoreRecovery.preserveCopy(of: fileURL)
                saveFailure.announce(StoreRecovery.message(singular: "history entry", plural: "history entries", skipped: lossy.skippedCount, backupName: backup))
                logger.error("history.json: skipped \(lossy.skippedCount) unreadable entries")
                // Rewrite without the bad records so the next launch is clean
                // and does not keep making new backup copies.
                // Only rewrite when the original is safely copied aside.
                if backup != nil { save() } else { savesBlocked = true }
            }
            clearMissingAudioPathsSync()
        } catch {
            quarantineCorruptFile(error: error)
        }
    }

    /// Moves a corrupt on-disk file aside so the next save cannot silently
    /// clobber recoverable user data.
    private func quarantineCorruptFile(error decodeError: Error) {
        let bak = URL(fileURLWithPath: fileURL.path + ".corrupt.\(Int(Date().timeIntervalSince1970))")
        do {
            if FileManager.default.fileExists(atPath: bak.path) {
                try FileManager.default.removeItem(at: bak)
            }
            try FileManager.default.moveItem(at: fileURL, to: bak)
            logger.error("Quarantined corrupt history.json → \(bak.lastPathComponent): \(decodeError.localizedDescription)")
            saveFailure.announce("History couldn't be read. The original file was kept as \(bak.lastPathComponent) in the Murmur data folder.")
        } catch {
            // `decodeError` is deliberately named: an unqualified `error` here
            // binds to the move failure and shadows the decode failure, which is
            // the one that explains why history was quarantined at all.
            savesBlocked = true
            reportSaveFailure()
            logger.error("Failed to quarantine corrupt history.json: \(error.localizedDescription); original decode error: \(decodeError.localizedDescription)")
        }
        entries = []
        historyLoadedCleanly = false
    }

    private func loadUsage() {
        if FileManager.default.fileExists(atPath: usageFileURL.path) {
            if let data = try? Data(contentsOf: usageFileURL),
               let stored = try? JSONDecoder().decode(UsageStats.self, from: data) {
                usage = stored
                return
            }
            // Unreadable counters hold lifetime totals the capped history
            // cannot rebuild: keep a copy before reseeding over them.
            let backup = StoreRecovery.preserveCopy(of: usageFileURL)
            saveFailure.announce("Lifetime Insights totals couldn't be read and were rebuilt from recent history. The original file was kept as \(backup ?? "(copy failed)") in the Murmur data folder.")
        }
        // First run with counters (or an unreadable counter file): rebuild
        // from whatever history still holds.
        usage = UsageStats.seeded(from: entries)
        saveUsage()
    }

    private func saveUsage() {
        // Never create the counter file from an unreadable-history reseed.
        guard historyLoadedCleanly || FileManager.default.fileExists(atPath: usageFileURL.path) else { return }
        do {
            try JSONEncoder().encode(usage).write(to: usageFileURL, options: .atomic)
        } catch {
            logger.error("usage stats could not be saved: \(error.localizedDescription)")
        }
    }

    private func recordUsage(for entry: HistoryEntry) {
        guard entry.kind == .dictation, !entry.failed else { return }
        usage.record(text: entry.text, date: entry.date)
        saveUsage()
    }

    private func reportSaveFailure() {
        saveFailure.report("History could not be saved. Copy any changes you want to keep before quitting.")
    }

    func dismissSaveFailure() {
        saveFailure.dismiss()
    }

    private func save() {
        guard !savesBlocked else { return }
        do {
            try persist(entries)
        } catch {
            reportSaveFailure()
            return
        }

        // A failed write leaves the previous History index live on disk.
        // Remove audio only after committing an index that no longer needs it.
        let evicted = protectedPathsLock.withLock {
            let pending = evictedAudioAwaitingSave
            evictedAudioAwaitingSave.removeAll()
            return pending
        }
        guard !evicted.isEmpty else { return }
        let linkedPaths = Set(entries.compactMap(\.audioPath)
            .filter { !$0.isEmpty }.map(RecordingRetention.normalizedPath))
        let unlinkedPaths = evicted.subtracting(linkedPaths)
        for path in unlinkedPaths where RecordingRetention.isRetainedPath(path) {
            try? RecordingRetention.removeRecording(at: path)
        }
    }

    private func persist(_ entries: [HistoryEntry]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entries)
        try data.write(to: fileURL, options: .atomic)
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.save()
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// Cancels a pending debounced save and writes immediately — call on quit.
    func flush() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        save()
    }

    // MARK: - Public API

    /// Appends a new entry (newest-first ordering maintained internally) and
    /// persists immediately. Safe to call from any thread — hops to main.
    /// When `replaceEntryID` is set, updates that row instead of inserting
    /// (retry path — concurrent live dictation always passes nil).
    func append(
        text: String,
        engine: String,
        injected: Bool,
        audioPath: String? = nil,
        failed: Bool = false,
        replaceEntryID: UUID? = nil,
        savedWithoutInsertion: Bool = false,
        kind: HistoryEntry.Kind = .dictation,
        instruction: String? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || failed else { return }

        func mutate() {
            if let retryID = replaceEntryID {
                self.applyRetryResult(
                    id: retryID,
                    text: trimmed,
                    engine: engine,
                    injected: injected,
                    audioPath: audioPath,
                    failed: failed
                )
                return
            }

            let entry = HistoryEntry(
                text: failed && trimmed.isEmpty ? HistoryEntry.failedPlaceholderText : trimmed,
                engine: engine,
                injected: injected,
                audioPath: audioPath,
                failed: failed,
                savedWithoutInsertion: savedWithoutInsertion,
                kind: kind,
                instruction: instruction
            )
            self.entries.insert(entry, at: 0)
            self.recordUsage(for: entry)
            if self.entries.count > self.maxEntries {
                // Evict oldest first, but keep failed rows that still hold the
                // only copy of their audio (they are waiting on Retry) unless
                // there is nothing else to drop.
                var remaining = self.entries
                var overflow = remaining.count - self.maxEntries
                var droppedPaths = Set<String>()
                var index = remaining.count - 1
                while overflow > 0 && index >= 0 {
                    let candidate = remaining[index]
                    if candidate.failed, let path = candidate.audioPath, !path.isEmpty {
                        index -= 1
                        continue
                    }
                    if let path = candidate.audioPath, !path.isEmpty {
                        droppedPaths.insert(RecordingRetention.normalizedPath(path))
                    }
                    remaining.remove(at: index)
                    overflow -= 1
                    index -= 1
                }
                if overflow > 0 {
                    let overflowPaths = remaining.suffix(overflow).compactMap(\.audioPath)
                        .filter { !$0.isEmpty }.map(RecordingRetention.normalizedPath)
                    droppedPaths.formUnion(overflowPaths)
                    remaining.removeLast(overflow)
                }
                if !droppedPaths.isEmpty {
                    // Legacy rows can share a recording. Queue only files with
                    // no surviving link, and pin them before publishing entries.
                    let linkedPaths = Set(remaining.compactMap(\.audioPath)
                        .filter { !$0.isEmpty }.map(RecordingRetention.normalizedPath))
                    self.protectedPathsLock.withLock {
                        self.evictedAudioAwaitingSave.formUnion(droppedPaths.subtracting(linkedPaths))
                    }
                }
                self.entries = remaining
            }
            self.save()
        }

        if Thread.isMainThread {
            mutate()
        } else {
            DispatchQueue.main.async { mutate() }
        }
    }

    /// Re-transcribes retained audio and updates the row without inserting text.
    /// A failed retry preserves any previous usable transcript.
    /// Passes `replaceEntryID` through the transcription pipeline so concurrent
    /// live dictation cannot steal the slot via a global pending flag.
    /// `route` nil uses the recorded provider or this Mac when History cannot
    /// verify the original destination. New destinations require a named choice.
    func retryTranscription(id: UUID, asrSelector: ASREngineSelector, route: TakeRoute? = nil,
                            completion: ((Bool) -> Void)? = nil) {
        func start() {
            guard let entry = self.entries.first(where: { $0.id == id }),
                  self.retries.begin(id) else {
                completion?(false)
                return
            }
            guard let path = entry.audioPath, !path.isEmpty else {
                self.retries.finish(id, succeeded: false)
                completion?(false)
                return
            }

            let url = URL(fileURLWithPath: path)
            guard RecordingRetention.beginUsing(url) else {
                self.clearMissingAudioPathsSync()
                self.retries.finish(id, succeeded: false)
                completion?(false)
                return
            }
            let take = route ?? asrSelector.recordedTakeRoute(engineID: entry.engine)
            asrSelector.transcribeAndLog(audioURL: url, replaceHistoryEntryID: id, route: take) { [weak self] result in
                RecordingRetention.endUsing(url)
                guard let self else {
                    completion?(false)
                    return
                }
                let edited = self.editedDuringRetry.remove(id) != nil
                let rowExists = self.entries.contains { $0.id == id }
                let applied = result == .savedToHistory && !edited && rowExists
                // An intentionally ignored result is not an engine failure.
                self.retries.finish(id, succeeded: applied || edited || !rowExists)
                completion?(applied)
            }
        }

        if Thread.isMainThread {
            start()
        } else {
            DispatchQueue.main.async { start() }
        }
    }

    /// The destination changed after the menu opened. Say the retry did not
    /// run rather than silently choosing a different route.
    func noteRetryUnavailable(id: UUID) {
        guard entries.contains(where: { $0.id == id }), retries.begin(id) else { return }
        retries.finish(id, succeeded: false)
    }

    private func applyRetryResult(
        id: UUID,
        text: String,
        engine: String,
        injected: Bool,
        audioPath: String?,
        failed: Bool
    ) {
        guard !editedDuringRetry.contains(id),
              let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        if failed || text.isEmpty {
            if entries[idx].failed { entries[idx].engine = engine }
            if let audioPath { entries[idx].audioPath = audioPath }
        } else {
            let wasFailed = entries[idx].failed
            entries[idx].text = text
            entries[idx].engine = engine
            entries[idx].injected = injected
            entries[idx].failed = false
            entries[idx].savedWithoutInsertion = !injected
            entries[idx].audioPath = audioPath ?? entries[idx].audioPath
            // A failed row that now has text is a dictation that finally
            // succeeded; count it once.
            if wasFailed { recordUsage(for: entries[idx]) }
        }
        save()
    }

    /// Paths of retained audio still needed for failed-entry retry — prune
    /// must not delete these. Strips missing paths first so prune protect list
    /// and history stay aligned with on-disk files.
    /// Prefer main-thread callers (Settings budget apply). Audio IO should use
    /// `protectedAudioPathsSnapshot()` so it never mutates `@Published` off-main.
    func protectedAudioPaths() -> [String] {
        clearMissingAudioPathsSync()
        return protectedAudioPathsSnapshot()
    }

    /// Read-only protection list for the audio IO queue; includes files pending
    /// eviction until the new index is saved. Safe to read from any thread.
    func protectedAudioPathsSnapshot() -> [String] {
        protectedPathsLock.withLock { protectedPaths + Array(evictedAudioAwaitingSave) }
    }

    /// Clears `audioPath` on entries whose files no longer exist (after prune
    /// or external deletion). Safe to call from any thread.
    func clearMissingAudioPaths() {
        if Thread.isMainThread {
            clearMissingAudioPathsSync()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.clearMissingAudioPathsSync()
            }
        }
    }

    /// Synchronous clear used after load and when building the protect list.
    private func clearMissingAudioPathsSync() {
        var changed = false
        for i in entries.indices {
            guard let path = entries[i].audioPath else { continue }
            if !FileManager.default.fileExists(atPath: path) {
                entries[i].audioPath = nil
                changed = true
            }
        }
        if changed { save() }
    }

    /// Persists a user-edited transcript for the entry with the given `id`.
    /// A blank/whitespace-only edit is ignored (never blanks out an entry).
    func updateText(id: UUID, newText: String) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        func mutate() {
            guard let idx = self.entries.firstIndex(where: { $0.id == id }) else { return }
            if self.retries.contains(id) { self.editedDuringRetry.insert(id) }
            self.entries[idx].text = trimmed
            self.scheduleSave()
        }

        if Thread.isMainThread {
            mutate()
        } else {
            DispatchQueue.main.async { mutate() }
        }
    }

    func hasLinkedAudio(for entry: HistoryEntry) -> Bool {
        guard let path = entry.audioPath, !path.isEmpty else { return false }
        var directory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
    }

    func canDeleteLinkedAudio(for entry: HistoryEntry) -> Bool {
        guard let path = entry.audioPath, hasLinkedAudio(for: entry),
              RecordingRetention.isRetainedPath(path) else { return false }
        let normalized = RecordingRetention.normalizedPath(path)
        return !entries.contains { other in
            guard other.id != entry.id, let otherPath = other.audioPath, !otherPath.isEmpty else { return false }
            return RecordingRetention.normalizedPath(otherPath) == normalized
        }
    }

    /// Persists deletion immediately. Only Murmur's own unshared recordings can be removed.
    func delete(id: UUID, deleteAudio: Bool = true) {
        func mutate() {
            guard let entry = self.entries.first(where: { $0.id == id }) else { return }
            guard !self.savesBlocked else {
                self.reportSaveFailure()
                return
            }
            let previous = self.entries
            let remaining = previous.filter { $0.id != id }
            do {
                try self.persist(remaining)
            } catch {
                self.reportSaveFailure()
                return
            }
            if !deleteAudio, let path = entry.audioPath, !path.isEmpty {
                let normalized = RecordingRetention.normalizedPath(path)
                _ = self.protectedPathsLock.withLock {
                    self.evictedAudioAwaitingSave.remove(normalized)
                }
            }
            if deleteAudio, let path = entry.audioPath, self.canDeleteLinkedAudio(for: entry) {
                do {
                    try RecordingRetention.removeRecording(at: path)
                } catch {
                    let removalError = error
                    do {
                        try self.persist(previous)
                        self.saveFailure.report("History could not delete the recording. \(removalError.localizedDescription)")
                        return
                    } catch {
                        self.saveFailure.report("The transcription was deleted. Murmur could not remove the recording. \(removalError.localizedDescription)")
                    }
                }
            }
            self.saveWorkItem?.cancel()
            self.saveWorkItem = nil
            self.entries = remaining
        }
        if Thread.isMainThread {
            mutate()
        } else {
            DispatchQueue.main.async { mutate() }
        }
    }

    func copyToPasteboard(_ entry: HistoryEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(entry.text, forType: .string)
    }

    /// Exports all entries as JSON (ISO8601 dates).
    func exportJSON() -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(entries)
    }

    /// Exports all entries as a Markdown document.
    func exportMarkdown() -> String {
        let formatter = ISO8601DateFormatter()
        var lines: [String] = ["# Murmur History", ""]
        for entry in entries {
            lines.append("## \(formatter.string(from: entry.date))")
            lines.append("")
            lines.append("- Engine: \(EngineDisplayName.displayName(for: entry.engine))")
            lines.append("- Injected: \(entry.injected ? "yes" : "no")")
            if entry.failed { lines.append("- Status: transcription failed") }
            lines.append("")
            lines.append(entry.text)
            lines.append("")
            lines.append("---")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

struct HistoryRetryState {
    private var ids: Set<UUID> = []
    private var failures: Set<UUID> = []

    func contains(_ id: UUID) -> Bool { ids.contains(id) }
    func failed(_ id: UUID) -> Bool { failures.contains(id) }

    mutating func begin(_ id: UUID) -> Bool {
        guard ids.insert(id).inserted else { return false }
        failures.remove(id)
        return true
    }

    mutating func finish(_ id: UUID, succeeded: Bool = true) {
        guard ids.remove(id) != nil else { return }
        if !succeeded { failures.insert(id) }
    }
}
