import AVFoundation
import Foundation

/// Standalone mic capture for voice enrollment — owns its own `AVAudioEngine`,
/// separate from `AudioRecorder`. Never throws across the public boundary.
final class EnrollmentCapture {

    private let engine = AVAudioEngine()
    /// Never use set (CoreAudio UIDs). Enrollment records from the system
    /// default input, so it must refuse when that device is excluded.
    private let excludedInputDeviceUIDsProvider: () -> Set<String>
    private let defaultInputUIDProvider: () -> String?
    private var isCapturing = false
    private var accumulatedSamples: [Float] = []
    private var smoothedLevel: Float = 0

    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    init(
        excludedInputDeviceUIDsProvider: @escaping () -> Set<String> = { [] },
        defaultInputUIDProvider: @escaping () -> String? = { AudioRecorder.defaultInputDeviceUID() }
    ) {
        self.excludedInputDeviceUIDsProvider = excludedInputDeviceUIDsProvider
        self.defaultInputUIDProvider = defaultInputUIDProvider
    }

    private static let windowSampleCount = 16_000
    private static let minimumPartialWindow = 8_000

    func requestPermissionAndStart(
        levelCallback: @escaping (Float) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            startCapture(levelCallback: levelCallback, completion: completion)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if granted {
                        self.startCapture(levelCallback: levelCallback, completion: completion)
                    } else {
                        completion(false)
                    }
                }
            }
        default:
            completion(false)
        }
    }

    func stopCapture() -> [[Float]] {
        stopEngine()
        let windows = chunkIntoWindows(accumulatedSamples)
        resetCaptureState()
        return windows
    }

    // MARK: - Private

    private func startCapture(
        levelCallback: @escaping (Float) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        resetCaptureState()

        let excluded = excludedInputDeviceUIDsProvider()
        guard Self.mayCapture(defaultInputUID: defaultInputUIDProvider(), excluded: excluded) else {
            completion(false)
            return
        }

        // `engine.inputNode` and its format query can raise an NSException on a
        // device that is mid-transition; keep both inside the catcher.
        var node: AVAudioInputNode?
        var nodeFormat: AVAudioFormat?
        let nodeResult = ObjCExceptionCatcher.run {
            let candidate = self.engine.inputNode
            node = candidate
            nodeFormat = candidate.outputFormat(forBus: 0)
        }
        guard case .success = nodeResult, let inputNode = node, let format = nodeFormat else {
            completion(false)
            return
        }

        // A ghost / mid-transition default input reports 0 Hz or 0 ch; the tap
        // install (and start) on it raises an NSException that aborts the app.
        guard Self.shouldAttemptTap(sampleRate: format.sampleRate, channelCount: format.channelCount) else {
            completion(false)
            return
        }

        inputNode.removeTap(onBus: 0)

        let tapResult = ObjCExceptionCatcher.run {
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                guard let self else { return }

                if let channelData = buffer.floatChannelData {
                    let frameCount = Int(buffer.frameLength)
                    if frameCount > 0 {
                        var sum: Float = 0
                        let samples = channelData[0]
                        for index in 0 ..< frameCount {
                            let sample = samples[index]
                            sum += sample * sample
                        }
                        let rawRMS = sqrt(sum / Float(frameCount))
                        let alpha: Float = rawRMS > self.smoothedLevel ? 0.6 : 0.3
                        self.smoothedLevel = self.smoothedLevel + (rawRMS - self.smoothedLevel) * alpha
                        let normalized = min(1.0, max(0, self.smoothedLevel - 0.003) * 50)
                        DispatchQueue.main.async {
                            levelCallback(normalized)
                        }
                    }
                }

                if let resampled = self.resampleTo16kMonoFloat(buffer) {
                    self.accumulatedSamples.append(contentsOf: resampled)
                }
            }
        }
        guard case .success = tapResult else {
            resetCaptureState()
            completion(false)
            return
        }

        var startError: Error?
        let startResult = ObjCExceptionCatcher.run {
            do {
                try self.engine.start()
            } catch {
                startError = error
            }
        }
        if case .success = startResult, startError == nil {
            isCapturing = true
            completion(true)
        } else {
            _ = ObjCExceptionCatcher.run { inputNode.removeTap(onBus: 0) }
            resetCaptureState()
            completion(false)
        }
    }

    /// Enrollment may record only when the default input is known and is not in
    /// Never use. With any exclusion set, an unknown UID fails closed.
    static func mayCapture(defaultInputUID: String?, excluded: Set<String>) -> Bool {
        guard !excluded.isEmpty else { return true }
        guard let uid = defaultInputUID, !uid.isEmpty else { return false }
        return !excluded.contains(uid)
    }

    /// Whether the default input's format is live enough to tap.
    static func shouldAttemptTap(sampleRate: Double, channelCount: UInt32) -> Bool {
        !AudioRecorder.inputFormatLooksDead(sampleRate: sampleRate, channelCount: channelCount)
    }

    private func stopEngine() {
        guard isCapturing else { return }
        _ = ObjCExceptionCatcher.run {
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
        }
        isCapturing = false
    }

    private func resetCaptureState() {
        accumulatedSamples.removeAll(keepingCapacity: false)
        smoothedLevel = 0
    }

    private func chunkIntoWindows(_ samples: [Float]) -> [[Float]] {
        guard !samples.isEmpty else { return [] }

        var windows: [[Float]] = []
        var offset = 0
        while offset + Self.windowSampleCount <= samples.count {
            windows.append(Array(samples[offset ..< offset + Self.windowSampleCount]))
            offset += Self.windowSampleCount
        }

        let remaining = samples.count - offset
        if remaining >= Self.minimumPartialWindow {
            var tail = Array(samples[offset ..< samples.count])
            let padding = Self.windowSampleCount - tail.count
            if padding > 0 {
                tail.append(contentsOf: [Float](repeating: 0, count: padding))
            }
            windows.append(tail)
        }

        return windows
    }

    private func resampleTo16kMonoFloat(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let inputFormat = buffer.format
        if converter == nil || converterInputFormat != inputFormat {
            guard let newConverter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                return nil
            }
            converter = newConverter
            converterInputFormat = inputFormat
        }
        guard let converter else { return nil }

        let capacity = AVAudioFrameCount(
            (Double(buffer.frameLength) * outputFormat.sampleRate / inputFormat.sampleRate).rounded(.up) + 16
        )
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }

        var error: NSError?
        var suppliedInput = false
        let status = converter.convert(to: outputBuffer, error: &error) { _, inputStatus in
            if suppliedInput {
                inputStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil else { return nil }
        guard let floatData = outputBuffer.floatChannelData else { return nil }

        let frameCount = Int(outputBuffer.frameLength)
        guard frameCount > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: floatData[0], count: frameCount))
    }
}
