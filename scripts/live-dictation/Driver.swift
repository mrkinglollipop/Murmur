import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import Darwin
import Dispatch
import Foundation
import Metal
import Speech

struct DriverError: Error, CustomStringConvertible {
    let message: String
    let exitCode: Int32

    init(_ message: String, exitCode: Int32 = 1) {
        self.message = message
        self.exitCode = exitCode
    }

    var description: String { message }
}

func writeLine(_ line: String, to handle: FileHandle) {
    let data = Data((line + "\n").utf8)
    do {
        try handle.write(contentsOf: data)
    } catch {
        // A closed stdout/stderr pipe must not abort key-up cleanup.
    }
}

func stdoutLine(_ line: String) {
    writeLine(line, to: FileHandle.standardOutput)
}

func stderrLine(_ line: String) {
    writeLine(line, to: FileHandle.standardError)
}

func secondsText(_ seconds: Double) -> String {
    String(format: "%.3f", seconds)
}

func printUsage() -> Never {
    stderrLine("""
    usage:
      Driver route
      Driver hold <wav> [quiet|normal]
      Driver speech
      Driver quit
      Driver quit-keyboard
      Driver save-text
    """)
    exit(64)
}

func requireNoArguments(_ arguments: [String], command: String) throws {
    guard arguments.isEmpty else {
        throw DriverError("\(command) takes no arguments.")
    }
}

// MARK: - HID input

enum HIDPoster {
    static let rightOptionKeyCode: CGKeyCode = 61
    static let rightOptionDownFlags = CGEventFlags(
        rawValue: CGEventFlags.maskAlternate.rawValue | 0x40
    )
    static let rightOptionUpFlags: CGEventFlags = []

    static func requirePostEventAccess() throws {
        guard CGPreflightPostEventAccess() else {
            throw DriverError(
                "PostEvent permission is not granted (CGPreflightPostEventAccess() == false)."
            )
        }
    }

    static func makeSource() throws -> CGEventSource {
        guard let source = CGEventSource(stateID: .privateState) else {
            throw DriverError("Could not create a HID CGEventSource.")
        }
        source.localEventsSuppressionInterval = 0
        return source
    }

    static func postFlagsChanged(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        isDown: Bool,
        source: CGEventSource
    ) throws {
        guard let event = CGEvent(
            keyboardEventSource: source,
            virtualKey: keyCode,
            keyDown: isDown
        ) else {
            throw DriverError("Could not create flagsChanged event for keycode \(keyCode).")
        }
        event.type = .flagsChanged
        event.flags = flags
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(keyCode))
        event.post(tap: .cghidEventTap)
    }

    static func postKey(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        isDown: Bool,
        source: CGEventSource
    ) throws {
        guard let event = CGEvent(
            keyboardEventSource: source,
            virtualKey: keyCode,
            keyDown: isDown
        ) else {
            throw DriverError("Could not create key event for keycode \(keyCode).")
        }
        event.flags = flags
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(keyCode))
        event.post(tap: .cghidEventTap)
    }

    static func flagsHex(_ flags: CGEventFlags) -> String {
        "0x" + String(flags.rawValue, radix: 16)
    }
}

/// Posts the Right Option key-up at most once, from either the playback
/// completion callback or a fail-safe defer/timeout path.
final class KeyReleaseGate {
    private let lock = NSLock()
    private let source: CGEventSource
    private var downAt: Date?
    private var released = false
    private var releaseFailure: String?

    init(source: CGEventSource) {
        self.source = source
    }

    func markDown() {
        lock.lock()
        downAt = Date()
        lock.unlock()
    }

    @discardableResult
    func release(reason: String) -> Bool {
        lock.lock()
        if released {
            lock.unlock()
            return false
        }
        released = true
        let start = downAt
        lock.unlock()

        let elapsed = start.map { Date().timeIntervalSince($0) } ?? 0
        do {
            try HIDPoster.postFlagsChanged(
                keyCode: HIDPoster.rightOptionKeyCode,
                flags: HIDPoster.rightOptionUpFlags,
                isDown: false,
                source: source
            )
            stdoutLine(
                "RELEASE right-option keycode=61 flags=\(HIDPoster.flagsHex(HIDPoster.rightOptionUpFlags)) " +
                "reason=\(reason) sinceKeyDown=\(secondsText(elapsed))s"
            )
        } catch {
            let message = "failed to post Right Option key-up: \(error)"
            lock.lock()
            releaseFailure = message
            lock.unlock()
            stderrLine("error: \(message)")
        }
        return true
    }

