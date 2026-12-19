import AVFoundation
import CryptoKit
import Darwin
import Foundation
import os.log

// MARK: - Errors

enum CohereError: Error, LocalizedError, Equatable {
    case runtimeInstallFailed(String)
    case checksumMismatch(String)
    case runtimeNotInstalled
    case modelNotDownloaded(String)
    case scriptNotFound
    case workerLaunchFailed(String)
    case workerExited(String)
    case workerError(String)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .runtimeInstallFailed(let detail):
            return "Setting up the Cohere runtime failed: \(detail)"
        case .checksumMismatch(let name):
            return "The downloaded \(name) did not match its expected checksum, so it was discarded. Check your connection and press Download again."
        case .runtimeNotInstalled:
            return "The Cohere runtime is not installed yet. Open Settings → Models and press Download for the Cohere model."
        case .modelNotDownloaded(let name):
            return "\(name) is not downloaded. Open Settings → Models and press Download."
        case .scriptNotFound:
            return "The Cohere worker script (cohere_worker.py) is missing from the app bundle."
        case .workerLaunchFailed(let detail):
            return "Could not start the Cohere worker: \(detail)"
        case .workerExited(let detail):
            return "The Cohere worker stopped unexpectedly\(detail.isEmpty ? "." : ": \(detail)")"
        case .workerError(let detail):
            return "Cohere transcription failed: \(detail)"
        case .downloadFailed(let detail):
            return "Cohere model download failed: \(detail)"
        }
    }
}

/// A file Murmur downloads at runtime, pinned to a URL and SHA-256.
struct PinnedDownload: Equatable {
    let name: String
    let url: URL
    let sha256: String
}

enum CohereRuntimeLog {
    static let logger = Logger(subsystem: "com.matt.voice-dictation", category: "cohere")
}

// MARK: - Runtime (private Python + venv + paths)

/// Everything Murmur needs on disk to run Cohere Transcribe 2 through MLX:
/// a private Python venv containing a pinned `mlx-audio`, plus an isolated
/// Hugging Face cache for the model weights. Nothing here touches the user's
/// own Python packages or `~/.cache/huggingface`.
enum CohereRuntime {

    // MARK: Pinned downloads
    //
    // Everything Murmur fetches to build the runtime is pinned to an exact URL
    // AND a SHA-256 that is verified before the file is used, so a moved tag,
    // a tampered mirror or a truncated download can never become code that runs.

    /// Self-contained CPython (python-build-standalone, Apple Silicon). Murmur
    /// never relies on, or touches, any Python the user has installed.
    static let pythonArchive = PinnedDownload(
        name: "Python \(pythonVersion)",
        url: URL(string: "https://github.com/astral-sh/python-build-standalone/releases/download/\(pythonBuildTag)/cpython-\(pythonVersion)+\(pythonBuildTag)-aarch64-apple-darwin-install_only_stripped.tar.gz")!,
        sha256: "36a3944fac60849b70a557f7b3ae6bbe71ffd8776a903b836e9517067de83f65"
    )
    static let pythonVersion = "3.12.16"
    static let pythonBuildTag = "20261201"

    /// `mlx-audio` source at the commit that contains `cohere_asr_v2`
    /// (Blaizzy/mlx-audio PR #1281, merged 2026-12-07). Installed from this
    /// archive, not from git, so the machine needs no git/Xcode tools. PyPI
    /// releases do not include Cohere Transcribe 2 yet; once one does, swap
    /// this for a pinned version and bump `installMarkerVersion`.
    static let mlxAudioCommit = "41fef3e98702bf59c75f2994a6227afdffefa62d"
    static let mlxAudioArchive = PinnedDownload(
        name: "mlx-audio",
        url: URL(string: "https://codeload.github.com/Blaizzy/mlx-audio/tar.gz/\(mlxAudioCommit)")!,
        sha256: "925260fa54a5a740d191e30732d27d5e485fd5106657170629b3ff4981c704d0"
    )

    /// Bump when any pin changes so existing runtimes are rebuilt.
    static var installMarkerVersion: String { "\(pythonVersion)-\(pythonBuildTag)-\(mlxAudioCommit.prefix(12))-l2" }  // l2 = dependency lock revision

    // MARK: Paths
    //
    // Layout: `Cohere/runtime/<version>-<build>/{python,venv,.installed}`. A
    // python venv records absolute paths and cannot be moved, so an upgrade or
    // repair is built in its own brand-new directory at its final location.
    // Only when it is complete and verified does it become the active runtime,
    // and only then are older ones removed. A failed, cancelled or offline
    // upgrade therefore never touches the runtime that already works.
    // Installs from before this layout (`Cohere/python`, `Cohere/venv`,
    // `Cohere/.installed-<version>`) are still recognised as runtimes.

    static var rootDirectory: URL {
        VoicePaths.applicationSupportVoiceDirectory.appendingPathComponent("Cohere", isDirectory: true)
    }
    static var runtimesDirectory: URL { rootDirectory.appendingPathComponent("runtime", isDirectory: true) }
    static var hubDirectory: URL { rootDirectory.appendingPathComponent("hub", isDirectory: true) }

    /// One complete runtime on disk (private Python + venv with `mlx-audio`).
    struct InstalledRuntime: Equatable {
        let directory: URL
        let version: String
        var pythonDirectory: URL { directory.appendingPathComponent("python", isDirectory: true) }
        var basePython: URL { pythonDirectory.appendingPathComponent("bin/python3") }
        var venvDirectory: URL { directory.appendingPathComponent("venv", isDirectory: true) }
        var venvPython: URL { venvDirectory.appendingPathComponent("bin/python3") }
        var markerFile: URL { directory.appendingPathComponent(".installed") }
    }

    /// Every complete runtime under `root`: those matching the pinned version
    /// first, then the rest newest first.
    static func installedRuntimes(in root: URL, preferring version: String = installMarkerVersion) -> [InstalledRuntime] {
        let fm = FileManager.default
        var found: [(runtime: InstalledRuntime, modified: Date)] = []

        let runtimes = root.appendingPathComponent("runtime", isDirectory: true)
        let children = (try? fm.contentsOfDirectory(at: runtimes, includingPropertiesForKeys: nil)) ?? []
        for directory in children {
            var candidate = InstalledRuntime(directory: directory, version: "")
            guard let raw = try? String(contentsOf: candidate.markerFile, encoding: .utf8) else { continue }
            let marker = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !marker.isEmpty else { continue }
            candidate = InstalledRuntime(directory: directory, version: marker)
            guard fm.isExecutableFile(atPath: candidate.venvPython.path) else { continue }
            found.append((candidate, modificationDate(candidate.markerFile)))
        }

        // Pre-`runtime/` installs: `.installed-<version>` beside `python/` and `venv/`.
        let rootNames = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        for name in rootNames where name.hasPrefix(".installed-") {
            let legacy = InstalledRuntime(directory: root, version: String(name.dropFirst(".installed-".count)))
            guard fm.isExecutableFile(atPath: legacy.venvPython.path) else { continue }
            found.append((legacy, modificationDate(root.appendingPathComponent(name))))
        }

        return found.sorted { lhs, rhs in
            let lhsCurrent = lhs.runtime.version == version
            let rhsCurrent = rhs.runtime.version == version
            if lhsCurrent != rhsCurrent { return lhsCurrent }
            return lhs.modified > rhs.modified
        }.map(\.runtime)
    }

    private static func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// The runtime to use right now: the first complete one that has not
    /// failed its import check. Falls back to an older runtime when the pinned
    /// version is not installed (yet), so an interrupted upgrade never leaves
    /// the person without a local engine.
    static var activeRuntime: InstalledRuntime? {
        let broken = health.brokenPaths
        return installedRuntimes(in: rootDirectory).first { !broken.contains($0.directory.path) }
    }

