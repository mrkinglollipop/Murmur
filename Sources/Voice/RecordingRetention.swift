import Foundation
import Darwin

/// Retains recent dictation recordings for future retry. Copies from the
/// ephemeral `/tmp` capture path into Application Support and prunes by
/// **size budget** (oldest first past `maxBytes`) — the limit the user actually
/// sets in Settings. Protected paths (failed history rows still eligible for
/// retry) are never pruned.
enum RecordingRetention {

    /// Runaway guard, **not** the user-facing limit.
    ///
    /// This used to be 5, which made it the limit that actually bound: a
    /// typical hold is well under a megabyte, so five of them never approached
    /// any budget option and the MB picker in Settings was decoration. The size
    /// budget is now the governor; this only stops the directory growing without
    /// bound if the budget is somehow never applied. At the 200 MB default,
    /// float32 capture (~192 KB/s) puts the budget in charge well before this.
    static let runawayFileCeiling = 5_000

    /// Default size budget when Settings has never been set — 200 MB.
    static let defaultBudgetMB = 200

    // Copy, prune and acquisition share a lock so a file cannot be pruned
    // between its existence check and the start of transcription.
    private static let lock = NSLock()
    private static var activeUses: [String: Int] = [:]

    static func beginUsing(_ url: URL) -> Bool {
        lock.withLock {
            let path = normalizedPath(url.path)
            var directory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory),
                  !directory.boolValue else { return false }
            activeUses[path, default: 0] += 1
            return true
        }
    }

    static func endUsing(_ url: URL) {
        lock.withLock {
            let path = normalizedPath(url.path)
            guard let count = activeUses[path] else { return }
            activeUses[path] = count > 1 ? count - 1 : nil
        }
    }

    static func isRetainedPath(_ path: String) -> Bool {
        let directory = normalizedPath((recordingsDirectoryOverride ?? VoicePaths.recordingsDirectory).path)
        return URL(fileURLWithPath: normalizedPath(path)).deletingLastPathComponent().path == directory
    }

    enum RemovalError: LocalizedError {
        case inUse

        var errorDescription: String? {
            "The recording is in use. Try deleting it again after transcription finishes."
        }
    }

    static func removeRecording(at path: String) throws {
        try lock.withLock {
            let normalized = normalizedPath(path)
            guard isRetainedPath(normalized) else { throw CocoaError(.fileWriteNoPermission) }
            guard activeUses[normalized] == nil else { throw RemovalError.inUse }
            var directory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: normalized, isDirectory: &directory) else { return }
            guard !directory.boolValue else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(atPath: normalized)
        }
    }

    /// Injectable for tests. Production uses Application Support/Voice/Recordings.
    static var recordingsDirectoryOverride: URL?

    static var recordingsDirectory: URL {
        let dir: URL
        if let recordingsDirectoryOverride {
            dir = recordingsDirectoryOverride
        } else {
            VoicePaths.prepareApplicationSupportVoiceDirectory()
            dir = VoicePaths.recordingsDirectory
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var excludedDirectory = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excludedDirectory.setResourceValues(values)
        return dir
    }

    /// Copies `tempURL` into Application Support, prunes older files, and
    /// returns the retained destination path. Returns `nil` if the copy fails or the new file is pruned.
    /// - Parameter keepPaths: absolute paths that must not be pruned (e.g.
    ///   failed history rows still eligible for retry).
    /// - Parameter maxBytes: size budget; oldest unprotected files are removed
    ///   until total size is under this limit (or only protected files remain).
    @discardableResult
    static func retain(
        from tempURL: URL,
        keepPaths: [String] = [],
        maxCount: Int = runawayFileCeiling,
        maxBytes: Int64 = Int64(defaultBudgetMB) * 1024 * 1024
    ) -> URL? {
        lock.withLock {
            retainLocked(from: tempURL, keepPaths: keepPaths, maxCount: maxCount, maxBytes: maxBytes)
        }
    }

    private static func retainLocked(from tempURL: URL, keepPaths: [String], maxCount: Int, maxBytes: Int64) -> URL? {
        let ext = tempURL.pathExtension.isEmpty ? "caf" : tempURL.pathExtension
        // A wall-clock filename is not an identity: rapid releases can land in
        // the same second. Every retained recording gets its own stable path.
        let directory = recordingsDirectory
        let destination = directory.appendingPathComponent("voice-\(UUID().uuidString).\(ext)")
        let fileManager = FileManager.default

        do {
            try fileManager.copyItem(at: tempURL, to: destination)
        } catch {
            return nil
        }

        pruneLocked(maxCount: maxCount, maxBytes: maxBytes, keepPaths: Set(keepPaths), in: directory)
        // A newly copied file can be pruned immediately when its size exceeds
        // the selected budget. Never hand history a dangling audio path.
        return fileManager.fileExists(atPath: destination.path) ? destination : nil
    }

    /// Retention is optional; the capture remains readable until ASR completes.
    /// Read the latest failed-row paths under the lock before pruning.
    static func handoffForTranscription(
        from tempURL: URL,
        keepPaths: @autoclosure () -> [String] = [],
        maxBytes: Int64 = Int64(defaultBudgetMB) * 1024 * 1024,
        transcribe: (URL, URL?, @escaping () -> Void) -> Void
    ) {
        let retainedURL = lock.withLock {
            let url = retainLocked(
                from: tempURL, keepPaths: keepPaths(), maxCount: runawayFileCeiling, maxBytes: maxBytes
            )
            if let url { activeUses[normalizedPath(url.path), default: 0] += 1 }
            return url
        }
        transcribe(tempURL, retainedURL) {
            if let retainedURL { endUsing(retainedURL) }
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    /// Total bytes of retained recording files (0 if the directory is empty/missing).
    static func usageBytes(in directory: URL? = nil) -> Int64 {
        let dir = directory ?? recordingsDirectory
        guard let urls = try? listedRecordings(in: dir) else { return 0 }
        var total: Int64 = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }

    /// Number of retained recording files.
    static func fileCount(in directory: URL? = nil) -> Int {
        (try? listedRecordings(in: directory ?? recordingsDirectory))?.count ?? 0
    }

    /// Prune without retaining a new file — used when the budget setting drops.
    static func pruneNow(
        keepPaths: [String] = [],
        maxCount: Int = runawayFileCeiling,
        maxBytes: Int64
    ) {
        prune(
            maxCount: maxCount,
            maxBytes: maxBytes,
            keepPaths: Set(keepPaths),
            in: recordingsDirectory
        )
    }

    // MARK: - Export

    enum ExportError: LocalizedError, Equatable {
        case nothingToExport
        case stagingFailed(String)
        case zipFailed(String)

        var errorDescription: String? {
            switch self {
            case .nothingToExport: return "There are no recordings or transcripts to export."
            case .stagingFailed(let reason): return "Could not prepare the export. \(reason)"
            case .zipFailed(let reason): return "Could not save the ZIP. \(reason)"
            }
        }
    }

    struct ExportResult {
        let audioCount: Int
        let transcriptCount: Int
        let omittedFiles: [String]
    }

    /// Stage the requested files and validate a sibling ZIP before publishing it.
    static func exportZip(
        to destination: URL,
        historyEntries: [HistoryEntry],
        includeOrphanRecordings: Bool,
        fileManager: FileManager = .default,
        zipExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/zip")
    ) throws -> ExportResult {
        let recordings: [URL]
        do {
            recordings = try listedRecordings(in: recordingsDirectory)
        } catch {
            throw ExportError.stagingFailed(error.localizedDescription)
        }
        let linkedPaths = Set(historyEntries.compactMap(\.audioPath).filter { !$0.isEmpty }.map(normalizedPath))
        let selectedRecordings = recordings.filter {
            includeOrphanRecordings || linkedPaths.contains(normalizedPath($0.path))
        }
        let transcripts = historyEntries.filter(\.hasDisplayableText)
        guard !selectedRecordings.isEmpty || !transcripts.isEmpty else {
            if !linkedPaths.isEmpty {
                throw ExportError.stagingFailed("The linked recordings are unavailable.")
            }
            throw ExportError.nothingToExport
        }

        let parent = destination.deletingLastPathComponent()
        let exportID = UUID().uuidString
        let staging = fileManager.temporaryDirectory
            .appendingPathComponent("murmur-export-\(exportID)", isDirectory: true)
        let archive = parent.appendingPathComponent(".murmur-export-\(exportID).zip")
        defer {
            try? fileManager.removeItem(at: staging)
            try? fileManager.removeItem(at: archive)
        }
        let recordingsDir = staging.appendingPathComponent("recordings", isDirectory: true)
        let transcriptsDir = staging.appendingPathComponent("transcripts", isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
            try fileManager.createDirectory(at: recordingsDir, withIntermediateDirectories: false)
            try fileManager.createDirectory(at: transcriptsDir, withIntermediateDirectories: false)
        } catch {
            throw ExportError.stagingFailed(error.localizedDescription)
        }

        var packagedAudio: [String: String] = [:]
        var omittedFiles: Set<String> = []
        for url in selectedRecordings {
            let name = url.lastPathComponent
            let stagedFile = recordingsDir.appendingPathComponent(name)
            do {
                try fileManager.copyItem(at: url, to: stagedFile)
                packagedAudio[normalizedPath(url.path)] = name
            } catch {
                try discardPartialFile(at: stagedFile, fileManager: fileManager)
                omittedFiles.insert("recordings/\(name)")
            }
        }

        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime]

        struct ManifestRow: Encodable {
            let id: String
            let date: String
            let engine: String
            let injected: Bool
            let failed: Bool
            let savedWithoutInsertion: Bool
            let audioFile: String?
            let transcriptFile: String?
        }

        let transcriptIDs = Set(transcripts.map(\.id))
        var transcriptCount = 0
        var manifest: [ManifestRow] = []
        for entry in historyEntries {
            let idString = entry.id.uuidString
            let dateString = dateFormatter.string(from: entry.date)
            var transcriptFile: String?
            if transcriptIDs.contains(entry.id) {
                let name = "\(dateString.replacingOccurrences(of: ":", with: "-"))_\(idString).txt"
                let url = transcriptsDir.appendingPathComponent(name)
                do {
                    let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    try text.write(to: url, atomically: true, encoding: .utf8)
                    transcriptFile = name
                    transcriptCount += 1
                } catch {
                    try discardPartialFile(at: url, fileManager: fileManager)
                    omittedFiles.insert("transcripts/\(name)")
                }
            }

            var audioFile: String?
            if let path = entry.audioPath, !path.isEmpty {
                audioFile = packagedAudio[normalizedPath(path)]
                if audioFile == nil {
                    omittedFiles.insert("recordings/\(URL(fileURLWithPath: path).lastPathComponent)")
                }
            }

            manifest.append(
                ManifestRow(
                    id: idString,
                    date: dateString,
                    engine: entry.engine,
                    injected: entry.injected,
                    failed: entry.failed,
                    savedWithoutInsertion: entry.savedWithoutInsertion,
                    audioFile: audioFile,
                    transcriptFile: transcriptFile
                )
            )
        }

        for (path, name) in packagedAudio.sorted(by: { $0.value < $1.value }) where !linkedPaths.contains(path) {
            manifest.append(
                ManifestRow(
                    id: "orphan-\(name)",
                    date: "",
                    engine: "",
                    injected: false,
                    failed: false,
                    savedWithoutInsertion: false,
                    audioFile: name,
                    transcriptFile: nil
                )
            )
        }
        guard !packagedAudio.isEmpty || transcriptCount > 0 else {
            throw ExportError.stagingFailed("None of the selected audio or transcripts could be included.")
        }

        if !omittedFiles.isEmpty, fileManager.fileExists(atPath: destination.path) {
            throw ExportError.stagingFailed(
                "Some files were unavailable. The existing archive was kept. Choose a new name to export the available files."
            )
        }

        let manifestURL = staging.appendingPathComponent("manifest.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(manifest)
            try data.write(to: manifestURL, options: .atomic)
        } catch {
            throw ExportError.stagingFailed(error.localizedDescription)
        }

        do {
            try runArchiveTool(zipExecutableURL, arguments: ["-rq", archive.path, "."], directory: staging)
            try runArchiveTool(URL(fileURLWithPath: "/usr/bin/unzip"), arguments: ["-tq", archive.path], directory: parent)
            guard rename(archive.path, destination.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch let error as ExportError {
            throw error
        } catch {
            throw ExportError.zipFailed(error.localizedDescription)
        }

        return ExportResult(
            audioCount: packagedAudio.count,
            transcriptCount: transcriptCount,
            omittedFiles: omittedFiles.sorted()
        )
    }

    private static func discardPartialFile(at url: URL, fileManager: FileManager) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            throw ExportError.stagingFailed("A partially copied file could not be removed.")
        }
    }

    private static func runArchiveTool(_ tool: URL, arguments: [String], directory: URL) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let details = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = (String(data: details, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExportError.zipFailed(message.isEmpty ? "Archive tool exited with code \(process.terminationStatus)." : message)
        }
    }

    // MARK: - Private

    static func prune(
        maxCount: Int,
        maxBytes: Int64,
        keepPaths: Set<String>,
        in directory: URL
    ) {
        lock.withLock {
            pruneLocked(maxCount: maxCount, maxBytes: maxBytes, keepPaths: keepPaths, in: directory)
        }
    }

    private static func pruneLocked(
        maxCount: Int,
        maxBytes: Int64,
        keepPaths: Set<String>,
        in directory: URL
    ) {
        guard let urls = try? listedRecordings(in: directory) else { return }
        // Normalize so /var vs /private/var (and symlink forms) still protect.
        let protected = Set(keepPaths.map { normalizedPath($0) }).union(activeUses.keys)

        // Newest first (same order as listedRecordings).
        // Count prune: among unprotected, keep only the newest maxCount.
        var keptUnprotected = 0
        var survivors: [URL] = []
        for url in urls {
            if protected.contains(normalizedPath(url.path)) {
                survivors.append(url)
                continue
            }
            keptUnprotected += 1
            if keptUnprotected <= maxCount {
                survivors.append(url)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }

        // Size prune: drop oldest unprotected until under budget.
        // Work oldest-first among unprotected survivors.
        func fileSize(_ url: URL) -> Int64 {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            return Int64(values?.fileSize ?? 0)
        }

        var total = survivors.reduce(Int64(0)) { $0 + fileSize($1) }
        guard maxBytes > 0, total > maxBytes else { return }

        // Decorate-sort-undecorate: one `resourceValues` per file. Fetching
        // inside the comparator costs O(n log n) syscalls, which was invisible
        // at the old five-file ring and is not once the size budget governs.
        let unprotectedOldestFirst = survivors
            .filter { !protected.contains(normalizedPath($0.path)) }
            .map { (url: $0, date: modificationDate(of: $0)) }
            .sorted { $0.date < $1.date }
            .map(\.url)

        for url in unprotectedOldestFirst {
            guard total > maxBytes else { break }
            let size = fileSize(url)
            if (try? FileManager.default.removeItem(at: url)) != nil { total -= size }
        }
    }

    static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private static func modificationDate(of url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast
    }

    /// Newest first. Reads each modification date exactly once — see the note on
    /// the size-prune sort above; this runs after every dictation.
    private static func listedRecordings(in directory: URL) throws -> [URL] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        return urls
            .filter {
                guard let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
                return values.isRegularFile == true && values.isSymbolicLink != true
            }
            .map { (url: $0, date: modificationDate(of: $0)) }
            .sorted { $0.date > $1.date }
            .map(\.url)
    }
}
