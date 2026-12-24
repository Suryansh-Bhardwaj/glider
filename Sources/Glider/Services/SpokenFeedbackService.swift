import AVFoundation
import Foundation

/// Selectable voice descriptor exposed in Settings (clean seam for future FluidAudio / Kokoro TTS).
public struct VoiceOption: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let qualityLabel: String
    public let language: String

    public var displayName: String {
        if id == SpokenFeedbackService.autoVoiceID {
            return name
        }
        return "\(name) (\(qualityLabel))"
    }
}

/// Clean TTS seam so Glider can swap in FluidAudio / Kokoro TTS later without touching coordinator logic.
@MainActor
public protocol SpeechSynthesizerProtocol: AnyObject {
    var isEnabled: Bool { get set }
    var isSpeaking: Bool { get }
    var lastSpokenText: String { get }
    var lastSpokenFinishedAt: Date? { get }
    var selectedVoiceID: String { get set }
    var availableVoices: [VoiceOption] { get }
    func speak(_ text: String, onFinished: (@MainActor () -> Void)?)
    func stopImmediately()
}

/// Natural macOS `AVSpeechSynthesizer` engine that automatically prefers installed Premium / Enhanced
/// English voices over robotic fallbacks, tracks exact active spoken text + completion timestamp
/// for self-echo filtering during live voice barge-in, and signals completion cleanly.
@MainActor
final class SpokenFeedbackService: NSObject, SpeechSynthesizerProtocol {
    nonisolated static let autoVoiceID = "auto"

    private static let enabledKey = "glider.spokenRepliesEnabled"
    private static let voiceKey = "glider.selectedVoiceIdentifier"

    private let synthesizer = AVSpeechSynthesizer()
    var onPlaybackChange: ((Bool) -> Void)?
    private var currentUtterance: ObjectIdentifier?
    private func begin(_ utterance: AVSpeechUtterance) {
        currentUtterance = ObjectIdentifier(utterance)
        onPlaybackChange?(true)
        synthesizer.speak(utterance)
    }

    private var completionCallback: (@MainActor () -> Void)?
    private(set) var lastSpokenText: String = ""
    private(set) var lastSpokenFinishedAt: Date?

    private static let noveltyVoiceNames: Set<String> = [
        "albert", "bad news", "bahh", "bells", "boing", "bubbles", "cellos",
        "good news", "jester", "organ", "superstar", "trinoids", "whisper",
        "wobble", "zarvox", "fred", "junior", "kathy", "ralph", "flo",
        "grandma", "grandpa", "eddy", "reed", "rocko", "sandy", "shelley"
    ]