    /// Where the next install is built. Never an existing directory.
    static func newBuildDirectory(in root: URL = rootDirectory) -> URL {
        root.appendingPathComponent("runtime", isDirectory: true)
            .appendingPathComponent("\(installMarkerVersion)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    }

    /// Placeholder used when nothing is installed, so callers get a path that
    /// simply does not exist instead of an optional.
    private static var missingVenvPython: URL {
        runtimesDirectory.appendingPathComponent("none/venv/bin/python3")
    }
    static var venvPython: URL { activeRuntime?.venvPython ?? missingVenvPython }

    static var isInstalled: Bool { activeRuntime != nil }

    enum EngineStatus: Equatable {
        case ready, updating, broken, notInstalled

        var summary: String {
            switch self {
            case .ready:
                return "Ready. Reinstalling keeps your downloaded models."
            case .updating:
                return "Ready. A newer version installs in the background; the current one keeps working until then."
            case .broken:
                return "Damaged: it failed its self-check. Reinstall to fix it. Your downloaded models are kept."
            case .notInstalled:
                return "Not installed yet. It also sets up on its own when you download a Cohere model."
            }
        }
    }

    static var engineStatus: EngineStatus {
        if isInstalled { return hasOlderRuntimeOnly ? .updating : .ready }
        return health.brokenPaths.isEmpty ? .notInstalled : .broken
    }

    /// A working runtime is present but older than the one this app pins.
    static var hasOlderRuntimeOnly: Bool {
        guard let active = activeRuntime else { return false }
        return active.version != installMarkerVersion
    }

    static func resolveScriptURL(bundledURL: URL?, appBundleURL: URL) -> URL? {
        if let bundledURL { return bundledURL }
        #if DEBUG
        let devScriptURL = appBundleURL.deletingLastPathComponent()
            .appendingPathComponent("cohere_worker.py")
        if FileManager.default.fileExists(atPath: devScriptURL.path) {
            return devScriptURL
        }
        #endif
        return nil
    }

    static func scriptURL() -> URL? {
        resolveScriptURL(
            bundledURL: Bundle.main.url(forResource: "cohere_worker", withExtension: "py"),
            appBundleURL: Bundle.main.bundleURL
        )
    }

    /// Environment shared by the installer, the worker and the downloader.
    /// Built from an allow-list, never inherited wholesale, so `PYTHON*`,
    /// `PIP_*`, `DYLD_*` or `HF_ENDPOINT` set in the launching environment
    /// cannot steer code that runs inside Murmur's process tree.
    static func environment(offline: Bool) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8",
        ]
        // Proxies and corporate CAs must keep working for the downloads.
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                    "http_proxy", "https_proxy", "all_proxy", "no_proxy",
                    "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE"] {
            if let value = inherited[key] { env[key] = value }
        }
        env["HF_HOME"] = rootDirectory.appendingPathComponent("hf", isDirectory: true).path
        env["HF_HUB_CACHE"] = hubDirectory.path
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONNOUSERSITE"] = "1"
        if offline { env["HF_HUB_OFFLINE"] = "1" }
        return env
    }

    // MARK: Pure helpers (unit-tested)

    /// Lower-case hex SHA-256 of a file, streamed so large archives never sit in memory.
    static func sha256Hex(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `models--<org>--<name>` folder name Hugging Face uses in its hub cache.
    static func hubFolderName(forRepo repo: String) -> String {
        "models--" + repo.replacingOccurrences(of: "/", with: "--")
    }

    /// Whether `repo` has a complete snapshot in `hub` (refs/main resolves to a
    /// snapshot whose config, tokenizer and weights are all non-empty regular
    /// files). Returns total on-disk bytes of that repo's cache folder.
    static func snapshotInfo(repo: String, hub: URL, revision expected: String? = nil) -> (complete: Bool, bytes: Int64?) {
        let fm = FileManager.default
        let repoDir = hub.appendingPathComponent(hubFolderName(forRepo: repo), isDirectory: true)
        guard let ref = try? String(contentsOf: repoDir.appendingPathComponent("refs/main"), encoding: .utf8) else {
            return (false, nil)
        }
        let revision = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard revision.count == 40, revision.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            return (false, nil)
        }
        if let expected, expected != revision { return (false, nil) }
        let snapshot = repoDir.appendingPathComponent("snapshots/\(revision)", isDirectory: true)
        for name in ["config.json", "tokenizer.json", "model.safetensors"] {
            // Snapshots symlink into blobs/; resolve so broken links and
            // unfinished downloads never count as payload.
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
        // A file can be non-empty and still truncated or damaged. These checks
        // read only the headers, so they are cheap enough for every status poll.
        guard jsonObjectIsComplete(snapshot.appendingPathComponent("tokenizer.json").resolvingSymlinksInPath()),
              safetensorsIsComplete(snapshot.appendingPathComponent("model.safetensors").resolvingSymlinksInPath()) else {
            return (false, nil)
        }
        return (true, directorySize(repoDir))
    }

    /// Structural check of a `.safetensors` file: an 8-byte little-endian
    /// header length, a JSON header, and tensor data that ends exactly at the
    /// end of the file. A truncated or overwritten download fails this.
    static func safetensorsIsComplete(_ file: URL) -> Bool {
        // Size comes from the open file: URL resource values are cached per URL
        // and would not notice a file that was rewritten since.
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 8, (try? handle.seek(toOffset: 0)) != nil else { return false }
        guard let prefix = try? handle.read(upToCount: 8), prefix.count == 8 else { return false }
        var headerLength: UInt64 = 0
        for (index, byte) in prefix.enumerated() { headerLength |= UInt64(byte) << (8 * UInt64(index)) }
        guard headerLength > 1, headerLength <= 64 * 1024 * 1024, 8 + headerLength <= size,
              let headerData = try? handle.read(upToCount: Int(headerLength)),
              UInt64(headerData.count) == headerLength,
              let header = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] else {
            return false
        }
        var dataEnd: UInt64 = 0
        var tensors = 0
        for (name, value) in header where name != "__metadata__" {
            guard let entry = value as? [String: Any],
                  let offsets = entry["data_offsets"] as? [NSNumber], offsets.count == 2,
                  offsets[0].int64Value >= 0, offsets[1].int64Value >= offsets[0].int64Value else { return false }
            dataEnd = max(dataEnd, UInt64(offsets[1].int64Value))
            tensors += 1
        }
        return tensors > 0 && 8 + headerLength + dataEnd == size
    }

    /// Cheap truncation check for a JSON object file: it must start with `{`
    /// and end with `}` (ignoring whitespace).
    static func jsonObjectIsComplete(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1), head.first == UInt8(ascii: "{") else { return false }
        guard let end = try? handle.seekToEnd(), end > 0 else { return false }
        let tailLength = min(end, 64)
        guard (try? handle.seek(toOffset: end - tailLength)) != nil,
              let tail = try? handle.read(upToCount: Int(tailLength)) else { return false }
        let whitespace: Set<UInt8> = [0x20, 0x0A, 0x0D, 0x09]
        guard let last = tail.last(where: { !whitespace.contains($0) }) else { return false }
        return last == UInt8(ascii: "}")
    }

    enum WeightsHealth: Equatable {
        case absent       // nothing cached for this model
        case incomplete   // a download that never finished; resuming fixes it
        case damaged      // looks complete but is truncated or fails its checksum
        case healthy
    }

    /// Full integrity check for one model's cached weights, for the repair
    /// path (hashing a few GB takes seconds, so it is not run on every poll).
    /// Hugging Face names large-file blobs after their SHA-256, so a blob
    /// whose content does not hash to its own name is damaged.
    static func weightsHealth(repo: String, hub: URL, revision: String? = nil) -> WeightsHealth {
        let repoDir = hub.appendingPathComponent(hubFolderName(forRepo: repo), isDirectory: true)
        guard FileManager.default.fileExists(atPath: repoDir.path) else { return .absent }
        if snapshotInfo(repo: repo, hub: hub, revision: revision).complete {
            if blobChecksumsMatch(repo: repo, hub: hub) { return .healthy }
            return .damaged
        }
        // Not complete: damaged if the three files are all present (non-empty)
        // yet fail the structural checks; otherwise it is a partial download.
        return filesPresentButInvalid(repo: repo, hub: hub) ? .damaged : .incomplete
    }

    private static func snapshotDirectory(repo: String, hub: URL) -> URL? {
        let repoDir = hub.appendingPathComponent(hubFolderName(forRepo: repo), isDirectory: true)
        guard let ref = try? String(contentsOf: repoDir.appendingPathComponent("refs/main"), encoding: .utf8) else { return nil }
        let revision = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !revision.isEmpty else { return nil }
        return repoDir.appendingPathComponent("snapshots/\(revision)", isDirectory: true)
    }

    private static func filesPresentButInvalid(repo: String, hub: URL) -> Bool {
        guard let snapshot = snapshotDirectory(repo: repo, hub: hub) else { return false }
        let weights = snapshot.appendingPathComponent("model.safetensors").resolvingSymlinksInPath()
        let size = (try? weights.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        // An unfinished download has no final weights file yet (the partial
        // lives in blobs/*.incomplete); a final file that fails the check is damage.
        if size > 0 && !safetensorsIsComplete(weights) { return true }
        let tokenizer = snapshot.appendingPathComponent("tokenizer.json").resolvingSymlinksInPath()
        let tokenizerSize = (try? tokenizer.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return tokenizerSize > 0 && !jsonObjectIsComplete(tokenizer)
    }

    private static func blobChecksumsMatch(repo: String, hub: URL) -> Bool {
        guard let snapshot = snapshotDirectory(repo: repo, hub: hub) else { return false }
        for name in ["config.json", "tokenizer.json", "model.safetensors"] {
            let blob = snapshot.appendingPathComponent(name).resolvingSymlinksInPath()
            let expected = blob.lastPathComponent
            // Only LFS blobs are named by SHA-256 (64 hex digits).
            guard expected.count == 64, expected.allSatisfy({ "0123456789abcdef".contains($0) }) else { continue }
            guard let actual = try? sha256Hex(of: blob), actual == expected else { return false }
        }
        return true
    }

    static func directorySize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else { return 0 }
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true, let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    /// True when the runtime AND `model`'s weights are both ready to use.
    static func isReady(_ model: LocalModel) -> (ready: Bool, bytes: Int64?) {
        guard let repo = model.cohereRepoID else { return (false, nil) }
        let info = snapshotInfo(repo: repo, hub: hubDirectory, revision: model.cohereRevision)
        return (isInstalled && info.complete, info.complete ? info.bytes : nil)
    }

    /// Deletes one model's cached weights. Never touches the venv or other models.
    static func deleteModel(_ model: LocalModel) {
        guard let repo = model.cohereRepoID else { return }
        let dir = hubDirectory.appendingPathComponent(hubFolderName(forRepo: repo), isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Install

    /// Installs the runtime when none is usable. Serialized and idempotent:
    /// concurrent callers share one install.
    static func ensureInstalled() async throws {
        try await CohereInstaller.shared.run(.ifMissing)
    }

    /// Builds the pinned runtime beside the current one when the current one is
    /// older. The old runtime keeps working until the new one is verified.
    static func upgradeIfStale() async throws {
        try await CohereInstaller.shared.run(.ifStale)
    }

    /// Repair: builds a fresh runtime and swaps it in only when it passes the
    /// import check. A failed attempt (offline, disk full) changes nothing.
    static func reinstall() async throws {
        try await CohereInstaller.shared.run(.force)
    }

    enum InstallMode: Equatable { case ifMissing, ifStale, force }

    static func needsInstall(_ mode: InstallMode) -> Bool {
        switch mode {
        case .ifMissing: return !isInstalled
        case .ifStale: return !isInstalled || hasOlderRuntimeOnly
        case .force: return true
        }
    }

    fileprivate static func performInstall() async throws {
        // While this runs, no sweep may retire a runtime (or this build).
        health.beginUse()
        var useEnded = false
        defer { if !useEnded { health.endUse() } }
        let fm = FileManager.default
        try fm.createDirectory(
            at: runtimesDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDirectory.path)
        // Keep the runtime out of Time Machine / iCloud-style backups.
        var root = rootDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)

        // Leftovers of a build that crashed or was cancelled hard (no marker).
        removeUnfinishedBuilds()

        let build = newBuildDirectory()
        var finished = false
        defer { if !finished { try? fm.removeItem(at: build) } }
        try fm.createDirectory(at: build, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let runtime = InstalledRuntime(directory: build, version: installMarkerVersion)

        let work = fm.temporaryDirectory.appendingPathComponent("murmur-cohere-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        // 1. Standalone Python (verified, then unpacked to <build>/python).
        let pythonTar = try await fetchVerified(pythonArchive, into: work)
        let unpack = work.appendingPathComponent("python-unpacked", isDirectory: true)
        try fm.createDirectory(at: unpack, withIntermediateDirectories: true)
        let tar = try await CohereProcess.run(
            executable: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-xzf", pythonTar.path, "-C", unpack.path],
            timeout: 300
        )
        guard tar.status == 0 else {
            throw CohereError.runtimeInstallFailed("could not unpack Python (\(tar.errorTail))")
        }
        // install_only archives contain a single top-level `python/` directory.
        let unpackedPython = unpack.appendingPathComponent("python", isDirectory: true)
        guard fm.isExecutableFile(atPath: unpackedPython.appendingPathComponent("bin/python3").path) else {
            throw CohereError.runtimeInstallFailed("the Python archive had an unexpected layout")
        }
        try fm.moveItem(at: unpackedPython, to: runtime.pythonDirectory)

        // 2. Private venv on that Python.
        let venv = try await CohereProcess.run(
            executable: runtime.basePython,
            arguments: ["-m", "venv", runtime.venvDirectory.path],
            timeout: 120
        )
        guard venv.status == 0 else {
            throw CohereError.runtimeInstallFailed("could not create a Python environment (\(venv.errorTail))")
        }

        // 3. Dependencies from the bundled, hash-locked wheel list (pip refuses
        //    any file whose SHA-256 is not listed), then mlx-audio itself from
        //    the verified source archive, without resolving anything else.
        guard let lock = Bundle.main.url(forResource: "cohere_requirements", withExtension: "lock") else {
            throw CohereError.runtimeInstallFailed("the dependency lock file is missing from the app bundle")
        }
        let deps = try await CohereProcess.run(
            executable: runtime.venvPython,
            arguments: ["-I", "-m", "pip", "--isolated", "install", "--disable-pip-version-check", "--no-input",
                        "--only-binary", ":all:", "--require-hashes", "--no-deps", "-r", lock.path],
            timeout: 1200
        )
        guard deps.status == 0 else {
            throw CohereError.runtimeInstallFailed("dependency install failed (\(deps.errorTail))")
        }
        let mlxTar = try await fetchVerified(mlxAudioArchive, into: work, fileName: "mlx-audio.tar.gz")
        let pip = try await CohereProcess.run(
            executable: runtime.venvPython,
            arguments: ["-I", "-m", "pip", "--isolated", "install", "--disable-pip-version-check", "--no-input",
                        "--no-deps", "--no-build-isolation", mlxTar.path],
            timeout: 600
        )
        guard pip.status == 0 else {
            throw CohereError.runtimeInstallFailed("pip install failed (\(pip.errorTail))")
        }

        // 4. The new runtime must import Cohere Transcribe 2 before it can be
        //    used. Only then is the marker written, which is what makes it a
        //    candidate runtime at all.
        let check = await smokeTest(runtime)
        guard check.ok else {
            throw CohereError.runtimeInstallFailed("installed mlx-audio does not include Cohere Transcribe 2 (\(check.detail))")
        }
        try Task.checkCancellation()
        guard fm.createFile(atPath: runtime.markerFile.path, contents: Data(installMarkerVersion.utf8)) else {
            throw CohereError.runtimeInstallFailed("could not write the install marker")
        }
        finished = true
        health.markVerified(build.path)

        // 5. The swap is done (the new runtime now sorts first). Retire the
        //    old ones, unless a dictation still has one open: the next launch
        //    sweeps them instead.
        health.endUse()
        useEnded = true
        if await CohereWorker.shared.shutdownIfIdle() {
            sweepSupersededIfQuiet(keeping: runtime)
        }
    }

    /// Removes runtime directories that never got a marker.
    static func removeUnfinishedBuilds(in root: URL = rootDirectory) {
        if let trash = moveUnfinishedBuildsToTrash(in: root) { try? FileManager.default.removeItem(at: trash) }
    }

    /// Quiet-only variant for launch upkeep (an unfinished directory may be a
    /// build being written right now). Renames under the lock, deletes after.
    static func removeUnfinishedBuildsIfQuiet(in root: URL = rootDirectory) {
        guard let outcome = health.runIfQuiet({ moveUnfinishedBuildsToTrash(in: root) }) else { return }
        if let trash = outcome { try? FileManager.default.removeItem(at: trash) }
        // A trash folder left by a crash between rename and delete.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(".trash-") {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    private static func moveUnfinishedBuildsToTrash(in root: URL) -> URL? {
        let fm = FileManager.default
        let runtimes = root.appendingPathComponent("runtime", isDirectory: true)
        let victims = ((try? fm.contentsOfDirectory(at: runtimes, includingPropertiesForKeys: nil)) ?? []).filter {
            !fm.fileExists(atPath: InstalledRuntime(directory: $0, version: "").markerFile.path)
        }
        return moveToTrash(victims, in: root)
    }

    /// Renames `victims` into a fresh `.trash-*` folder (instant); the caller
    /// deletes it once any lock is released.
    private static func moveToTrash(_ victims: [URL], in root: URL) -> URL? {
        let fm = FileManager.default
        let existing = victims.filter { fm.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return nil }
        let trash = root.appendingPathComponent(".trash-\(UUID().uuidString.prefix(8))", isDirectory: true)
        guard (try? fm.createDirectory(at: trash, withIntermediateDirectories: true)) != nil else { return nil }
        for (index, victim) in existing.enumerated() {
            try? fm.moveItem(at: victim, to: trash.appendingPathComponent("\(index)-\(victim.lastPathComponent)"))
        }
        return trash
    }

    /// Deletes every runtime except `keeping`: other `runtime/` builds and the
    /// pre-`runtime/` layout. Never touches the model cache. The victims are
    /// first renamed into a trash folder (instant), then deleted.
    static func sweepSuperseded(keeping: InstalledRuntime, in root: URL = rootDirectory) {
        let trash = moveSupersededToTrash(keeping: keeping, in: root)
        if let trash { try? FileManager.default.removeItem(at: trash) }
    }

    /// Same, but only while no install or download is using a runtime; the
    /// check and the renames happen under one lock so nothing can start in
    /// between. Skipped sweeps are retried at the next launch.
    @discardableResult
    static func sweepSupersededIfQuiet(keeping: InstalledRuntime, in root: URL = rootDirectory) -> Bool {
        guard let outcome = health.runIfQuiet({ moveSupersededToTrash(keeping: keeping, in: root) }) else { return false }
        if let trash = outcome { try? FileManager.default.removeItem(at: trash) }
        return true
    }

    private static func moveSupersededToTrash(keeping: InstalledRuntime, in root: URL) -> URL? {
        let fm = FileManager.default
        var victims: [URL] = []
        let runtimes = root.appendingPathComponent("runtime", isDirectory: true)
        for directory in (try? fm.contentsOfDirectory(at: runtimes, includingPropertiesForKeys: nil)) ?? []
        where directory.standardizedFileURL != keeping.directory.standardizedFileURL {
            victims.append(directory)
        }
        if keeping.directory.standardizedFileURL != root.standardizedFileURL {
            victims.append(root.appendingPathComponent("python", isDirectory: true))
            victims.append(root.appendingPathComponent("venv", isDirectory: true))
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(".installed-") {
                victims.append(root.appendingPathComponent(name))
            }
        }
        return moveToTrash(victims, in: root)
    }

    // MARK: Health

    /// What the import check has learned this launch, per runtime directory.
    final class RuntimeHealth: @unchecked Sendable {
        private let lock = NSLock()
        private var verified = Set<String>()
        private var broken = Set<String>()
        func markVerified(_ path: String) { lock.lock(); verified.insert(path); broken.remove(path); lock.unlock() }
        func markBroken(_ path: String) { lock.lock(); broken.insert(path); verified.remove(path); lock.unlock() }
        func isVerified(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return verified.contains(path) }
        var brokenPaths: Set<String> { lock.lock(); defer { lock.unlock() }; return broken }
        func reset() { lock.lock(); verified.removeAll(); broken.removeAll(); lock.unlock() }

        // Work that runs a runtime's Python outside the worker (an install in
        // progress, a model download). Runtimes are only retired while none runs.
        private var users = 0
        func beginUse() { lock.lock(); users += 1; lock.unlock() }
        func endUse() { lock.lock(); users = max(0, users - 1); lock.unlock() }
        var isBusy: Bool { lock.lock(); defer { lock.unlock() }; return users > 0 }
        /// Runs `work` only if nothing is using a runtime, and holds off new
        /// users while it does. `work` must be quick (renames, no deletion).
        func runIfQuiet<T>(_ work: () -> T) -> T? {
            lock.lock(); defer { lock.unlock() }
            guard users == 0 else { return nil }
            return work()
        }
    }
    static let health = RuntimeHealth()

    /// Starts the runtime's own Python and imports the Cohere model code.
    /// Catches a damaged venv, a half-upgraded package and a missing
    /// interpreter. Loads no weights, so it is cheap and frees its memory at once.
    static func smokeTest(_ runtime: InstalledRuntime) async -> (ok: Bool, detail: String) {
        guard FileManager.default.isExecutableFile(atPath: runtime.venvPython.path) else {
            return (false, "the Python interpreter is missing")
        }
        do {
            let result = try await CohereProcess.run(
                executable: runtime.venvPython,
                arguments: ["-I", "-c", "import mlx_audio.stt.models.cohere_asr_v2"],
                environment: environment(offline: true),
                timeout: 120
            )
            return (result.status == 0, result.errorTail)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Both model scans and launch maintenance can arrive together. All
    /// callers share one import, including its health updates and fallback.
    actor RuntimeVerifier {
        private var pending: Task<Void, Never>?

        func run(_ check: @escaping @Sendable () async -> Void) async {
            if let pending { return await pending.value }
            let task = Task { await check() }
            pending = task
            await task.value
            pending = nil
        }
    }
    private static let verifier = RuntimeVerifier()

    /// Runs the import check on the active runtime once per launch. A runtime
    /// that fails it stops counting as installed, which is what lets Download
    /// and "Reinstall local engine" rebuild it; an older runtime that passes
    /// takes over meanwhile.
    static func verifyActiveRuntime() async {
        await verifier.run { await checkActiveRuntime() }
    }

    private static func checkActiveRuntime() async {
        health.beginUse()
        defer { health.endUse() }
        while let runtime = activeRuntime {
            if health.isVerified(runtime.directory.path) { return }
            let check = await smokeTest(runtime)
            if Task.isCancelled { return }
            if check.ok {
                health.markVerified(runtime.directory.path)
                return
            }
            CohereRuntimeLog.logger.error("Cohere runtime failed its import check: \(check.detail, privacy: .public)")
            health.markBroken(runtime.directory.path)
        }
    }

    /// Launch-time upkeep: verify, retire superseded runtimes, and quietly
    /// build the pinned runtime beside an older one. Never throws; a failure
    /// (offline, no space) leaves the working runtime in place.
    static func maintain() async {
        await verifyActiveRuntime()
        guard let active = activeRuntime else { return }
        if active.version == installMarkerVersion {
            // Only while no install or download is running: an unfinished
            // build directory may be one that is being written right now.
            removeUnfinishedBuildsIfQuiet()
            sweepSupersededIfQuiet(keeping: active)
        } else {
            do { try await upgradeIfStale() } catch {
                CohereRuntimeLog.logger.error("Cohere runtime upgrade deferred: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Downloads `pin` into `directory` and returns it only if its SHA-256
    /// matches; a mismatch deletes the file and throws.
    static func fetchVerified(
        _ pin: PinnedDownload,
        into directory: URL,
        fileName: String? = nil,
        session: URLSession = .shared
    ) async throws -> URL {
        let destination = directory.appendingPathComponent(fileName ?? pin.url.lastPathComponent)
        let temp: URL
        let response: URLResponse
        do {
            (temp, response) = try await session.download(from: pin.url)
        } catch {
            throw CohereError.runtimeInstallFailed("could not download \(pin.name): \(error.localizedDescription)")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: temp)
            throw CohereError.runtimeInstallFailed("downloading \(pin.name) returned HTTP \(http.statusCode)")
        }
        let actual = try sha256Hex(of: temp)
        guard actual == pin.sha256 else {
            try? FileManager.default.removeItem(at: temp)
            throw CohereError.checksumMismatch(pin.name)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }

    // MARK: Download

    /// Downloads `model`'s weights into the private hub cache, reporting 0…1.
    /// Resumable: a cancelled or failed download keeps its partial blobs.
    static func downloadModel(
        _ model: LocalModel,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let repo = model.cohereRepoID else { return }
        guard let script = scriptURL() else { throw CohereError.scriptNotFound }
        // The downloader runs the active runtime's Python: keep it in place.
        health.beginUse()
        defer { health.endUse() }
        try FileManager.default.createDirectory(
            at: hubDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )

        let outcome = CohereDownloadOutcome()
        let reader = CohereLineReader { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if let fraction = object["progress"] as? Double { progress(min(max(fraction, 0), 1)) }
            if object["done"] as? Bool == true { outcome.markDone() }
            if let error = object["error"] as? String { outcome.setError(error) }
        }

        let process = Process()
        process.executableURL = venvPython
        process.arguments = ["-I", script.path, "download", repo, model.cohereRevision]
        process.environment = environment(offline: false)
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let stderrTail = CohereTail()
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { stderrTail.append(data) }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { reader.feed(data) }
        }

        let box = CohereProcessBox()
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { finished in
                    stdout.fileHandleForReading.readabilityHandler = nil
                    if let rest = try? stdout.fileHandleForReading.readToEnd() { reader.feed(rest) }
                    reader.flush()
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                    box.set(process)
                    if Task.isCancelled { box.terminate() }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            box.terminate()
        }
        try Task.checkCancellation()

        if let message = outcome.error { throw CohereError.downloadFailed(message) }
        guard status == 0, outcome.isDone else {
            throw CohereError.downloadFailed(stderrTail.text.isEmpty ? "exit code \(status)" : stderrTail.text)
        }
    }
}

// MARK: - Installer (serialized)

private actor CohereInstaller {
    static let shared = CohereInstaller()
    private var inFlight: Task<Void, Error>?
    /// Callers currently waiting on `inFlight`. The install is cancelled only
    /// when the last of them cancels, so one cancelled download cannot fail
    /// another that still needs the runtime.
    private var waiters = 0

    func run(_ mode: CohereRuntime.InstallMode) async throws {
        if !CohereRuntime.needsInstall(mode) { return }
        let task: Task<Void, Error>
        if let existing = inFlight {
            task = existing
        } else {
            task = Task { try await CohereRuntime.performInstall() }
            inFlight = task
        }
        waiters += 1
        defer {
            waiters -= 1
            if waiters == 0 { inFlight = nil }
        }
        // `task.value` does not throw when the caller is cancelled, so
        // forward cancellation (from the last waiter only) into the install.
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.waiterCancelled(task) }
        }
    }

    private func waiterCancelled(_ task: Task<Void, Error>) {
        // This waiter is still counted until its `defer` runs.
        if waiters <= 1 { task.cancel() }
    }
}

// MARK: - Small process helpers

private final class CohereProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var terminateRequested = false

    func set(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldTerminate = terminateRequested
        lock.unlock()
        if shouldTerminate { terminate() }
    }

    func terminate() {
        lock.lock()
        terminateRequested = true
        let process = self.process
        lock.unlock()
        guard let process, process.isRunning else { return }
        CohereProcessSignal.terminate(process)
    }
}

enum CohereProcessSignal {
    /// SIGTERM, then SIGKILL after a short grace. Signals the child's own
    /// process group only when the child owns it (the worker calls
    /// `setpgid(0, 0)`), never the app's group.
    static func terminate(_ process: Process, grace: TimeInterval = 0.5) {
        send(SIGTERM, to: process)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            if process.isRunning { send(SIGKILL, to: process) }
        }
    }

    /// SIGTERM, then SIGKILL if the process is still alive after `grace`,
    /// waiting on the calling thread. For app quit, where an async follow-up
    /// would never run.
    static func terminateNow(_ process: Process, grace: TimeInterval = 0.3) {
        send(SIGTERM, to: process)
        let deadline = Date().addingTimeInterval(grace)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        if process.isRunning { send(SIGKILL, to: process) }
    }

    private static func send(_ signal: Int32, to process: Process) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        if Darwin.getpgid(pid) == pid {
            _ = Darwin.kill(-pid, signal)
        } else {
            _ = Darwin.kill(pid, signal)
        }
    }
}

private final class CohereDownloadOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var message: String?
    func markDone() { lock.lock(); done = true; lock.unlock() }
    func setError(_ text: String) { lock.lock(); message = text; lock.unlock() }
    var isDone: Bool { lock.lock(); defer { lock.unlock() }; return done }
    var error: String? { lock.lock(); defer { lock.unlock() }; return message }
}

/// Bounded tail of a process's stderr, for error messages.
final class CohereTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int
    init(limit: Int = 2048) { self.limit = limit }
    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        if data.count > limit { data = data.suffix(limit) }
        lock.unlock()
    }
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Splits a byte stream into newline-terminated lines.
final class CohereLineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void) {
        self.onLine = onLine
    }

    func feed(_ data: Data) {
        var lines: [String] = []
        lock.lock()
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<newline]
            buffer = Data(buffer[buffer.index(after: newline)...])
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { lines.append(line) }
        }
        lock.unlock()
        lines.forEach(onLine)
    }

    /// Emits any trailing unterminated line.
    func flush() {
        lock.lock()
        let rest = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = Data()
        lock.unlock()
        if !rest.isEmpty { onLine(rest) }
    }
}

