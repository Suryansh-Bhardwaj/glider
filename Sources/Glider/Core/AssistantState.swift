import Foundation

/// High-level visual and behavioral states of the floating Glider pill.
public enum AssistantState: Equatable, Sendable {
    /// Calm, compact resting state ready for voice or hotkey trigger.
    case idle

    /// Live on-device speech capture with streaming partial transcript.
    case listening(transcript: String, audioLevel: Double)

    /// Mid-sentence zero-LLM reflex firing a safe reversible action.
    case fastAction(title: String, detail: String)

    /// Local Splash reasoning or tool execution in progress with adaptive effort level.
    case thinking(summary: String, effort: ReasoningEffort)

    /// Dry-run / confirmation preview awaiting user approval before execution.
    case confirmation(ConfirmationRequest)

    /// Compact readable answer returned by Splash.
    case response(summary: String, detail: String?, effort: ReasoningEffort)

    /// Brief transient feedback (e.g. kill-switch abort or completion).
    case statusBanner(message: String, isWarning: Bool)

    public var displayName: String {
        switch self {
        case .idle: return "Idle"
        case .listening: return "Listening"
        case .fastAction: return "Fast Action"
        case .thinking: return "Thinking"
        case .confirmation: return "Confirmation"
        case .response: return "Response"
        case .statusBanner: return "Status"
        }
    }

    public var isActiveWork: Bool {
        switch self {
        case .idle:
            return false
        case .listening, .fastAction, .thinking, .confirmation, .response, .statusBanner:
            return true
        }
    }
}

/// Payload for an inline confirmation / dry-run approval step.
public struct ConfirmationRequest: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let detail: String
    public let previewSteps: [String]
    public let confirmLabel: String
    public let cancelLabel: String
    public let dryRunPlan: DryRunPlan?

    public init(
        id: UUID = UUID(),
        title: String,
        detail: String,
        previewSteps: [String] = [],
        confirmLabel: String = "Confirm",
        cancelLabel: String = "Cancel",
        dryRunPlan: DryRunPlan? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.previewSteps = previewSteps
        self.confirmLabel = confirmLabel
        self.cancelLabel = cancelLabel
        self.dryRunPlan = dryRunPlan
    }
}

/// Active 3-way steering draft triggered via Double-Tap ⌘ while a run is in progress.
public struct SteeringDraft: Equatable, Sendable {
    public var prompt: String
    public var isCapturingVoice: Bool

    public init(prompt: String = "", isCapturingVoice: Bool = false) {
        self.prompt = prompt
        self.isCapturingVoice = isCapturingVoice
    }
}

/// 3-way voice input trigger mode configured in Voice settings.
public enum VoiceTriggerMode: String, CaseIterable, Identifiable, Equatable, Sendable {
    case pushToTalkOnly = "ptt_only"
    case continuousOnly = "continuous"
    case both = "both"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .pushToTalkOnly: return "Push-to-Talk (⌘⌘ Only)"
        case .continuousOnly: return "Continuous (Always-On)"
        case .both: return "Both"
        }
    }

    public var summaryDescription: String {
        switch self {
        case .pushToTalkOnly:
            return "Mic stays off until you double-tap & hold ⌘; release to send immediately with zero silence wait."
        case .continuousOnly:
            return "Hands-free always listening with natural pause delay (available in Text-Only mode). Double-tap ⌘ PTT is disabled."
        case .both:
            return "Allows hands-free continuous listening (in Text-Only mode) alongside instant double-tap ⌘ push-to-talk."
        }
    }
}

/// Top-level tabs in the Settings window.
public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case model
    case voice
    case diagnostics

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: return "General"
        case .model: return "Model"
        case .voice: return "Voice"
        case .diagnostics: return "Shortcuts & Diagnostics"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .model: return "cpu"
        case .voice: return "waveform"
        case .diagnostics: return "wrench.and.screwdriver"
        }
    }
}

/// Status of an individual step in the interactive Self-Test diagnostic.
public enum SelfTestStepStatus: Equatable, Sendable {
    case pending
    case running
    case passed
    case failed
}

/// One checklist row reported by `AppCoordinator.runSelfTest()`.
public struct SelfTestStepResult: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public var status: SelfTestStepStatus
    public var detail: String

    public init(id: String, title: String, status: SelfTestStepStatus = .pending, detail: String = "") {
        self.id = id
        self.title = title
        self.status = status
        self.detail = detail
    }
}
