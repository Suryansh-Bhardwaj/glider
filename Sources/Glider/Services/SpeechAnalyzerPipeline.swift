import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Thread-safe box for sharing the latest smoothed microphone RMS level between the
/// real-time audio tap and the async stream without touching the main actor.
private final class AtomicAudioLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var smoothed: Double = 0

    func update(rawNormalized: Double) {
        lock.lock()
        // Fast attack so syllables pop immediately, gentle decay so bars settle smoothly.
        if rawNormalized >= smoothed {
            smoothed = smoothed * 0.25 + rawNormalized * 0.75
        } else {
            smoothed = smoothed * 0.72 + rawNormalized * 0.28
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        smoothed = 0
        lock.unlock()
    }

    func load() -> Double {
        lock.lock()
        let current = smoothed
        lock.unlock()
        return current
    }
}

/// Thread-safe diagnostic telemetry for the live audio tap so Glider can verify
/// non-zero frames, conversion health, and trigger automatic fallback if Voice Processing IO
/// produces silence or incompatible formats on built-in macOS audio.
private final class AudioTapTelemetry: @unchecked Sendable {
    private let lock = NSLock()
    private var totalBuffers: Int = 0
    private var convertedBuffers: Int = 0
    private var maxRMS: Double = 0
    private var loggedFirstBuffer = false
    private var loggedFirstNonZero = false
    private var loggedConvertError = false

    func record(frames: AVAudioFrameCount, rms: Double, normalized: Double, convertedOK: Bool) {
        lock.lock()
        totalBuffers += 1
        if convertedOK { convertedBuffers += 1 }
        if rms > maxRMS { maxRMS = rms }

        let shouldLogFirst = !loggedFirstBuffer
        if shouldLogFirst { loggedFirstBuffer = true }

        let shouldLogNonZero = !loggedFirstNonZero && rms > 1e-5
        if shouldLogNonZero { loggedFirstNonZero = true }
        let bufNum = totalBuffers
        lock.unlock()

        if shouldLogFirst {
            GliderLogger.shared.info(
                "Audio",
                "First tap buffer: frames=\(frames), rms=\(String(format: "%.6f", rms)), normalized=\(String(format: "%.3f", normalized)), convertedOK=\(convertedOK)"
            )
        }
        if shouldLogNonZero {
            GliderLogger.shared.info(
                "Audio",
                "First non-zero mic audio at buffer #\(bufNum): rms=\(String(format: "%.5f", rms)), normalized=\(String(format: "%.3f", normalized))"
            )
        }
    }

    func recordConvertError(_ message: String) {
        lock.lock()
        let shouldLog = !loggedConvertError
        if shouldLog { loggedConvertError = true }
        lock.unlock()
        if shouldLog {
            GliderLogger.shared.error("Audio", "AVAudioConverter failed: \(message)")
        }
    }

    func snapshot() -> (totalBuffers: Int, convertedBuffers: Int, maxRMS: Double) {
        lock.lock()
        let snap = (totalBuffers, convertedBuffers, maxRMS)
        lock.unlock()
        return snap
    }
}

/// Errors surfaced cleanly to the pill UI when on-device speech cannot start.
public enum SpeechPipelineError: LocalizedError, Sendable {
    case microphonePermissionDenied
    case speechUnavailable
    case unsupportedLocale
    case audioFormatUnavailable
    case assetDownloadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Allow Microphone access in System Settings"
        case .speechUnavailable:
            return "DictationTranscriber unavailable"
        case .unsupportedLocale:
            return "No supported speech locale found"
        case .audioFormatUnavailable:
            return "Could not configure microphone audio"
        case let .assetDownloadFailed(reason):
            return "Speech asset setup failed: \(reason)"
        }
    }
}