struct CohereProcessResult {
    let status: Int32
    let stdout: String
    let stderr: String

    /// Last few hundred characters of output, for error messages.
    var errorTail: String {
        let text = (stderr.isEmpty ? stdout : stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.suffix(600))
    }
}

enum CohereProcess {
    /// Runs a short-lived tool to completion with a hard timeout.
    static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval
    ) async throws -> CohereProcessResult {
        let box = CohereProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CohereProcessResult, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = arguments
                    process.environment = environment ?? CohereRuntime.environment(offline: false)
                    let out = Pipe()
                    let err = Pipe()
                    process.standardOutput = out
                    process.standardError = err
                    do {
                        try process.run()
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                    box.set(process)
                    let timer = DispatchWorkItem { box.terminate() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)

                    let group = DispatchGroup()
                    let outBox = CohereTail(limit: 64 * 1024)
                    let errBox = CohereTail(limit: 64 * 1024)
                    group.enter()
                    DispatchQueue.global().async {
                        outBox.append(out.fileHandleForReading.readDataToEndOfFile())
                        group.leave()
                    }
                    group.enter()
                    DispatchQueue.global().async {
                        errBox.append(err.fileHandleForReading.readDataToEndOfFile())
                        group.leave()
                    }
                    process.waitUntilExit()
                    group.wait()
                    timer.cancel()
                    continuation.resume(returning: CohereProcessResult(
                        status: process.terminationStatus,
                        stdout: outBox.text,
                        stderr: errBox.text
                    ))
                }
            }
        } onCancel: {
            box.terminate()
        }
    }
}

