import AVFoundation
import Foundation
@preconcurrency import Kokoro
import NaturalLanguage

/// Selectable speech synthesis backend exposed in Settings → Voice.
public enum VoiceEngine: String, CaseIterable, Identifiable, Equatable, Sendable {
    case kokoro = "kokoro"
    case system = "system"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .kokoro: return "Kokoro (Natural, Local)"
        case .system: return "System (Built-in)"
        }
    }
}

/// Curated Kokoro-82M voice presets exposed in Settings → Voice.
public struct KokoroVoicePreset: Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let langCode: String

    public static let curated: [KokoroVoicePreset] = [
        KokoroVoicePreset(id: "af_heart", displayName: "Heart (US Female)", langCode: "en-us"),
        KokoroVoicePreset(id: "af_bella", displayName: "Bella (US Female)", langCode: "en-us"),
        KokoroVoicePreset(id: "am_adam", displayName: "Adam (US Male)", langCode: "en-us"),
        KokoroVoicePreset(id: "am_michael", displayName: "Michael (US Male)", langCode: "en-us"),
        KokoroVoicePreset(id: "bf_emma", displayName: "Emma (UK Female)", langCode: "en-gb"),
        KokoroVoicePreset(id: "bm_george", displayName: "George (UK Male)", langCode: "en-gb")
    ]

    public static let defaultVoiceID = "af_heart"

    public static func langCode(for voiceID: String) -> String {
        if let preset = curated.first(where: { $0.id == voiceID }) {
            return preset.langCode
        }
        return voiceID.hasPrefix("b") ? "en-gb" : "en-us"
    }
}

/// Status of Kokoro local voice pack & CoreML ANE weights.
public enum KokoroAssetStatus: Equatable, Sendable {
    case ready
    case downloadingVoice(String)
    case voiceMissing(String)
    case weightsMissing
    case failed(String)

    public var label: String {
        switch self {
        case .ready:
            return "Ready (CoreML ANE)"
        case let .downloadingVoice(voice):
            return "Downloading \(voice)…"
        case let .voiceMissing(voice):
            return "Voice \(voice) not downloaded yet"
        case .weightsMissing:
            return "CoreML weights not installed (using System fallback)"
        case let .failed(reason):
            return "Fallback active: \(reason)"
        }
    }
}