/// Milestone 2+ live on-device streaming speech pipeline powered by Apple's
/// `SpeechAnalyzer` + `DictationTranscriber` + `AssetInventory` and `AVAudioEngine`.
/// Runs strictly off the main thread so UI and Splash calls never stall.
///
/// 0.6.1 audio safety:
/// - Hardware AEC (`setVoiceProcessingEnabled(true)`) is optional and defaults OFF because
///   macOS VoiceProcessingIO can emit multi-channel or silent buffers on built-in audio routes.
/// - When hardware AEC is enabled, an automatic watchdog verifies non-zero RMS and successful
///   buffer conversion; if VoiceProcessingIO stalls or outputs silence, Glider automatically
///   falls back to standard `AVAudioEngine` input and logs every detail to `glider.log`.
private final class AtomicStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var isStopped: Bool {
        lock.lock()
        let value = stopped
        lock.unlock()
        return value
    }

    func markStopped() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}

public actor SpeechAnalyzerPipeline: SpeechPipelineProtocol {
    public private(set) var status: SpeechPipelineStatus = .idle

    /// Brief domain vocabulary hints applied to `AnalysisContext.contextualStrings[.general]`
    /// so `DictationTranscriber` biases toward Glider's key app, model, and command terms.
    private static let vocabularyHints: [String] = [
        "Glider", "Krillion", "Hermes", "OpenCode", "Splash", "Qwen",
        "CUA Driver", "Safari", "TextEdit", "Finder", "Settings", "Terminal",
        "private tab", "background mode", "foreground mode"
    ]

    private var useHardwareAEC: Bool = UserDefaults.standard.bool(forKey: "glider.useHardwareAEC")
    private var audioEngine: AVAudioEngine?
    private var activeTapStopFlag: AtomicStopFlag?
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var levelTask: Task<Void, Never>?
    private var aecWatchdogTask: Task<Void, Never>?
    private var outputContinuation: AsyncStream<SpeechTranscriptEvent>.Continuation?
    private var activeTranscript: TranscriptAccumulator?
    private var activeSessionID = UUID()
    private var tornDownSessionIDs: Set<UUID> = []
    private let latestLevel = AtomicAudioLevel()

    public init() {}

    public func setHardwareAECEnabled(_ enabled: Bool) async {
        useHardwareAEC = enabled
    }

    public func startStreaming(
        onStatusChange: (@Sendable (SpeechPipelineStatus) -> Void)? = nil
    ) async throws -> AsyncStream<SpeechTranscriptEvent> {
        let sessionID = UUID()
        activeSessionID = sessionID
        await tearDownPipeline()
        func validate() throws {
            guard activeSessionID == sessionID, !Task.isCancelled else { throw CancellationError() }
        }
        try validate()

        // 1. Check / request microphone permission
        updateStatus(.requestingPermissions, notify: onStatusChange)
        let micGranted = await requestMicrophonePermission()
        guard micGranted else {
            let err = SpeechPipelineError.microphonePermissionDenied
            updateStatus(.unavailable(reason: err.localizedDescription), notify: onStatusChange)
            throw err
        }

        // 2. Verify DictationTranscriber availability and resolve locale
        let supportedLocales = await DictationTranscriber.supportedLocales
        guard !supportedLocales.isEmpty else {
            let err = SpeechPipelineError.speechUnavailable
            updateStatus(.unavailable(reason: err.localizedDescription), notify: onStatusChange)
            throw err
        }

        let resolvedLocale: Locale
        if let equiv = await DictationTranscriber.supportedLocale(equivalentTo: .current) {
            resolvedLocale = equiv
        } else if let enUS = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) {
            resolvedLocale = enUS
        } else {
            let err = SpeechPipelineError.unsupportedLocale
            updateStatus(.unavailable(reason: err.localizedDescription), notify: onStatusChange)
            throw err
        }

        // 3. Configure low-latency progressive DictationTranscriber for mid-sentence reflexes
        let transcriber = DictationTranscriber(
            locale: resolvedLocale,
            contentHints: [.shortForm],
            transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: []
        )

        // 4. Ensure on-device assets are installed via AssetInventory
        try await ensureAssetsInstalled(for: transcriber, locale: resolvedLocale, onStatusChange: onStatusChange)

        try validate()
        // 5. Create audio input stream -> SpeechAnalyzer
        let (inputStream, inputCont) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(32)
        )
        self.inputContinuation = inputCont

        let tapStopFlag = AtomicStopFlag()
        self.activeTapStopFlag = tapStopFlag

        // Configure AVAudioEngine (standard input by default; optional hardware AEC with safe fallback)
        let (engine, targetFormat, telemetry, activeAEC) = try await configureAudioEngine(
            for: transcriber,
            requestAEC: useHardwareAEC,
            inputCont: inputCont,
            stopFlag: tapStopFlag
        )
        self.audioEngine = engine

        do {
            try validate()
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let context = AnalysisContext()
            context.contextualStrings[.general] = Self.vocabularyHints
            try await analyzer.setContext(context)
            try await analyzer.prepareToAnalyze(in: targetFormat)
            try validate()
            self.analyzer = analyzer

            engine.prepare()
            try engine.start()
            try await analyzer.start(inputSequence: inputStream)
            try validate()
        } catch {
            await tearDownPipeline(sessionID: sessionID)
            throw error
        }
        GliderLogger.shared.info("Audio", "AVAudioEngine + SpeechAnalyzer started (locale=\(resolvedLocale.identifier), hardwareAEC=\(activeAEC)).")

        // If hardware AEC was requested, verify within 1.2s that it delivers real non-zero converted buffers;
        // if not, automatically swap the tap to standard AVAudioEngine input without dropping SpeechAnalyzer.
        if activeAEC {
            self.aecWatchdogTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled else { return }
                let snap = telemetry.snapshot()
                if snap.totalBuffers == 0 || snap.convertedBuffers == 0 || snap.maxRMS < 1e-6 {
                    GliderLogger.shared.error(
                        "Audio",
                        "Hardware AEC watchdog triggered (buffers=\(snap.totalBuffers), converted=\(snap.convertedBuffers), maxRMS=\(String(format: "%.6f", snap.maxRMS))) — falling back to standard AVAudioEngine input."
                    )
                    await self?.fallbackToStandardAudioEngine(
                        sessionID: sessionID,
                        targetFormat: targetFormat,
                        inputCont: inputCont
                    )
                }
            }
        }

        // 7. Create public output stream of transcript + live audio level events
        let (outputStream, outputCont) = AsyncStream<SpeechTranscriptEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        self.outputContinuation = outputCont
        updateStatus(.streaming, notify: onStatusChange)

        // Emit crisp ~22 Hz audio level updates while listening so the waveform tracks every syllable
        let latestTranscript = TranscriptAccumulator()
        self.activeTranscript = latestTranscript
        let levelBox = self.latestLevel
        self.levelTask = Task.detached(priority: .high) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled else { break }
                let level = levelBox.load()
                let snapshot = await latestTranscript.currentText
                outputCont.yield(
                    SpeechTranscriptEvent(
                        text: snapshot,
                        isFinal: false,
                        audioLevel: level
                    )
                )
            }
            _ = self
        }

        self.resultsTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                for try await result in transcriber.results {
                    if Task.isCancelled { break }
                    guard await self?.activeSessionID == sessionID, !Task.isCancelled else {
                        GliderLogger.shared.info("AudioGate", "Dropped retired analyzer result final=\(result.isFinal)")
                        break
                    }
                    let piece = String(result.text.characters)
                    let combined = await latestTranscript.update(piece: piece, isFinal: result.isFinal)
                    let level = levelBox.load()
                    if result.isFinal, !combined.isEmpty {
                        GliderLogger.shared.info("STT", "final: \"\(combined)\"")
                    }
                    outputCont.yield(
                        SpeechTranscriptEvent(
                            text: combined,
                            isFinal: result.isFinal,
                            audioLevel: level
                        )
                    )
                }
            } catch {
                if !Task.isCancelled {
                    GliderLogger.shared.error("STT", "transcriber.results ended with error: \(error.localizedDescription)")
                }
            }
            outputCont.finish()
            await self?.markIdleIfCurrent(sessionID: sessionID)
        }

        outputCont.onTermination = { [weak self] _ in
            Task {
                await self?.stopStreamingIfCurrent(sessionID: sessionID)
            }
        }

        return outputStream
    }

    private func configureAudioEngine(
        for transcriber: DictationTranscriber,
        requestAEC: Bool,
        inputCont: AsyncStream<AnalyzerInput>.Continuation,
        stopFlag: AtomicStopFlag
    ) async throws -> (AVAudioEngine, AVAudioFormat, AudioTapTelemetry, Bool) {
        var engine = AVAudioEngine()
        var inputNode = engine.inputNode
        var aecEnabled = false

        if requestAEC {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                aecEnabled = true
                GliderLogger.shared.info("Audio", "Enabled hardware AEC (Voice Processing IO) on AVAudioEngine inputNode.")
            } catch {
                GliderLogger.shared.info("Audio", "Voice Processing AEC unavailable (\(error.localizedDescription)); using standard input + software echo filter.")
            }
        }

        var hwFormat = inputNode.outputFormat(forBus: 0)
        GliderLogger.shared.info(
            "Audio",
            "Input hwFormat (aec=\(aecEnabled)): sampleRate=\(Int(hwFormat.sampleRate))Hz, channels=\(hwFormat.channelCount), commonFormat=\(Self.formatName(hwFormat.commonFormat)), interleaved=\(hwFormat.isInterleaved)"
        )

        // If VoiceProcessingIO exposed an invalid format (0Hz / 0ch / >2ch incompatible), immediately fall back.
        if aecEnabled && (hwFormat.channelCount == 0 || hwFormat.sampleRate <= 0) {
            GliderLogger.shared.error("Audio", "Hardware AEC returned invalid hwFormat; rebuilding standard AVAudioEngine.")
            engine = AVAudioEngine()
            inputNode = engine.inputNode
            aecEnabled = false
            hwFormat = inputNode.outputFormat(forBus: 0)
        }

        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            throw SpeechPipelineError.audioFormatUnavailable
        }

        var targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: hwFormat
        ) ?? hwFormat

        var converter: AVAudioConverter? = (hwFormat == targetFormat)
            ? nil
            : AVAudioConverter(from: hwFormat, to: targetFormat)

        // If AVAudioConverter couldn't bridge VoiceProcessingIO's format to SpeechAnalyzer's format,
        // immediately fall back to standard AVAudioEngine input!
        if aecEnabled && hwFormat != targetFormat && converter == nil {
            GliderLogger.shared.error(
                "Audio",
                "AVAudioConverter nil between AEC hwFormat (\(Int(hwFormat.sampleRate))Hz/\(hwFormat.channelCount)ch) and targetFormat (\(Int(targetFormat.sampleRate))Hz/\(targetFormat.channelCount)ch); falling back to standard input."
            )
            engine = AVAudioEngine()
            inputNode = engine.inputNode
            aecEnabled = false
            hwFormat = inputNode.outputFormat(forBus: 0)
            targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber],
                considering: hwFormat
            ) ?? hwFormat
            converter = (hwFormat == targetFormat) ? nil : AVAudioConverter(from: hwFormat, to: targetFormat)
        }

        GliderLogger.shared.info(
            "Audio",
            "SpeechAnalyzer targetFormat: sampleRate=\(Int(targetFormat.sampleRate))Hz, channels=\(targetFormat.channelCount), commonFormat=\(Self.formatName(targetFormat.commonFormat)), converter=\(converter != nil ? "active" : "passthrough")"
        )

        let telemetry = AudioTapTelemetry()
        let levelBox = self.latestLevel
        levelBox.reset()

        installAudioTap(
            on: inputNode,
            hwFormat: hwFormat,
            targetFormat: targetFormat,
            converter: converter,
            levelBox: levelBox,
            telemetry: telemetry,
            inputCont: inputCont,
            stopFlag: stopFlag
        )

        return (engine, targetFormat, telemetry, aecEnabled)
    }

    private func fallbackToStandardAudioEngine(
        sessionID: UUID,
        targetFormat: AVAudioFormat,
        inputCont: AsyncStream<AnalyzerInput>.Continuation
    ) {
        guard activeSessionID == sessionID else { return }

        activeTapStopFlag?.markStopped()
        if let oldEngine = audioEngine {
            oldEngine.inputNode.removeTap(onBus: 0)
            oldEngine.stop()
            audioEngine = nil
        }

        let newStopFlag = AtomicStopFlag()
        activeTapStopFlag = newStopFlag

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            GliderLogger.shared.error("Audio", "Standard fallback engine has invalid hwFormat.")
            return
        }

        let converter: AVAudioConverter? = (hwFormat == targetFormat)
            ? nil
            : AVAudioConverter(from: hwFormat, to: targetFormat)
        let telemetry = AudioTapTelemetry()
        let levelBox = self.latestLevel

        GliderLogger.shared.info(
            "Audio",
            "Fallback standard input: sampleRate=\(Int(hwFormat.sampleRate))Hz, channels=\(hwFormat.channelCount), converter=\(converter != nil ? "active" : "passthrough")"
        )

        installAudioTap(
            on: inputNode,
            hwFormat: hwFormat,
            targetFormat: targetFormat,
            converter: converter,
            levelBox: levelBox,
            telemetry: telemetry,
            inputCont: inputCont,
            stopFlag: newStopFlag
        )

        newEngine.prepare()
        do {
            try newEngine.start()
            self.audioEngine = newEngine
            GliderLogger.shared.info("Audio", "Standard AVAudioEngine fallback started cleanly.")
        } catch {
            newStopFlag.markStopped()
            newEngine.inputNode.removeTap(onBus: 0)
            newEngine.stop()
            GliderLogger.shared.error("Audio", "Standard AVAudioEngine fallback failed to start: \(error.localizedDescription)")
        }
    }

    private nonisolated func installAudioTap(
        on inputNode: AVAudioInputNode,
        hwFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter?,
        levelBox: AtomicAudioLevel,
        telemetry: AudioTapTelemetry,
        inputCont: AsyncStream<AnalyzerInput>.Continuation,
        stopFlag: AtomicStopFlag
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { buffer, _ in
            guard !stopFlag.isStopped else { return }
            let (rms, normalizedLevel) = Self.computeAudioMetrics(buffer: buffer)
            levelBox.update(rawNormalized: normalizedLevel)

            guard !stopFlag.isStopped else { return }
            var convertedOK = false
            if let converter {
                let (converted, errMsg) = Self.convertBuffer(buffer, using: converter, to: targetFormat)
                if !stopFlag.isStopped, let converted {
                    inputCont.yield(AnalyzerInput(buffer: converted))
                    convertedOK = true
                } else if let errMsg {
                    telemetry.recordConvertError(errMsg)
                }
            } else if !stopFlag.isStopped, let copied = Self.copyBuffer(buffer) {
                inputCont.yield(AnalyzerInput(buffer: copied))
                convertedOK = true
            }

            telemetry.record(frames: buffer.frameLength, rms: rms, normalized: normalizedLevel, convertedOK: convertedOK)
        }
    }

    /// Stops capturing new microphone audio immediately, finishes the `SpeechAnalyzer` input
    /// stream so any buffered speech can flush into a final/volatile chunk within `timeoutMilliseconds`,
    /// then tears down the pipeline cleanly on a single serialized one-shot path.
    public func finishAudioAndDrain(timeoutMilliseconds: Int = 500) async -> String? {
        let sessionID = activeSessionID
        stopAudioCaptureOnly()

        if let cont = inputContinuation {
            inputContinuation = nil
            cont.finish()
        }

        let transcriptAcc = activeTranscript
        let boundedMs = max(80, min(1500, timeoutMilliseconds))
        if let acc = transcriptAcc, resultsTask != nil {
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(boundedMs))
            let initialText = await acc.currentText
            while ContinuousClock.now < deadline {
                if activeSessionID != sessionID { break }
                if await acc.hasFinalizedSinceDrainOrNonEmptyChange(initial: initialText) {
                    try? await Task.sleep(for: .milliseconds(60))
                    break
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }

        let settled = await transcriptAcc?.currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        activeSessionID = UUID()
        await tearDownPipeline(sessionID: sessionID)
        return (settled?.isEmpty == false) ? settled : nil
    }

    public func stopStreaming() async {
        let sessionID = activeSessionID
        activeSessionID = UUID()
        await tearDownPipeline(sessionID: sessionID)
    }

    private func stopStreamingIfCurrent(sessionID: UUID) async {
        guard activeSessionID == sessionID else { return }
        activeSessionID = UUID()
        await tearDownPipeline(sessionID: sessionID)
    }

    private func stopAudioCaptureOnly() {
        aecWatchdogTask?.cancel()
        aecWatchdogTask = nil

        levelTask?.cancel()
        levelTask = nil

        activeTapStopFlag?.markStopped()
        activeTapStopFlag = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            if engine.isRunning {
                engine.stop()
            }
            audioEngine = nil
        }
        latestLevel.reset()
    }

    private func tearDownPipeline(sessionID: UUID? = nil) async {
        if let sessionID {
            guard !tornDownSessionIDs.contains(sessionID) else { return }
            tornDownSessionIDs.insert(sessionID)
            if tornDownSessionIDs.count > 32 {
                tornDownSessionIDs.removeAll(keepingCapacity: true)
                tornDownSessionIDs.insert(sessionID)
            }
        }

        stopAudioCaptureOnly()

        if let cont = inputContinuation {
            inputContinuation = nil
            cont.finish()
        }

        let pendingResults = resultsTask
        resultsTask = nil
        pendingResults?.cancel()

        if let out = outputContinuation {
            outputContinuation = nil
            out.finish()
        }

        activeTranscript = nil
        status = .idle

        if let previous = analyzer {
            analyzer = nil
            await previous.cancelAndFinishNow()
        }
    }

    // MARK: - Helpers

    private func markIdleIfCurrent(sessionID: UUID) {
        if activeSessionID == sessionID, audioEngine == nil {
            status = .idle
        }
    }

    private func updateStatus(
        _ newStatus: SpeechPipelineStatus,
        notify: (@Sendable (SpeechPipelineStatus) -> Void)?
    ) {
        status = newStatus
        notify?(newStatus)
    }

    private func ensureAssetsInstalled(
        for transcriber: DictationTranscriber,
        locale: Locale,
        onStatusChange: (@Sendable (SpeechPipelineStatus) -> Void)?
    ) async throws {
        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        switch assetStatus {
        case .installed:
            return
        case .unsupported:
            let err = SpeechPipelineError.unsupportedLocale
            updateStatus(.unavailable(reason: err.localizedDescription), notify: onStatusChange)
            throw err
        case .supported, .downloading:
            updateStatus(.preparingAssets, notify: onStatusChange)
            do {
                let reserved = await AssetInventory.reservedLocales
                if !reserved.contains(where: { $0.identifier == locale.identifier }) {
                    _ = try? await AssetInventory.reserve(locale: locale)
                }
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
            } catch {
                let err = SpeechPipelineError.assetDownloadFailed(error.localizedDescription)
                updateStatus(.unavailable(reason: err.localizedDescription), notify: onStatusChange)
                throw err
            }
        @unknown default:
            return
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private nonisolated static func formatName(_ fmt: AVAudioCommonFormat) -> String {
        switch fmt {
        case .pcmFormatFloat32: return "Float32"
        case .pcmFormatFloat64: return "Float64"
        case .pcmFormatInt16: return "Int16"
        case .pcmFormatInt32: return "Int32"
        case .otherFormat: return "Other"
        @unknown default: return "Unknown"
        }
    }

    /// Computes raw RMS and perceptually responsive 0.0...1.0 audio level using decibel scaling
    /// (-52 dB noise floor to -14 dB full speech) across Float32, Int16, or Int32 buffers.
    private nonisolated static func computeAudioMetrics(buffer: AVAudioPCMBuffer) -> (rms: Double, normalized: Double) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return (0, 0) }

        var sumSquares: Double = 0
        if let floatData = buffer.floatChannelData {
            let samples = floatData[0]
            for i in 0..<frames {
                let s = Double(samples[i])
                sumSquares += s * s
            }
        } else if let int16Data = buffer.int16ChannelData {
            let samples = int16Data[0]
            let scale = 1.0 / Double(Int16.max)
            for i in 0..<frames {
                let s = Double(samples[i]) * scale
                sumSquares += s * s
            }
        } else if let int32Data = buffer.int32ChannelData {
            let samples = int32Data[0]
            let scale = 1.0 / Double(Int32.max)
            for i in 0..<frames {
                let s = Double(samples[i]) * scale
                sumSquares += s * s
            }
        } else {
            return (0, 0)
        }

        let rms = sqrt(sumSquares / Double(frames))
        guard rms > 1e-6 else { return (rms, 0) }

        let decibels = 20.0 * log10(rms)
        let minDB = -52.0
        let maxDB = -14.0
        let normalized = (decibels - minDB) / (maxDB - minDB)
        let clamped = min(1.0, max(0.0, normalized))
        return (rms, pow(clamped, 1.15))
    }

    private nonisolated static func copyBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: source.frameLength
        ) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let channels = Int(source.format.channelCount)
        let frames = Int(source.frameLength)
        if let src = source.floatChannelData, let dst = copy.floatChannelData {
            let bytes = frames * MemoryLayout<Float>.size
            for ch in 0..<channels { memcpy(dst[ch], src[ch], bytes) }
        } else if let src = source.int16ChannelData, let dst = copy.int16ChannelData {
            let bytes = frames * MemoryLayout<Int16>.size
            for ch in 0..<channels { memcpy(dst[ch], src[ch], bytes) }
        } else if let src = source.int32ChannelData, let dst = copy.int32ChannelData {
            let bytes = frames * MemoryLayout<Int32>.size
            for ch in 0..<channels { memcpy(dst[ch], src[ch], bytes) }
        }
        return copy
    }

    private nonisolated static func convertBuffer(
        _ source: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        to targetFormat: AVAudioFormat
    ) -> (AVAudioPCMBuffer?, String?) {
        let ratio = targetFormat.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount(Double(source.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return (nil, "Could not allocate output buffer")
        }

        var error: NSError?
        final class InputBox: @unchecked Sendable {
            var consumed = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(source)

        converter.convert(to: output, error: &error) { _, outStatus in
            if box.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.consumed = true
            outStatus.pointee = .haveData
            return box.buffer
        }

        if let error {
            return (nil, error.localizedDescription)
        }
        guard output.frameLength > 0 else { return (nil, nil) }
        return (output, nil)
    }
}

/// Actor accumulating finalized + volatile segments into a clean full-utterance string.
private actor TranscriptAccumulator {
    private var finalizedParts: [String] = []
    private var volatilePart: String = ""
    private var lastUpdateWasFinal = false

    var currentText: String {
        let base = finalizedParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = volatilePart.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { return tail }
        if tail.isEmpty { return base }
        return "\(base) \(tail)"
    }

    func update(piece: String, isFinal: Bool) -> String {
        let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
        lastUpdateWasFinal = isFinal
        if isFinal {
            if !trimmed.isEmpty {
                finalizedParts.append(trimmed)
            }
            volatilePart = ""
        } else {
            volatilePart = trimmed
        }
        return currentText
    }

    func hasFinalizedSinceDrainOrNonEmptyChange(initial: String) -> Bool {
        let now = currentText
        if lastUpdateWasFinal && !now.isEmpty {
            return true
        }
        if initial.isEmpty && !now.isEmpty {
            return true
        }
        return false
    }
}