// MARK: - Worker protocol

struct CohereWorkerRequest: Encodable, Sendable {
    var id: Int
    var op: String
    var repo: String?
    var audio: String?
    var language: String?
    var mode: String?
}

struct CohereWorkerReply: Decodable, Sendable, Equatable {
    var id: Int?
    var ok: Bool?
    var text: String?
    var error: String?
    var event: String?

    static func parse(_ line: String) -> CohereWorkerReply? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CohereWorkerReply.self, from: data)
    }
}

// MARK: - Worker host

/// One long-lived Python process holding the loaded model. Shared by every
/// Cohere `LocalModel` and by Share this Mac: switching models reloads in
/// place, so only one set of weights is ever resident. Shuts itself down
/// after a quiet period to give the memory back; the next dictation
/// relaunches and reloads it.
///
/// The worker is single-threaded, so requests run one at a time from a queue
/// kept here, never piled into its stdin. That is what keeps one bad request
/// from hurting the others:
/// - a request still waiting in the queue is cancelled by removing it;
/// - only the request being decoded can restart the worker (it hung, ran past
///   its caller's budget, or its caller gave up), and the queue then carries
///   on with a fresh worker instead of failing;
/// - each request loads its own model just before it decodes, so a model
///   switch can never decode with the wrong weights;
/// - a caller's decode budget starts when its decode starts, not while it
///   waits behind someone else's.
actor CohereWorker {
    static let shared = CohereWorker()

    /// Default: free the model right after dictation, with a short grace for
    /// back-to-back holds. "Keep model loaded" (Settings, off by default)
    /// keeps it resident for `keepLoadedIdleSeconds`.
    static let idleShutdownSeconds: TimeInterval = 20
    static let keepLoadedIdleSeconds: TimeInterval = 15 * 60
    static let keepLoadedDefaultsKey = "voice.settings.cohereKeepModelLoaded"
    static var keepsModelLoaded: Bool { VoiceDefaults.shared.bool(forKey: keepLoadedDefaultsKey) }
    static let loadTimeoutSeconds: TimeInterval = 180
    /// Longest a decode with no caller budget (Share this Mac) may run before
    /// the worker is treated as hung and restarted.
    static let transcribeTimeoutSeconds: TimeInterval = 180

    /// How to start the worker process. Tests point it at a stub model.
    struct Launch: Sendable {
        var executable: URL
        var arguments: [String]
        var environment: [String: String]?
    }
    typealias Launcher = @Sendable () throws -> Launch

    static let runtimeLauncher: Launcher = {
        guard CohereRuntime.isInstalled else { throw CohereError.runtimeNotInstalled }
        guard let script = CohereRuntime.scriptURL() else { throw CohereError.scriptNotFound }
        return Launch(
            executable: CohereRuntime.venvPython,
            arguments: ["-I", script.path, "serve"],
            environment: CohereRuntime.environment(offline: true)
        )
    }

    private let logger = Logger(subsystem: "com.matt.voice-dictation", category: "cohere")
    private let launcher: Launcher
    private let loadTimeout: TimeInterval
    private let decodeTimeout: TimeInterval
    private let idleOverride: TimeInterval?
    /// The running process, readable without the actor so quit can stop it.
    private let live = CohereLiveProcess()

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var generation = 0
    private var nextJobID = 1
    private var nextWireID = 1
    private var loadedRepo: String?
    /// Repo whose load request is in flight, so Delete can stop a half-loaded worker.
    private var loadingRepo: String?
    private var queue: [Job] = []
    private var active: Job?
    private var idleTask: Task<Void, Never>?
    private var stderrTail = CohereTail()
    private var fatalMessage: String?

    init(
        launcher: @escaping Launcher = CohereWorker.runtimeLauncher,
        loadTimeout: TimeInterval = CohereWorker.loadTimeoutSeconds,
        decodeTimeout: TimeInterval = CohereWorker.transcribeTimeoutSeconds,
        idleSeconds: TimeInterval? = nil
    ) {
        self.launcher = launcher
        self.loadTimeout = loadTimeout
        self.decodeTimeout = decodeTimeout
        self.idleOverride = idleSeconds
    }

    // MARK: Jobs

    private enum Stage { case queued, loading, decoding }

    /// One request from one caller. Confined to the actor.
    private final class Job {
        let id: Int
        let repo: String
        /// nil: load the model only.
        let audio: String?
        let language: String
        let mode: String
        /// The caller's decode budget, counted from when its decode starts.
        let budget: TimeInterval?
        let budgetError: (@Sendable () -> Error)?
        var continuation: CheckedContinuation<String, Error>?
        var stage: Stage = .queued
        var wireID = 0
        var timer: Task<Void, Never>?

        init(
            id: Int, repo: String, audio: String?, language: String, mode: String,
            budget: TimeInterval?, budgetError: (@Sendable () -> Error)?,
            continuation: CheckedContinuation<String, Error>
        ) {
            self.id = id
            self.repo = repo
            self.audio = audio
            self.language = language
            self.mode = mode
            self.budget = budget
            self.budgetError = budgetError
            self.continuation = continuation
        }
    }

    // MARK: Public API

    /// Loads `model` if it is not already resident. Used for prewarming.
    func load(_ model: LocalModel) async throws {
        guard let repo = model.cohereRepoID else { return }
        try await load(repo: repo)
    }

    func load(repo: String) async throws {
        _ = try await enqueue(repo: repo, audio: nil, language: "auto", mode: "clean", budget: nil, budgetError: nil)
    }

    /// Transcribes `audioURL` with `model`, loading it first if needed.
    /// `decodeBudget` bounds the decode itself (not the wait in the queue or
    /// the model load); when it runs out, the call throws `budgetError()`.
    func transcribe(
        model: LocalModel,
        audioURL: URL,
        language: String,
        mode: String,
        decodeBudget: TimeInterval? = nil,
        budgetError: (@Sendable () -> Error)? = nil
    ) async throws -> String {
        guard let repo = model.cohereRepoID else { return "" }
        return try await transcribe(
            repo: repo, audioURL: audioURL, language: language, mode: mode,
            decodeBudget: decodeBudget, budgetError: budgetError
        )
    }

    func transcribe(
        repo: String,
        audioURL: URL,
        language: String,
        mode: String,
        decodeBudget: TimeInterval? = nil,
        budgetError: (@Sendable () -> Error)? = nil
    ) async throws -> String {
        var lastError: Error = CohereError.workerExited("")
        // One automatic retry if the worker dies mid-request (crash, OOM kill).
        for attempt in 0..<2 {
            do {
                return try await enqueue(
                    repo: repo, audio: audioURL.path, language: language, mode: mode,
                    budget: decodeBudget, budgetError: budgetError
                )
            } catch let error as CohereError {
                if case .workerExited = error, attempt == 0 {
                    lastError = error
                    continue
                }
                throw error
            }
        }
        throw lastError
    }

    /// Called when the "Keep model loaded" setting changes.
    func keepLoadedSettingChanged() {
        if process?.isRunning == true, isIdle { scheduleIdleShutdown() }
    }

    /// Stops the worker only if `model` is the one it holds, so deleting an
    /// unused model never interrupts a dictation on the other one. Requests
    /// still queued for `model` are cancelled; the rest carry on.
    func shutdownIfHolding(_ model: LocalModel) {
        guard let repo = model.cohereRepoID else { return }
        let dropped = queue.filter { $0.repo == repo }
        queue.removeAll { $0.repo == repo }
        for job in dropped { resume(job, with: .failure(CancellationError())) }
        guard loadedRepo == repo || loadingRepo == repo || active?.repo == repo else {
            if isIdle { scheduleIdleShutdown() }
            return
        }
        stopProcess()
        if let job = active {
            finish(job, .failure(CancellationError()))
        }
    }

    /// Stops the worker only when no request is running or waiting. Returns
    /// whether it is now stopped, so callers can delete files it had open.
    func shutdownIfIdle() -> Bool {
        guard isIdle else { return false }
        shutdown()
        return true
    }

    /// Stops the worker, frees the model and cancels every request. Safe to call at any time.
    func shutdown() {
        idleTask?.cancel()
        idleTask = nil
        let jobs = (active.map { [$0] } ?? []) + queue
        active?.timer?.cancel()
        active = nil
        queue.removeAll()
        stopProcess()
        for job in jobs { resume(job, with: .failure(CancellationError())) }
    }

    /// Stops the worker process at once, from any thread. For app quit, where
    /// there is no time to hop onto the actor: a busy or hung worker must not
    /// outlive Murmur.
    nonisolated func terminateForAppExit() {
        live.terminateNow()
    }

    private var isIdle: Bool { active == nil && queue.isEmpty }

    // MARK: Queue

    private func enqueue(
        repo: String, audio: String?, language: String, mode: String,
        budget: TimeInterval?, budgetError: (@Sendable () -> Error)?
    ) async throws -> String {
        try Task.checkCancellation()
        let id = nextJobID
        nextJobID += 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                idleTask?.cancel()
                idleTask = nil
                queue.append(Job(
                    id: id, repo: repo, audio: audio, language: language, mode: mode,
                    budget: budget, budgetError: budgetError, continuation: continuation
                ))
                pump()
            }
        } onCancel: {
            Task { await self.cancel(jobID: id) }
        }
    }

    /// Starts the next request when the worker is free.
    private func pump() {
        while active == nil, !queue.isEmpty {
            let job = queue.removeFirst()
            active = job
            start(job)
        }
        if isIdle { scheduleIdleShutdown() }
    }

    private func start(_ job: Job) {
        do {
            try launchIfNeeded()
        } catch {
            finish(job, .failure(error))
            return
        }
        if loadedRepo != job.repo {
            loadedRepo = nil  // the worker drops its model when a load starts
            loadingRepo = job.repo
            send(job, stage: .loading, CohereWorkerRequest(id: 0, op: "load", repo: job.repo), limit: loadTimeout)
        } else if job.audio == nil || job.continuation == nil {
            finish(job, .success(""))
        } else {
            startDecode(job)
        }
    }

    private func startDecode(_ job: Job) {
        send(
            job, stage: .decoding,
            CohereWorkerRequest(id: 0, op: "transcribe", audio: job.audio, language: job.language, mode: job.mode),
            limit: job.budget ?? decodeTimeout
        )
    }

    private func send(_ job: Job, stage: Stage, _ template: CohereWorkerRequest, limit: TimeInterval) {
        let wireID = nextWireID
        nextWireID += 1
        job.stage = stage
        job.wireID = wireID
        var request = template
        request.id = wireID
        do {
            guard let stdinHandle else { throw CohereError.workerExited("") }
            var line = try JSONEncoder().encode(request)
            line.append(0x0A)
            try stdinHandle.write(contentsOf: line)
        } catch {
            // The worker died under us; its exit callback would fail this job
            // late, so retire it now and let the queue relaunch.
            stopProcess()
            finish(job, .failure(CohereError.workerExited(error.localizedDescription)))
            return
        }
        let jobID = job.id
        job.timer?.cancel()
        job.timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.stageTimedOut(jobID: jobID, wireID: wireID)
        }
    }

    private func handle(_ reply: CohereWorkerReply, generation replyGeneration: Int) {
        guard replyGeneration == generation else { return }
        if reply.event == "fatal" {
            fatalMessage = reply.error
            return
        }
        guard let job = active, let id = reply.id, id == job.wireID else { return }
        job.timer?.cancel()
        job.timer = nil
        switch job.stage {
        case .loading:
            loadingRepo = nil
            guard reply.ok == true else {
                // The worker drops its model on a failed load; stay in sync.
                loadedRepo = nil
                finish(job, .failure(CohereError.workerError(reply.error ?? "could not load \(job.repo)")))
                return
            }
            loadedRepo = job.repo
            if job.audio == nil || job.continuation == nil {
                finish(job, .success(""))
            } else {
                startDecode(job)
            }
        case .decoding:
            guard reply.ok == true else {
                finish(job, .failure(CohereError.workerError(reply.error ?? "unknown error")))
                return
            }
            finish(job, .success(reply.text ?? ""))
        case .queued:
            break
        }
    }

    /// The running request took too long. The worker is single-threaded and
    /// busy with it, so a restart is the only recovery; only this request
    /// fails, and the queue continues on the new worker.
    private func stageTimedOut(jobID: Int, wireID: Int) {
        guard let job = active, job.id == jobID, job.wireID == wireID else { return }
        let error: Error
        switch job.stage {
        case .loading:
            logger.error("Cohere worker model load \(wireID) timed out; restarting worker")
            error = CohereError.workerError("loading the model timed out; the worker was restarted")
        case .decoding:
            logger.error("Cohere worker request \(wireID) timed out; restarting worker")
            error = job.budgetError?() ?? CohereError.workerError("timed out; the worker was restarted")
        case .queued:
            return
        }
        stopProcess()
        finish(job, .failure(error))
    }

    private func cancel(jobID: Int) {
        if let index = queue.firstIndex(where: { $0.id == jobID }) {
            // Still waiting: nothing has reached the worker yet.
            let job = queue.remove(at: index)
            resume(job, with: .failure(CancellationError()))
            if isIdle { scheduleIdleShutdown() }
            return
        }
        guard let job = active, job.id == jobID else { return }
        switch job.stage {
        case .loading:
            // Let the load finish: the next request most likely wants the
            // same model. Its own timer still guards against a hang.
            resume(job, with: .failure(CancellationError()))
        case .decoding:
            // A running decode cannot be interrupted; restart so the queue
            // behind it is not held up by audio nobody is waiting for.
            stopProcess()
            finish(job, .failure(CancellationError()))
        case .queued:
            finish(job, .failure(CancellationError()))
        }
    }

    /// Ends `job`, answers its caller if still waiting, and moves the queue on.
    private func finish(_ job: Job, _ result: Result<String, Error>) {
        job.timer?.cancel()
        job.timer = nil
        if active === job { active = nil }
        resume(job, with: result)
        pump()
    }

    /// Answers the caller only; the job may keep running (an abandoned load).
    private func resume(_ job: Job, with result: Result<String, Error>) {
        guard let continuation = job.continuation else { return }
        job.continuation = nil
        continuation.resume(with: result)
    }

    // MARK: Process lifecycle

    private func launchIfNeeded() throws {
        if let process, process.isRunning { return }
        // Murmur is quitting: a request retried after the quit kill must not
        // start a worker that would outlive the app.
        guard !live.isTerminating else { throw CohereError.workerLaunchFailed("Murmur is quitting") }
        let launch = try launcher()

        // Writing to a worker that has just died would otherwise raise SIGPIPE
        // and take the whole app down; with it ignored the write throws EPIPE.
        signal(SIGPIPE, SIG_IGN)

        generation += 1
        let myGeneration = generation
        loadedRepo = nil
        loadingRepo = nil
        fatalMessage = nil
        stderrTail = CohereTail()
        let tail = stderrTail

        let process = Process()
        process.executableURL = launch.executable
        process.arguments = launch.arguments
        if let environment = launch.environment { process.environment = environment }
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        let reader = CohereLineReader { [weak self] line in
            guard let reply = CohereWorkerReply.parse(line) else { return }
            Task { await self?.handle(reply, generation: myGeneration) }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { reader.feed(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { tail.append(data) }
        }
        process.terminationHandler = { [weak self] finished in
            stdout.fileHandleForReading.readabilityHandler = nil
            if let rest = try? stdout.fileHandleForReading.readToEnd() { reader.feed(rest) }
            reader.flush()
            let status = finished.terminationStatus
            Task { await self?.processExited(generation: myGeneration, status: status) }
        }

        do {
            try process.run()
        } catch {
            throw CohereError.workerLaunchFailed(error.localizedDescription)
        }
        self.process = process
        self.stdinHandle = stdin.fileHandleForWriting
        live.set(process)
        logger.info("Cohere worker launched (pid \(process.processIdentifier))")
    }

    private func processExited(generation exited: Int, status: Int32) {
        guard exited == generation else { return }
        logger.info("Cohere worker exited (status \(status))")
        let detail = fatalMessage ?? stderrTail.text.split(separator: "\n").last.map(String.init) ?? ""
        process = nil
        stdinHandle = nil
        loadedRepo = nil
        loadingRepo = nil
        live.set(nil)
        // Only the request it was running dies with it; the rest relaunch.
        if let job = active {
            finish(job, .failure(CohereError.workerExited(String(detail.suffix(300)))))
        }
    }

    /// Stops the process without touching any request.
    private func stopProcess() {
        let running = process
        process = nil
        stdinHandle = nil
        loadedRepo = nil
        loadingRepo = nil
        generation += 1  // Ignore callbacks from the process being stopped.
        live.set(nil)
        if let running, running.isRunning { CohereProcessSignal.terminate(running) }
    }

    private func scheduleIdleShutdown() {
        idleTask?.cancel()
        idleTask = nil
        guard process != nil else { return }
        let idle = idleOverride ?? (Self.keepsModelLoaded ? Self.keepLoadedIdleSeconds : Self.idleShutdownSeconds)
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(idle * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.idleShutdown()
        }
    }

    private func idleShutdown() {
        guard isIdle else { return }
        logger.info("Cohere worker idle; releasing model memory")
        stopProcess()
    }

    // MARK: Test hooks

    /// Whether a request is running (and whether it has reached its decode),
    /// and how many wait behind it.
    func test_state() -> (running: Bool, decoding: Bool, queued: Int, pid: Int32?) {
        (active != nil, active?.stage == .decoding, queue.count, process?.processIdentifier)
    }
}

/// The worker's current process, behind a lock so app quit can stop it
/// synchronously from the main thread. Once quit has asked, it stays asked:
/// no new worker may launch, and one that launched in the race is killed as
/// soon as it is registered.
final class CohereLiveProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var terminating = false

    var isTerminating: Bool {
        lock.lock()
        defer { lock.unlock() }
        return terminating
    }

    func set(_ process: Process?) {
        lock.lock()
        if terminating, let process {
            self.process = nil
            lock.unlock()
            if process.isRunning { CohereProcessSignal.terminateNow(process) }
            return
        }
        self.process = process
        lock.unlock()
    }

    func terminateNow() {
        lock.lock()
        terminating = true
        let process = self.process
        self.process = nil
        lock.unlock()
        guard let process, process.isRunning else { return }
        CohereProcessSignal.terminateNow(process)
    }
}