/// Serialized off-main-actor Kokoro-82M CoreML (ANE) synthesis engine.
/// Keeps inference strictly on CoreML / ANE so GPU memory stays free for Splash/Qwen4.
private actor KokoroCoreMLEngine {
    private static let requiredModelStems = [
        "albert",
        "prosody",
        "text_encoder",
        "source",
        "decoder"
    ]

    private let cacheDirectory: URL
    private let downloader: VoiceDownloader
    private var segmentedModel: SegmentedCoreMLModel?
    private var voiceLoader: VoiceLoader?
    private var pipelinesByLang: [String: KPipeline] = [:]

    init(cacheDirectory: URL = VoiceDownloader.defaultCacheDirectory()) {
        self.cacheDirectory = cacheDirectory
        self.downloader = VoiceDownloader(cacheDirectory: cacheDirectory)
    }

    nonisolated static func voiceFileURL(for voiceID: String, cacheDirectory: URL = VoiceDownloader.defaultCacheDirectory()) -> URL {
        cacheDirectory
            .appendingPathComponent("voices", isDirectory: true)
            .appendingPathComponent("\(voiceID).npy", isDirectory: false)
    }

    nonisolated static func isVoiceCached(_ voiceID: String, cacheDirectory: URL = VoiceDownloader.defaultCacheDirectory()) -> Bool {
        FileManager.default.fileExists(atPath: voiceFileURL(for: voiceID, cacheDirectory: cacheDirectory).path)
    }

    nonisolated static func resolveSegmentedWeightsDirectory(cacheDirectory: URL = VoiceDownloader.defaultCacheDirectory()) -> (segmentedDir: URL, configURL: URL)? {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Glider/Kokoro", isDirectory: true)
        let candidates: [URL] = [cacheDirectory, appSupport].compactMap { $0 }

        for root in candidates {
            let segmentedDir = root.appendingPathComponent("CoreML_ANE/segmented", isDirectory: true)
            let allPresent = requiredModelStems.allSatisfy { stem in
                FileManager.default.fileExists(atPath: segmentedDir.appendingPathComponent("\(stem).mlmodelc").path)
                    || FileManager.default.fileExists(atPath: segmentedDir.appendingPathComponent("\(stem).mlpackage").path)
            }
            guard allPresent else { continue }

            let configCandidates = [
                segmentedDir.appendingPathComponent("config.json"),
                root.appendingPathComponent("config.json"),
                root.appendingPathComponent("MLX_GPU/config.json")
            ]
            if let configURL = configCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                return (segmentedDir, configURL)
            }
        }
        return nil
    }

    func downloadVoice(_ voiceID: String) async throws -> URL {
        try await downloader.downloadVoice(voiceID)
    }

    func synthesizeSentence(_ text: String, voiceID: String, speed: Float = 1.0) async throws -> (samples: [Float], sampleRate: Int) {
        try Task.checkCancellation()

        // Ensure voice pack is cached (downloads on demand once)
        if !Self.isVoiceCached(voiceID, cacheDirectory: cacheDirectory) {
            _ = try await downloader.downloadVoice(voiceID)
        }
        try Task.checkCancellation()

        // Ensure CoreML segmented weights + config are present
        guard let (segmentedDir, configURL) = Self.resolveSegmentedWeightsDirectory(cacheDirectory: cacheDirectory) else {
            throw NSError(
                domain: "com.suryansh.glider.kokoro",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "CoreML segmented weights missing at \(cacheDirectory.appendingPathComponent("CoreML_ANE/segmented").path)"]
            )
        }

        let model: SegmentedCoreMLModel
        if let existing = segmentedModel {
            model = existing
        } else {
            // Ensure config.json is cached if needed
            let loaded = try SegmentedCoreMLModel(segmentedDir: segmentedDir, configURL: configURL)
            segmentedModel = loaded
            model = loaded
        }

        let loader: VoiceLoader
        if let existing = voiceLoader {
            loader = existing
        } else {
            let voicesDir = cacheDirectory.appendingPathComponent("voices", isDirectory: true)
            let created = VoiceLoader(baseDirectory: voicesDir, enableDownload: true)
            voiceLoader = created
            loader = created
        }

        let langCode = KokoroVoicePreset.langCode(for: voiceID)
        let pipeline: KPipeline
        if let existing = pipelinesByLang[langCode] {
            pipeline = existing
        } else {
            let created = KPipeline(
                coreMLSegmentedModel: model,
                voices: loader,
                sampleRate: 24_000,
                langCode: langCode
            )
            pipelinesByLang[langCode] = created
            pipeline = created
        }

        try Task.checkCancellation()
        let result = try pipeline.synthesize(text: text, voice: voiceID, speed: speed)
        return (result.audio, result.sampleRate)
    }
}

/// Native local Kokoro-82M TTS service (CoreML ANE) with sentence-level streaming playback
/// through `AVAudioEngine` + `AVAudioPlayerNode`, instant push-to-interrupt cancellation,
/// on-demand `VoiceDownloader` caching, and automatic fallback to macOS `SpokenFeedbackService`.
@MainActor
final class KokoroTTSService: SpeechSynthesizerProtocol {
    private static let voiceEngineKey = "glider.voiceEngine"
    private static let kokoroVoiceKey = "glider.kokoroVoiceID"

    private let fallbackSystemTTS = SpokenFeedbackService()
    private let engineActor = KokoroCoreMLEngine()

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var activePlaybackFormat: AVAudioFormat?

    private var synthesisTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var utteranceGeneration: UInt64 = 0
    private var activeCompletion: (@MainActor () -> Void)?
    private var isKokoroSpeaking = false