    var failure: String? {
        lock.lock()
        defer { lock.unlock() }
        return releaseFailure
    }
}

// MARK: - Driver commands

enum Driver {
    static let blackHoleName = "BlackHole 2ch"
    static let murmurBundlePath = "/Applications/Murmur.app"

    // MARK: route

    static func route() throws {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            system,
            &devicesAddress,
            0,
            nil,
            &size
        )
        guard status == noErr else {
            throw DriverError("CoreAudio: could not size device list (OSStatus \(status)).")
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        if count > 0 {
            status = AudioObjectGetPropertyData(
                system,
                &devicesAddress,
                0,
                nil,
                &size,
                &devices
            )
            guard status == noErr else {
                throw DriverError("CoreAudio: could not list devices (OSStatus \(status)).")
            }
        }

        let names = devices.compactMap { device -> String? in
            let name = audioDeviceCFString(device, kAudioObjectPropertyName)
            return name.isEmpty ? nil : name
        }
        let matches = devices.filter {
            audioDeviceCFString($0, kAudioObjectPropertyName) == blackHoleName
        }
        guard matches.count == 1, let device = matches.first else {
            if matches.isEmpty {
                throw DriverError(
                    "CoreAudio: \(blackHoleName) not found. Devices: \(names.joined(separator: ", "))"
                )
            }
            throw DriverError(
                "CoreAudio: expected one \(blackHoleName) device, found \(matches.count)."
            )
        }

        guard audioDeviceHasStreams(device, scope: kAudioObjectPropertyScopeInput) else {
            throw DriverError("CoreAudio: \(blackHoleName) has no input streams.")
        }
        guard audioDeviceHasStreams(device, scope: kAudioObjectPropertyScopeOutput) else {
            throw DriverError("CoreAudio: \(blackHoleName) has no output streams.")
        }

        let uid = audioDeviceCFString(device, kAudioDevicePropertyDeviceUID)
        guard !uid.isEmpty else {
            throw DriverError("CoreAudio: \(blackHoleName) has no device UID.")
        }

        try setDefaultDevice(device, selector: kAudioHardwarePropertyDefaultInputDevice)
        try setDefaultDevice(device, selector: kAudioHardwarePropertyDefaultOutputDevice)

        var inputID: AudioDeviceID = kAudioObjectUnknown
        var outputID: AudioDeviceID = kAudioObjectUnknown
        var verified = false
        for _ in 0..<10 {
            inputID = try defaultDeviceID(kAudioHardwarePropertyDefaultInputDevice)
            outputID = try defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice)
            if inputID == device && outputID == device {
                verified = true
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard verified else {
            throw DriverError(
                "CoreAudio: defaults did not stick (input \(inputID), output \(outputID), expected \(device))."
            )
        }

        let inputUID = audioDeviceCFString(inputID, kAudioDevicePropertyDeviceUID)
        let outputUID = audioDeviceCFString(outputID, kAudioDevicePropertyDeviceUID)
        guard inputUID == uid, outputUID == uid else {
            throw DriverError(
                "CoreAudio: default UID mismatch (expected \(uid), input \(inputUID), output \(outputUID))."
            )
        }

        stdoutLine("\(blackHoleName) UID: \(uid)")
        stdoutLine("route: default input verified (\(blackHoleName), device \(device), UID \(uid))")
        stdoutLine("route: default output verified (\(blackHoleName), device \(device), UID \(uid))")
    }

    private static func defaultDeviceID(
        _ selector: AudioObjectPropertySelector
    ) throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &device
        )
        guard status == noErr, device != kAudioObjectUnknown else {
            throw DriverError("CoreAudio: could not read default device (selector \(selector), OSStatus \(status)).")
        }
        return device
    }

    private static func setDefaultDevice(
        _ device: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = device
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &value
        )
        guard status == noErr else {
            throw DriverError(
                "CoreAudio: could not set default device (selector \(selector), device \(device), OSStatus \(status))."
            )
        }
    }

    private static func audioDeviceHasStreams(
        _ device: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
        return status == noErr && size > 0
    }

    private static func audioDeviceCFString(
        _ device: AudioDeviceID,
        _ selector: AudioObjectPropertySelector
    ) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0
        else {
            return ""
        }
        var cfValue: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &cfValue) == noErr,
              let unmanaged = cfValue
        else {
            return ""
        }
        // HAL GetProperty copies a +1 CFString; takeRetainedValue consumes it.
        return unmanaged.takeRetainedValue() as String
    }

    // MARK: hold

    static func hold(arguments: [String]) throws {
        guard arguments.count == 1 || arguments.count == 2 else {
            throw DriverError("usage: Driver hold <wav> [quiet|normal]")
        }

        let wavPath = arguments[0]
        let mode = arguments.count == 2 ? arguments[1] : "normal"
        let leadMilliseconds: Int
        switch mode {
        case "normal":
            leadMilliseconds = 350
        case "quiet":
            leadMilliseconds = 120
        default:
            throw DriverError("unknown hold timing '\(mode)' (expected quiet or normal).")
        }

        let url = URL(fileURLWithPath: wavPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw DriverError("fixture not found: \(url.path)")
        }

        try HIDPoster.requirePostEventAccess()
        let source = try HIDPoster.makeSource()

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw DriverError("could not read fixture \(url.path): \(error.localizedDescription)")
        }
        let format = file.processingFormat
        guard file.length > 0, format.sampleRate > 0 else {
            throw DriverError("fixture has no audio frames: \(url.path)")
        }
        let duration = Double(file.length) / format.sampleRate
        stdoutLine(
            "HOLD fixture=\(url.path) fixtureDuration=\(secondsText(duration))s " +
            "mode=\(mode) startLead=\(leadMilliseconds)ms"
        )

        // Start playback infrastructure first so it can feed the virtual mic
        // without another graph start while the recorder is opening.
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw DriverError("could not start playback AVAudioEngine: \(error.localizedDescription)")
        }
        defer {
            player.stop()
            engine.stop()
        }

        let gate = KeyReleaseGate(source: source)
        defer { gate.release(reason: "defer") }

        guard let logPath = ProcessInfo.processInfo.environment["LIVE_AUDIO_START_LOG"] else {
            throw DriverError("LIVE_AUDIO_START_LOG must point to the installed Murmur's live audio log.")
        }
        let startLog = try FileHandle(forReadingFrom: URL(fileURLWithPath: logPath))
        defer { try? startLog.close() }
        _ = try startLog.seekToEnd()

        gate.markDown()
        let downAt = ProcessInfo.processInfo.systemUptime
        try HIDPoster.postFlagsChanged(
            keyCode: HIDPoster.rightOptionKeyCode,
            flags: HIDPoster.rightOptionDownFlags,
            isDown: true,
            source: source
        )
        stdoutLine(
            "PRESS right-option keycode=61 flags=\(HIDPoster.flagsHex(HIDPoster.rightOptionDownFlags))"
        )

        // Keep the original pacing, but don't send the first phoneme before
        // the installed app confirms this hold opened its microphone. A busy
        // guest can spend more than the quiet lead time just delivering key-down.
        Thread.sleep(forTimeInterval: Double(leadMilliseconds) / 1000.0)
        let audioStartDeadline = downAt + 2.5
        var readiness = Data()
        var microphoneStarted = false
        repeat {
            if let chunk = try startLog.read(upToCount: 8192) {
                readiness.append(chunk)
            }
            microphoneStarted = String(decoding: readiness, as: UTF8.self)
                .contains("AVAudioEngine started — recording")
            if !microphoneStarted { Thread.sleep(forTimeInterval: 0.01) }
        } while !microphoneStarted && ProcessInfo.processInfo.systemUptime < audioStartDeadline
        guard microphoneStarted else {
            throw DriverError("Murmur didn't confirm microphone start within 2.5s of key-down.")
        }
        stdoutLine("PLAYBACK mic ready sinceKeyDown=\(secondsText(ProcessInfo.processInfo.systemUptime - downAt))s")
        // .dataPlayedBack fires when the last audio has been played; release
        // Right Option directly there rather than using a duration estimate.
        let completed = DispatchSemaphore(value: 0)
        let playbackStartedAt = Date()
        player.scheduleFile(
            file,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { _ in
            gate.release(reason: "dataPlayedBack")
            stdoutLine(
                "PLAYBACK dataPlayedBack after=\(secondsText(Date().timeIntervalSince(playbackStartedAt)))s"
            )
            completed.signal()
        }
        player.play()

        let timeout = duration + 3.0
        guard completed.wait(timeout: .now() + timeout) == .success else {
            gate.release(reason: "timeout")
            throw DriverError(
                "playback did not reach .dataPlayedBack within \(secondsText(timeout))s"
            )
        }

        gate.release(reason: "after-completion")
        if let failure = gate.failure {
            throw DriverError(failure)
        }
        stdoutLine(
            "HOLD complete fixture=\(url.path) fixtureDuration=\(secondsText(duration))s"
        )
    }

    // MARK: speech

    static func speech() async throws -> Int32 {
        if let metal = MTLCreateSystemDefaultDevice() {
            stdoutLine("Metal: available (device=\(metal.name))")
        } else {
            stdoutLine("Metal: unavailable (MTLCreateSystemDefaultDevice returned nil)")
        }

        let requestedLocale = Locale(identifier: "en")
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: requestedLocale
        ) else {
            stdoutLine("Apple Speech: unavailable (no supported locale equivalent to en)")
            return 3
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        var status = await AssetInventory.status(forModules: [transcriber])
        stdoutLine(
            "Apple Speech: locale=\(locale.identifier) status=\(statusLabel(status))"
        )

        if status == .installed {
            stdoutLine("Apple Speech: installed")
            return 0
        }
        if status == .unsupported {
            stdoutLine("Apple Speech: unavailable (unsupported locale \(locale.identifier))")
            return 3
        }

        if status == .downloading {
            let deadline = Date().addingTimeInterval(180)
            while status == .downloading && Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                status = await AssetInventory.status(forModules: [transcriber])
            }
            stdoutLine("Apple Speech: after waiting status=\(statusLabel(status))")
            if status == .installed {
                stdoutLine("Apple Speech: installed")
                return 0
            }
            if status == .unsupported {
                stdoutLine("Apple Speech: unavailable (unsupported locale \(locale.identifier))")
                return 3
            }
        }

        if status != .installed {
            let request: AssetInstallationRequest?
            do {
                request = try await AssetInventory.assetInstallationRequest(
                    supporting: [transcriber]
                )
            } catch {
                let failure = error as NSError
                stdoutLine("Apple Speech unavailable: asset request failed (\(failure.domain) \(failure.code)): \(failure.localizedDescription)")
                return 3
            }

            if let request {
                stdoutLine("Apple Speech: installing asset for locale \(locale.identifier)")
                do {
                    try await request.downloadAndInstall()
                } catch {
                    let failure = error as NSError
                    stdoutLine("Apple Speech unavailable: installation failed (\(failure.domain) \(failure.code)): \(failure.localizedDescription)")
                    return 3
                }
            } else {
                stdoutLine(
                    "Apple Speech: no installation request returned for locale \(locale.identifier)"
                )
            }
        }

        let finalStatus = await AssetInventory.status(forModules: [transcriber])
        stdoutLine("Apple Speech: final status=\(statusLabel(finalStatus))")
        switch finalStatus {
        case .installed:
            stdoutLine("Apple Speech: installed")
            return 0
        case .unsupported:
            stdoutLine("Apple Speech: unavailable (unsupported locale \(locale.identifier))")
            return 3
        case .supported, .downloading:
            stdoutLine("Apple Speech: unavailable (asset not installed after request)")
            return 3
        @unknown default:
            stdoutLine("Apple Speech: unavailable (unknown AssetInventory status)")
            return 3
        }
    }

    private static func statusLabel(_ status: AssetInventory.Status) -> String {
        switch status {
        case .installed:
            return "installed"
        case .downloading:
            return "downloading"
        case .supported:
            return "supported"
        case .unsupported:
            return "unsupported"
        @unknown default:
            return "unknown"
        }
    }

    // MARK: quit

    static func quit(useKeyboard: Bool = false) throws {
        let installedComponents = URL(
            fileURLWithPath: murmurBundlePath,
            isDirectory: true
        ).standardizedFileURL.pathComponents
        let matches = NSWorkspace.shared.runningApplications.filter { app in
            guard let bundleURL = app.bundleURL else { return false }
            return bundleURL.standardizedFileURL.pathComponents == installedComponents
        }

        guard let app = matches.first else {
            throw DriverError("no running process with bundle URL \(murmurBundlePath)")
        }
        guard matches.count == 1 else {
            let pids = matches.map { String($0.processIdentifier) }.joined(separator: ", ")
            throw DriverError(
                "expected exactly one running process at \(murmurBundlePath), " +
                "found \(matches.count) (pids: \(pids))"
            )
        }
        guard !app.isTerminated else {
            throw DriverError(
                "process \(app.processIdentifier) at \(murmurBundlePath) is already terminated"
            )
        }

        let pid = app.processIdentifier
        if useKeyboard {
            try HIDPoster.requirePostEventAccess()
            _ = app.activate()
            for _ in 0..<40 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
                Thread.sleep(forTimeInterval: 0.025)
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                throw DriverError("Murmur did not become frontmost for Cmd-Q (pid \(pid))")
            }
            let source = try HIDPoster.makeSource()
            let keyCode: CGKeyCode = 12 // Q
            try HIDPoster.postKey(keyCode: keyCode, flags: .maskCommand, isDown: true, source: source)
            try HIDPoster.postKey(keyCode: keyCode, flags: .maskCommand, isDown: false, source: source)
            stdoutLine("QUIT sent Cmd-Q to foreground Murmur pid=\(pid)")
            return
        }
        guard app.terminate() else {
            throw DriverError(
                "NSRunningApplication.terminate() returned false for pid \(pid) at \(murmurBundlePath)"
            )
        }
        stdoutLine("QUIT normal terminate request sent to \(murmurBundlePath) pid=\(pid)")
    }

    // MARK: save-text

    static func saveText() throws {
        try HIDPoster.requirePostEventAccess()

        guard let front = NSWorkspace.shared.frontmostApplication else {
            throw DriverError("no frontmost application; expected com.apple.TextEdit")
        }
        let frontID = front.bundleIdentifier ?? "(none)"
        guard frontID == "com.apple.TextEdit" else {
            throw DriverError(
                "frontmost application is \(frontID), expected com.apple.TextEdit"
            )
        }

        let source = try HIDPoster.makeSource()
        let keyCode: CGKeyCode = 1 // S
        try HIDPoster.postKey(
            keyCode: keyCode,
            flags: .maskCommand,
            isDown: true,
            source: source
        )
        var keyIsDown = true
        defer {
            if keyIsDown {
                try? HIDPoster.postKey(
                    keyCode: keyCode,
                    flags: .maskCommand,
                    isDown: false,
                    source: source
                )
            }
        }
        _ = usleep(20_000)
        try HIDPoster.postKey(
            keyCode: keyCode,
            flags: .maskCommand,
            isDown: false,
            source: source
        )
        keyIsDown = false

        stdoutLine(
            "SAVE-TEXT sent HID Cmd+S keycode=1 to com.apple.TextEdit pid=\(front.processIdentifier)"
        )
    }
}

