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

    static var rootDirectory: URL {
        VoicePaths.applicationSupportVoiceDirectory.appendingPathComponent("Cohere", isDirectory: true)
    }
    static var pythonDirectory: URL { rootDirectory.appendingPathComponent("python", isDirectory: true) }
    static var basePython: URL { pythonDirectory.appendingPathComponent("bin/python3") }
    static var venvDirectory: URL { rootDirectory.appendingPathComponent("venv", isDirectory: true) }
    static var venvPython: URL { venvDirectory.appendingPathComponent("bin/python3") }
    static var hubDirectory: URL { rootDirectory.appendingPathComponent("hub", isDirectory: true) }
    static var installMarker: URL { rootDirectory.appendingPathComponent(".installed-\(installMarkerVersion)") }

    static var isInstalled: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: installMarker.path) && fm.isExecutableFile(atPath: venvPython.path)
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
        return (true, directorySize(repoDir))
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

    /// Creates the private venv and installs the pinned `mlx-audio`. Serialized
    /// and idempotent: concurrent callers share one install.
    static func ensureInstalled() async throws {
        try await CohereInstaller.shared.ensureInstalled()
    }

    fileprivate static func performInstall() async throws {
        if isInstalled { return }
        let fm = FileManager.default
        try fm.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDirectory.path)
        // Keep the runtime out of Time Machine / iCloud-style backups.
        var root = rootDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)

        // Rebuild from scratch: partial or older runtimes are never reused.
        try? fm.removeItem(at: pythonDirectory)
        try? fm.removeItem(at: venvDirectory)
        if let stale = try? fm.contentsOfDirectory(atPath: rootDirectory.path) {
            for name in stale where name.hasPrefix(".installed-") {
                try? fm.removeItem(at: rootDirectory.appendingPathComponent(name))
            }
        }

        let work = fm.temporaryDirectory.appendingPathComponent("murmur-cohere-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        // 1. Standalone Python (verified, then unpacked to Cohere/python).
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
        try fm.moveItem(at: unpackedPython, to: pythonDirectory)

        // 2. Private venv on that Python.
        let venv = try await CohereProcess.run(
            executable: basePython,
            arguments: ["-m", "venv", venvDirectory.path],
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
            executable: venvPython,
            arguments: ["-I", "-m", "pip", "--isolated", "install", "--disable-pip-version-check", "--no-input",
                        "--only-binary", ":all:", "--require-hashes", "--no-deps", "-r", lock.path],
            timeout: 1200
        )
        guard deps.status == 0 else {
            throw CohereError.runtimeInstallFailed("dependency install failed (\(deps.errorTail))")
        }
        let mlxTar = try await fetchVerified(mlxAudioArchive, into: work, fileName: "mlx-audio.tar.gz")
        let pip = try await CohereProcess.run(
            executable: venvPython,
            arguments: ["-I", "-m", "pip", "--isolated", "install", "--disable-pip-version-check", "--no-input",
                        "--no-deps", "--no-build-isolation", mlxTar.path],
            timeout: 600
        )
        guard pip.status == 0 else {
            throw CohereError.runtimeInstallFailed("pip install failed (\(pip.errorTail))")
        }

        let check = try await CohereProcess.run(
            executable: venvPython,
            arguments: ["-I", "-c", "import mlx_audio.stt.models.cohere_asr_v2"],
            timeout: 120
        )
        guard check.status == 0 else {
            throw CohereError.runtimeInstallFailed("installed mlx-audio does not include Cohere Transcribe 2 (\(check.errorTail))")
        }

        guard fm.createFile(atPath: installMarker.path, contents: Data(installMarkerVersion.utf8)) else {
            throw CohereError.runtimeInstallFailed("could not write the install marker")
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

    func ensureInstalled() async throws {
        if CohereRuntime.isInstalled { return }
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
/// Cohere `LocalModel`: switching models reloads in place, so only one set of
/// weights is ever resident. Shuts itself down after a quiet period to give
/// the memory back; the next dictation relaunches and reloads it.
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
    static let transcribeTimeoutSeconds: TimeInterval = 180

    private let logger = Logger(subsystem: "com.matt.voice-dictation", category: "cohere")

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var generation = 0
    private var nextID = 1
    private var loadedRepo: String?
    /// Repo whose load request is in flight, so Delete can stop a half-loaded worker.
    private var loadingRepo: String?
    private var pending: [Int: CheckedContinuation<CohereWorkerReply, Error>] = [:]
    private var timeouts: [Int: Task<Void, Never>] = [:]
    private var idleTask: Task<Void, Never>?
    private var stderrTail = CohereTail()
    private var fatalMessage: String?
    private var loadTask: Task<Void, Error>?
    private var loadSerial = 0

    // MARK: Public API

    /// Loads `model` if it is not already resident. Used for prewarming.
    func load(_ model: LocalModel) async throws {
        guard let repo = model.cohereRepoID else { return }
        // Schedule the idle shutdown even when the load throws, so a failed
        // load cannot leave the worker process resident forever.
        defer { scheduleIdleShutdown() }
        try await ensureLoaded(repo: repo)
    }

    func transcribe(
        model: LocalModel,
        audioURL: URL,
        language: String,
        mode: String,
        timeout: TimeInterval = CohereWorker.transcribeTimeoutSeconds
    ) async throws -> String {
        guard let repo = model.cohereRepoID else { return "" }
        var lastError: Error = CohereError.workerExited("")
        // One automatic retry if the worker dies mid-request (crash, OOM kill).
        for attempt in 0..<2 {
            try Task.checkCancellation()
            do {
                try await ensureLoaded(repo: repo)
                let reply = try await send(
                    CohereWorkerRequest(
                        id: 0, op: "transcribe", audio: audioURL.path, language: language, mode: mode
                    ),
                    timeout: max(timeout, Self.transcribeTimeoutSeconds)
                )
                scheduleIdleShutdown()
                guard reply.ok == true else {
                    throw CohereError.workerError(reply.error ?? "unknown error")
                }
                return reply.text ?? ""
            } catch let error as CohereError {
                if case .workerExited = error, attempt == 0 {
                    lastError = error
                    continue
                }
                scheduleIdleShutdown()
                throw error
            }
        }
        throw lastError
    }

    /// Called when the "Keep model loaded" setting changes.
    func keepLoadedSettingChanged() {
        if process?.isRunning == true { scheduleIdleShutdown() }
    }

    /// Stops the worker only if `model` is the one it holds, so deleting an
    /// unused model never interrupts a dictation on the other one.
    func shutdownIfHolding(_ model: LocalModel) {
        guard let repo = model.cohereRepoID, loadedRepo == repo || loadingRepo == repo else { return }
        shutdown()
    }

    /// Stops the worker and frees the model. Safe to call at any time.
    func shutdown() {
        idleTask?.cancel()
        idleTask = nil
        loadTask?.cancel()
        loadTask = nil
        loadingRepo = nil
        stopProcess(failPendingWith: CancellationError())
    }

    // MARK: Loading

    private func ensureLoaded(repo: String) async throws {
        try launchIfNeeded()
        // The actor is reentrant across the awaits below. Loads are
        // serialized so a second caller (a model switch, a History retry)
        // cannot interleave its own load and leave `loadedRepo` wrong.
        // Wait out any load in flight, even one for another model: until it
        // finishes `loadedRepo` is not trustworthy for this caller either.
        while let pending = loadTask {
            _ = try? await pending.value
        }
        if loadedRepo == repo { return }
        loadingRepo = repo
        loadSerial += 1
        let serial = loadSerial
        let task = Task { try await self.performLoad(repo: repo, serial: serial) }
        loadTask = task
        try await task.value
    }

    private func performLoad(repo: String, serial: Int) async throws {
        // Cleared inside the task so waiters resuming after it finishes never
        // observe a stale handle. A newer load (after a shutdown) keeps its own.
        defer {
            if loadSerial == serial {
                loadTask = nil
                loadingRepo = nil
            }
        }
        // `shutdown()` cancels a load that has not reached the worker yet, so
        // it cannot relaunch the process behind a Delete.
        try Task.checkCancellation()
        let reply = try await send(
            CohereWorkerRequest(id: 0, op: "load", repo: repo),
            timeout: Self.loadTimeoutSeconds
        )
        guard reply.ok == true else {
            // The worker drops its model on a failed load; stay in sync.
            loadedRepo = nil
            throw CohereError.workerError(reply.error ?? "could not load \(repo)")
        }
        loadedRepo = repo
    }

    // MARK: Process lifecycle

    private func launchIfNeeded() throws {
        if let process, process.isRunning { return }
        guard CohereRuntime.isInstalled else { throw CohereError.runtimeNotInstalled }
        guard let script = CohereRuntime.scriptURL() else { throw CohereError.scriptNotFound }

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
        process.executableURL = CohereRuntime.venvPython
        process.arguments = ["-I", script.path, "serve"]
        process.environment = CohereRuntime.environment(offline: true)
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
        logger.info("Cohere worker launched (pid \(process.processIdentifier))")
    }

    private func processExited(generation exited: Int, status: Int32) {
        guard exited == generation else { return }
        logger.info("Cohere worker exited (status \(status))")
        let detail = fatalMessage ?? stderrTail.text.split(separator: "\n").last.map(String.init) ?? ""
        process = nil
        stdinHandle = nil
        loadedRepo = nil
        failAllPending(CohereError.workerExited(String(detail.suffix(300))))
    }

    private func stopProcess(failPendingWith error: Error) {
        let running = process
        process = nil
        stdinHandle = nil
        loadedRepo = nil
        generation += 1  // Ignore callbacks from the process being stopped.
        if let running, running.isRunning { CohereProcessSignal.terminate(running) }
        failAllPending(error)
    }

    // MARK: Requests

    private func send(_ template: CohereWorkerRequest, timeout: TimeInterval) async throws -> CohereWorkerReply {
        try Task.checkCancellation()
        try launchIfNeeded()
        let id = nextID
        nextID += 1
        var request = template
        request.id = id
        guard let stdinHandle else { throw CohereError.workerExited("") }
        var line = try JSONEncoder().encode(request)
        line.append(0x0A)

        idleTask?.cancel()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CohereWorkerReply, Error>) in
                pending[id] = continuation
                do {
                    try stdinHandle.write(contentsOf: line)
                } catch {
                    pending[id] = nil
                    continuation.resume(throwing: CohereError.workerExited(error.localizedDescription))
                    return
                }
                timeouts[id] = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await self?.requestTimedOut(id)
                }
            }
        } onCancel: {
            Task { await self.requestCancelled(id) }
        }
    }

    private func handle(_ reply: CohereWorkerReply, generation replyGeneration: Int) {
        guard replyGeneration == generation else { return }
        if reply.event == "fatal" {
            fatalMessage = reply.error
            return
        }
        guard let id = reply.id, let continuation = pending.removeValue(forKey: id) else { return }
        timeouts.removeValue(forKey: id)?.cancel()
        continuation.resume(returning: reply)
    }

    private func requestTimedOut(_ id: Int) {
        guard pending[id] != nil else { return }
        logger.error("Cohere worker request \(id) timed out; restarting worker")
        // The worker is single-threaded and wedged — a restart is the only recovery.
        stopProcess(failPendingWith: CohereError.workerError("timed out; the worker was restarted"))
    }

    private func requestCancelled(_ id: Int) {
        guard pending[id] != nil else { return }
        // Cannot interrupt a running decode; restart so the next dictation is clean.
        stopProcess(failPendingWith: CancellationError())
    }

    private func failAllPending(_ error: Error) {
        let waiting = pending
        pending.removeAll()
        timeouts.values.forEach { $0.cancel() }
        timeouts.removeAll()
        for continuation in waiting.values { continuation.resume(throwing: error) }
    }

    private func scheduleIdleShutdown() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            let idle = Self.keepsModelLoaded ? Self.keepLoadedIdleSeconds : Self.idleShutdownSeconds
            try? await Task.sleep(nanoseconds: UInt64(idle * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.idleShutdown()
        }
    }

    private func idleShutdown() {
        guard pending.isEmpty else { return }
        logger.info("Cohere worker idle; releasing model memory")
        stopProcess(failPendingWith: CancellationError())
    }
}

// MARK: - Engine

/// Local Cohere Transcribe 2 / Nano via MLX (Python worker). Implements the
/// same file-based `ASREngine` contract as the other local engines.
final class CohereEngine: ASREngine {

    let model: LocalModel
    var language: String
    /// `true` → Cohere "clean" transcripts (no fillers/repeats); `false` → "verbatim".
    var removeFillers: Bool

    var id: String { "cohere:\(model.cohereModelName ?? model.rawValue)" }
    var displayName: String { model.displayName }

    private let worker: CohereWorker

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
        let worker = worker
        let model = model
        // A cold load (first dictation after launch or idle shutdown) has its
        // own budget; it must not eat the short decode deadline below.
        // A crash or OOM kill while the weights load gets the same one retry
        // that transcribe() gives a crash mid-decode.
        do {
            try await worker.load(model)
        } catch CohereError.workerExited {
            try await worker.load(model)
        }
        return try await LocalTranscriptionDeadline.run(seconds: seconds, engineName: displayName) {
            try await worker.transcribe(
                model: model, audioURL: audioURL, language: language, mode: mode, timeout: seconds
            )
        }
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