    var onPlaybackChange: ((Bool) -> Void)? {
        didSet {
            fallbackSystemTTS.onPlaybackChange = { [weak self] active in
                guard let self, !self.isKokoroSpeaking else { return }
                self.onPlaybackChange?(active)
            }
        }
    }

    var onAssetStatusChange: ((KokoroAssetStatus) -> Void)?

    var voiceEngine: VoiceEngine {
        didSet {
            UserDefaults.standard.set(voiceEngine.rawValue, forKey: Self.voiceEngineKey)
            if oldValue != voiceEngine {
                stopImmediately()
                refreshAssetStatus()
            }
        }
    }

    var selectedKokoroVoiceID: String {
        didSet {
            UserDefaults.standard.set(selectedKokoroVoiceID, forKey: Self.kokoroVoiceKey)
            refreshAssetStatus()
        }
    }

    private(set) var assetStatus: KokoroAssetStatus = .weightsMissing {
        didSet {
            if assetStatus != oldValue {
                onAssetStatusChange?(assetStatus)
            }
        }
    }

    var isEnabled: Bool {
        get { fallbackSystemTTS.isEnabled }
        set {
            fallbackSystemTTS.isEnabled = newValue
            if !newValue {
                stopImmediately()
            }
        }
    }

    var isSpeaking: Bool {
        isKokoroSpeaking || fallbackSystemTTS.isSpeaking
    }

    private(set) var lastSpokenText: String = ""
    private(set) var lastSpokenFinishedAt: Date?

    var selectedVoiceID: String {
        get { fallbackSystemTTS.selectedVoiceID }
        set { fallbackSystemTTS.selectedVoiceID = newValue }
    }

    var availableVoices: [VoiceOption] {
        fallbackSystemTTS.availableVoices
    }

    var isSelectedKokoroVoiceDownloaded: Bool {
        KokoroCoreMLEngine.isVoiceCached(selectedKokoroVoiceID)
    }

    var areCoreMLWeightsInstalled: Bool {
        KokoroCoreMLEngine.resolveSegmentedWeightsDirectory() != nil
    }

    init() {
        let savedEngineRaw = UserDefaults.standard.string(forKey: Self.voiceEngineKey)
        self.voiceEngine = savedEngineRaw.flatMap(VoiceEngine.init(rawValue:)) ?? .kokoro
        self.selectedKokoroVoiceID = UserDefaults.standard.string(forKey: Self.kokoroVoiceKey)
            ?? KokoroVoicePreset.defaultVoiceID

        fallbackSystemTTS.onPlaybackChange = { [weak self] active in
            guard let self, !self.isKokoroSpeaking else { return }
            self.onPlaybackChange?(active)
        }
        refreshAssetStatus()
    }

    func refreshAssetStatus() {
        if !areCoreMLWeightsInstalled {
            assetStatus = .weightsMissing
        } else if !isSelectedKokoroVoiceDownloaded {
            assetStatus = .voiceMissing(selectedKokoroVoiceID)
        } else {
            assetStatus = .ready
        }
    }