// MARK: - CLI

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    printUsage()
}
let command = arguments[1]
let commandArguments = Array(arguments.dropFirst(2))

do {
    switch command {
    case "route":
        try requireNoArguments(commandArguments, command: command)
        try Driver.route()
        exit(0)
    case "hold":
        try Driver.hold(arguments: commandArguments)
        exit(0)
    case "speech":
        try requireNoArguments(commandArguments, command: command)
        DispatchQueue.global().asyncAfter(deadline: .now() + 210) {
            stdoutLine("Apple Speech unavailable: asset setup exceeded 210 seconds.")
            exit(3)
        }
        Task {
            do {
                let code = try await Driver.speech()
                exit(code)
            } catch let error as DriverError {
                stderrLine("error: \(error.message)")
                exit(error.exitCode)
            } catch {
                stderrLine("error: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    case "quit":
        try requireNoArguments(commandArguments, command: command)
        try Driver.quit()
        exit(0)
    case "quit-keyboard":
        try requireNoArguments(commandArguments, command: command)
        try Driver.quit(useKeyboard: true)
        exit(0)
    case "save-text":
        try requireNoArguments(commandArguments, command: command)
        try Driver.saveText()
        exit(0)
    default:
        printUsage()
    }
} catch let error as DriverError {
    stderrLine("error: \(error.message)")
    exit(error.exitCode)
} catch {
    stderrLine("error: \(error)")
    exit(1)
}