// MARK: - Engine

/// Local Cohere Transcribe 2 / Nano via MLX (Python worker). Implements the
/// same file-based `ASREngine` contract as the other local engines.
final class CohereEngine: ASREngine {

    let model: LocalModel
    let language: String
    /// `true` → Cohere "clean" transcripts (no fillers/repeats); `false` → "verbatim".
    let removeFillers: Bool

    var id: String { "cohere:\(model.cohereModelName ?? model.rawValue)" }
    var displayName: String { model.displayName }

    private let worker: CohereWorker

    // Only dictations through this engine count. A paired client or a
    // background model prewarm must not hold up Quit on its own.
    static let pendingDecodes = DecodeBudgets()

    final class DecodeBudgets: @unchecked Sendable {
        private let lock = NSLock()
        private var active: [UUID: TimeInterval] = [:]
        var longest: TimeInterval? { lock.withLock { active.values.max() } }

        func begin(_ seconds: TimeInterval) -> () -> Void {
            let id = UUID()
            lock.withLock { active[id] = seconds }
            return { self.lock.withLock { self.active[id] = nil } }
        }
    }

    init(
        model: LocalModel,
        language: String = "en",
        removeFillers: Bool = true,
        worker: CohereWorker = .shared
    ) {
        self.model = model
        self.language = language
        self.removeFillers = removeFillers
        self.worker = worker
    }