    func downloadSelectedKokoroVoice() {
        let voiceID = selectedKokoroVoiceID
        downloadTask?.cancel()
        assetStatus = .downloadingVoice(voiceID)
        let actor = engineActor
        downloadTask = Task { [weak self] in
            do {
                _ = try await actor.downloadVoice(voiceID)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.refreshAssetStatus()
                }
            } catch {
                guard !Task.isCancelled else { return }
                GliderLogger.shared.error("KokoroTTS", "Failed to download voice \(voiceID): \(error.localizedDescription)")
                await MainActor.run { [weak self] in
                    self?.assetStatus = .failed("Voice download failed")
                }
            }
        }
    }

    // MARK: - SpeechSynthesizerProtocol

    func speak(_ text: String, onFinished: (@MainActor () -> Void)? = nil) {
        guard isEnabled else {
            onFinished?()
            return
        }
        speakInternal(text, ignoreEnabledGate: false, onFinished: onFinished)
    }

    func testCurrentVoice() {
        speakInternal("Hi, I'm Glider. Ready when you are.", ignoreEnabledGate: true, onFinished: nil)
    }

    func stopImmediately() {
        utteranceGeneration &+= 1
        synthesisTask?.cancel()
        synthesisTask = nil
        activeCompletion = nil

        if isKokoroSpeaking {
            stopAudioPlaybackEngine()
            isKokoroSpeaking = false
            lastSpokenFinishedAt = Date()
            onPlaybackChange?(false)
        } else {
            stopAudioPlaybackEngine()
        }

        fallbackSystemTTS.stopImmediately()
        if let fallbackEnd = fallbackSystemTTS.lastSpokenFinishedAt {
            lastSpokenFinishedAt = fallbackEnd
        }
    }

    // MARK: - CoreML Sentence-Chunked Streaming Playback

    private func speakInternal(
        _ text: String,
        ignoreEnabledGate: Bool,
        onFinished: (@MainActor () -> Void)?
    ) {
        let cleaned = GliderAnswer.clean(text)
            .replacingOccurrences(of: "\n", with: ". ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty else {
            onFinished?()
            return
        }

        // Route directly to System voice when selected or when CoreML weights are absent
        if voiceEngine == .system || !areCoreMLWeightsInstalled {
            if voiceEngine == .kokoro && !areCoreMLWeightsInstalled {
                assetStatus = .weightsMissing
                GliderLogger.shared.info("KokoroTTS", "CoreML segmented weights not found in ~/Library/Caches/Kokoro/CoreML_ANE/segmented; falling back to System voice.")
            }
            speakWithSystemFallback(cleaned, ignoreEnabledGate: ignoreEnabledGate, onFinished: onFinished)
            return
        }

        // Cancel any in-flight utterance immediately
        stopImmediately()

        let generation = utteranceGeneration
        let voiceID = selectedKokoroVoiceID
        let sentences = Self.splitIntoSentences(cleaned)
        guard !sentences.isEmpty else {
            onFinished?()
            return
        }

        lastSpokenText = cleaned
        lastSpokenFinishedAt = nil
        activeCompletion = onFinished
        isKokoroSpeaking = true
        onPlaybackChange?(true)

        let needsDownload = !KokoroCoreMLEngine.isVoiceCached(voiceID)
        if needsDownload {
            assetStatus = .downloadingVoice(voiceID)
        }

        let actor = engineActor
        synthesisTask = Task { [weak self] in
            var playedAnyBuffer = false
            var pendingBuffers = 0

            for sentence in sentences {
                if Task.isCancelled { return }
                do {
                    let (samples, sampleRate) = try await actor.synthesizeSentence(sentence, voiceID: voiceID, speed: 1.0)
                    if Task.isCancelled { return }

                    await MainActor.run { [weak self] in
                        guard let self, self.utteranceGeneration == generation else { return }
                        if self.assetStatus != .ready {
                            self.refreshAssetStatus()
                        }
                    }

                    guard !samples.isEmpty else { continue }
                    let scheduled = await MainActor.run { [weak self] () -> Bool in
                        guard let self, self.utteranceGeneration == generation else { return false }
                        return self.schedulePCMBuffer(samples: samples, sampleRate: Double(sampleRate))
                    }
                    if scheduled {
                        playedAnyBuffer = true
                        pendingBuffers += 1
                    }
                } catch {
                    if Task.isCancelled { return }
                    GliderLogger.shared.error("KokoroTTS", "Kokoro synthesis failed for voice \(voiceID): \(error.localizedDescription)")
                    await MainActor.run { [weak self] in
                        guard let self, self.utteranceGeneration == generation else { return }
                        self.assetStatus = .failed(error.localizedDescription)
                        if !playedAnyBuffer {
                            self.isKokoroSpeaking = false
                            let cb = self.activeCompletion
                            self.activeCompletion = nil
                            self.onPlaybackChange?(false)
                            self.speakWithSystemFallback(cleaned, ignoreEnabledGate: ignoreEnabledGate, onFinished: cb)
                        }
                    }
                    return
                }
            }

            if Task.isCancelled { return }

            // Wait for the final scheduled buffer to finish playing cleanly
            if playedAnyBuffer {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    Task { @MainActor [weak self] in
                        guard let self, self.utteranceGeneration == generation, let node = self.playerNode else {
                            continuation.resume()
                            return
                        }
                        let format = self.activePlaybackFormat ?? AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
                        if let silentTail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240) {
                            silentTail.frameLength = 240
                            node.scheduleBuffer(silentTail, completionCallbackType: .dataPlayedBack) { _ in
                                continuation.resume()
                            }
                        } else {
                            continuation.resume()
                        }
                    }
                }
            }

            _ = pendingBuffers
            await MainActor.run { [weak self] in
                guard let self, self.utteranceGeneration == generation else { return }
                self.isKokoroSpeaking = false
                self.lastSpokenFinishedAt = Date()
                self.onPlaybackChange?(false)
                let cb = self.activeCompletion
                self.activeCompletion = nil
                cb?()
            }
        }
    }

    private func speakWithSystemFallback(
        _ cleaned: String,
        ignoreEnabledGate: Bool,
        onFinished: (@MainActor () -> Void)?
    ) {
        lastSpokenText = cleaned
        lastSpokenFinishedAt = nil
        if ignoreEnabledGate && !fallbackSystemTTS.isEnabled {
            fallbackSystemTTS.testCurrentVoice()
            onFinished?()
            return
        }
        fallbackSystemTTS.speak(cleaned) { [weak self] in
            self?.lastSpokenFinishedAt = self?.fallbackSystemTTS.lastSpokenFinishedAt ?? Date()
            onFinished?()
        }
    }

    // MARK: - AVAudioEngine Playback

    private func ensureAudioEngine(sampleRate: Double) -> (AVAudioEngine, AVAudioPlayerNode, AVAudioFormat)? {
        if let engine = audioEngine,
           let node = playerNode,
           let fmt = activePlaybackFormat,
           abs(fmt.sampleRate - sampleRate) < 1.0 {
            if !engine.isRunning {
                try? engine.start()
            }
            if !node.isPlaying {
                node.play()
            }
            return (engine, node, fmt)
        }

        stopAudioPlaybackEngine()

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            return nil
        }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.92

        do {
            engine.prepare()
            try engine.start()
            node.play()
            audioEngine = engine
            playerNode = node
            activePlaybackFormat = format
            return (engine, node, format)
        } catch {
            GliderLogger.shared.error("KokoroTTS", "Failed to start AVAudioEngine: \(error.localizedDescription)")
            return nil
        }
    }

    private func schedulePCMBuffer(samples: [Float], sampleRate: Double) -> Bool {
        guard let (_, node, format) = ensureAudioEngine(sampleRate: sampleRate) else {
            return false
        }
        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channelData = buffer.floatChannelData?[0] else {
            return false
        }
        buffer.frameLength = frameCount
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                channelData.update(from: base, count: samples.count)
            }
        }
        node.scheduleBuffer(buffer, completionHandler: nil)
        if !node.isPlaying {
            node.play()
        }
        return true
    }

    private func stopAudioPlaybackEngine() {
        if let node = playerNode {
            node.stop()
            node.reset()
        }
        if let engine = audioEngine, engine.isRunning {
            engine.stop()
        }
        audioEngine = nil
        playerNode = nil
        activePlaybackFormat = nil
    }

    // MARK: - Sentence Chunking

    private static func splitIntoSentences(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var chunks: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty {
                chunks.append(sentence)
            }
            return true
        }
        if chunks.isEmpty {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        return chunks
    }
}