    private static let preferredNaturalNames: [String] = [
        "zoe", "ava", "evan", "nathan", "samantha", "allison", "serena",
        "daniel", "alex", "karen", "moira", "tessa", "siri"
    ]

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if !isEnabled {
                stopImmediately()
            }
        }
    }

    var selectedVoiceID: String {
        didSet {
            UserDefaults.standard.set(selectedVoiceID, forKey: Self.voiceKey)
        }
    }

    var isSpeaking: Bool {
        currentUtterance != nil || synthesizer.isSpeaking
    }

    var availableVoices: [VoiceOption] {
        let ranked = Self.rankedEnglishVoices()
        let bestName = ranked.first.map { "\($0.name) · \(Self.qualityLabel(for: $0.quality))" } ?? "System Default"
        var list: [VoiceOption] = [
            VoiceOption(
                id: Self.autoVoiceID,
                name: "Auto (Best: \(bestName))",
                qualityLabel: "Auto",
                language: "en"
            )
        ]

        var seen = Set<String>()
        for voice in ranked {
            guard seen.insert(voice.identifier).inserted else { continue }
            list.append(
                VoiceOption(
                    id: voice.identifier,
                    name: voice.name,
                    qualityLabel: Self.qualityLabel(for: voice.quality),
                    language: voice.language
                )
            )
        }
        return list
    }

    override init() {
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            self.isEnabled = true
        } else {
            self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        }
        self.selectedVoiceID = UserDefaults.standard.string(forKey: Self.voiceKey) ?? Self.autoVoiceID
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, onFinished: (@MainActor () -> Void)? = nil) {
        guard isEnabled else {
            onFinished?()
            return
        }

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

        // Keep spoken replies crisp (~180 chars max).
        let snippet = cleaned.count > 180 ? String(cleaned.prefix(177)) + "…" : cleaned

        if synthesizer.isSpeaking {
            completionCallback = nil
            synthesizer.stopSpeaking(at: .immediate)
        }

        completionCallback = onFinished
        lastSpokenText = snippet
        lastSpokenFinishedAt = nil

        let utterance = AVSpeechUtterance(string: snippet)
        utterance.voice = resolveActiveVoice()
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.02
        utterance.pitchMultiplier = 1.0
        utterance.volume = 0.88
        utterance.postUtteranceDelay = 0.12
        begin(utterance)
    }

    func speakShort(_ text: String, onFinished: (@MainActor () -> Void)? = nil) {
        speak(text, onFinished: onFinished)
    }

    func testCurrentVoice() {
        let wasEnabled = isEnabled
        if !wasEnabled {
            let utterance = AVSpeechUtterance(string: "Hi, I'm Glider. Ready when you are.")
            utterance.voice = resolveActiveVoice()
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.02
            utterance.volume = 0.88
            if synthesizer.isSpeaking {
                synthesizer.stopSpeaking(at: .immediate)
            }
            begin(utterance)
            return
        }
        speak("Hi, I'm Glider. Ready when you are.", onFinished: nil)
    }

    func stopImmediately() {
        completionCallback = nil
        if isSpeaking || synthesizer.isPaused {
            lastSpokenFinishedAt = Date()
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - Voice Ranking & Resolution

    private func resolveActiveVoice() -> AVSpeechSynthesisVoice? {
        if selectedVoiceID != Self.autoVoiceID,
           let explicit = AVSpeechSynthesisVoice(identifier: selectedVoiceID) {
            return explicit
        }
        return Self.rankedEnglishVoices().first ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    private static func rankedEnglishVoices() -> [AVSpeechSynthesisVoice] {
        let english = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            voice.language.lowercased().hasPrefix("en")
                && !noveltyVoiceNames.contains(voice.name.lowercased())
        }

        return english.sorted { lhs, rhs in
            let lScore = voiceScore(lhs)
            let rScore = voiceScore(rhs)
            if lScore != rScore {
                return lScore > rScore
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func voiceScore(_ voice: AVSpeechSynthesisVoice) -> Int {
        var score = 0
        switch voice.quality {
        case .premium: score += 300
        case .enhanced: score += 200
        default: score += 50
        }

        if voice.language == "en-US" {
            score += 40
        } else if voice.language == "en-GB" || voice.language == "en-AU" {
            score += 20
        }

        let lowerName = voice.name.lowercased()
        if let idx = preferredNaturalNames.firstIndex(where: { lowerName.contains($0) }) {
            score += (preferredNaturalNames.count - idx) * 8
        }

        let lowerID = voice.identifier.lowercased()
        if lowerID.contains("premium") { score += 45 }
        else if lowerID.contains("enhanced") { score += 25 }
        if lowerID.contains("siri") { score += 30 }

        return score
    }

    private static func qualityLabel(for quality: AVSpeechSynthesisVoiceQuality) -> String {
        switch quality {
        case .premium: return "Premium"
        case .enhanced: return "Enhanced"
        default: return "Standard"
        }
    }
}

extension SpokenFeedbackService: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.currentUtterance == id else { return }
            self.currentUtterance = nil
            self.lastSpokenFinishedAt = Date()
            self.onPlaybackChange?(false)
            let cb = self.completionCallback
            self.completionCallback = nil
            cb?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.currentUtterance == id else { return }
            self.currentUtterance = nil
            self.lastSpokenFinishedAt = Date()
            self.onPlaybackChange?(false)
            self.completionCallback = nil
        }
    }
}