    func transcribe(audioURL: URL) async throws -> String {
        let ready = CohereRuntime.isReady(model)
        guard CohereRuntime.isInstalled else { throw CohereError.runtimeNotInstalled }
        guard ready.ready else { throw CohereError.modelNotDownloaded(model.displayName) }

        let language = Self.workerLanguage(for: language)
        let mode = Self.transcriptMode(removeFillers: removeFillers)
        let seconds: TimeInterval
        if let file = try? AVAudioFile(forReading: audioURL) {
            seconds = LocalTranscriptionDeadline.seconds(for: file)
        } else {
            seconds = LocalTranscriptionDeadline.minimumTimeout
        }
        let finish = Self.pendingDecodes.begin(seconds)
        defer { finish() }
        let engineName = displayName
        // The deadline covers the decode only. Waiting behind another request
        // (a paired Mac's, say) and a cold model load have their own limits in
        // the worker, so they can neither eat this budget nor, when it runs
        // out, take anyone else's request down with it. A crash or OOM kill
        // gets one automatic retry inside the worker.
        return try await worker.transcribe(
            model: model, audioURL: audioURL, language: language, mode: mode,
            decodeBudget: seconds,
            budgetError: { LocalTranscriptionTimeout(engineName: engineName, seconds: seconds) }
        )
    }

    /// Loads the model into the worker ahead of the first dictation.
    func prewarm() async {
        // Only for people who opted into keeping the model resident.
        guard CohereWorker.keepsModelLoaded, CohereRuntime.isReady(model).ready else { return }
        try? await worker.load(model)
    }

    // MARK: Pure helpers (unit-tested)

    static let supportedLanguages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]

    /// Maps Murmur's stored language (ISO 639-1, possibly a regional tag) to a
    /// code Cohere accepts, or "auto" so the model detects it.
    static func workerLanguage(for stored: String) -> String {
        let base = stored.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? ""
        return supportedLanguages.contains(base) ? base : "auto"
    }

    static func transcriptMode(removeFillers: Bool) -> String {
        removeFillers ? "clean" : "verbatim"
    }
}
