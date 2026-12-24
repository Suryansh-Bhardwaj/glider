import Foundation

/// Adaptive reasoning effort levels for OpenAI-compatible inference backends.
public enum ReasoningEffort: String, CaseIterable, Identifiable, Equatable, Sendable {
    case off = "None"
    case low = "Low"
    case medium = "Medium"
    case high = "High"
    case xhigh = "Extra High"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "None / No Thinking"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra High"
        }
    }

    public var apiValue: String {
        switch self {
        case .off: return "none"
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .xhigh: return "xhigh"
        }
    }

    public init?(apiString: String) {
        let norm = apiString.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        switch norm {
        case "none", "off", "disabled", "no_thinking", "minimal": self = .off
        case "low": self = .low
        case "medium", "med", "default", "normal": self = .medium
        case "high": self = .high
        case "xhigh", "extra_high", "very_high", "max": self = .xhigh
        default: return nil
        }
    }

    public var nextEscalation: ReasoningEffort? {
        nil
    }
}

/// User-selectable thinking / reasoning preference in Settings.
public enum ThinkingLevelPreference: String, CaseIterable, Identifiable, Equatable, Sendable {
    case none = "none"
    case low = "low"
    case medium = "medium"
    case high = "high"
    case xhigh = "xhigh"

    public var id: String { rawValue }

    public var label: String { fixedEffort.displayName }

    public var summaryDescription: String {
        switch self {
        case .none:
            return "Blazing fast with reasoning checks skipped — may take unpredictable actions without asking first."
        case .low:
            return "Fast Jarvis-speed reasoning with solid tool accuracy."
        case .medium:
            return "Balanced reasoning depth and latency."
        case .high:
            return "Deeper step-by-step reasoning for complex tasks."
        case .xhigh:
            return "Maximum reasoning depth; slowest response time."
        }
    }

    public var fixedEffort: ReasoningEffort {
        switch self {
        case .none: return .off
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        }
    }

    public static func from(effort: ReasoningEffort) -> ThinkingLevelPreference {
        switch effort {
        case .off: return .none
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        }
    }
}

/// Connection and resource-budget configuration for any OpenAI-compatible backend
/// (local Splash, Ollama, LM Studio, or optional cloud API endpoints).
public struct SplashConfiguration: Equatable, Sendable {
    public var baseURL: URL
    public var apiKey: String
    public var modelOverride: String
    public var maxConcurrentRequests: Int
    public var metalMemoryLimitGB: Int
    public var requestTimeoutSeconds: TimeInterval
    public var thinkingPreference: ThinkingLevelPreference
    public var executionMode: ExecutionMode

    public init(
        baseURL: URL = URL(string: "http://127.0.0.1:8000/v1")!,
        apiKey: String = "",
        modelOverride: String = "",
        maxConcurrentRequests: Int = 1,
        metalMemoryLimitGB: Int = 14,
        requestTimeoutSeconds: TimeInterval = 120,
        thinkingPreference: ThinkingLevelPreference = .low,
        executionMode: ExecutionMode = .background
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.modelOverride = modelOverride
        self.maxConcurrentRequests = maxConcurrentRequests
        self.metalMemoryLimitGB = metalMemoryLimitGB
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.thinkingPreference = thinkingPreference
        self.executionMode = executionMode
    }
}

/// Live connectivity and loaded-model status of the configured OpenAI-compatible backend.
public enum SplashServerStatus: Equatable, Sendable {
    case unknown
    case checking
    case online(modelID: String)
    case offline(reason: String)

    public var shortLabel: String {
        switch self {
        case .unknown: return "Not checked"
        case .checking: return "Checking backend…"
        case let .online(modelID): return "Online · \(modelID)"
        case let .offline(reason): return "Offline (\(reason))"
        }
    }

    public var isOnline: Bool {
        if case .online = self { return true }
        return false
    }
}

/// A single tool call requested by the model.
public struct PendingToolCall: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let argumentsJSON: String

    public init(id: String = UUID().uuidString, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

/// A safety-gated dry-run plan surfaced to the user before mutating files, photos, messages, or system state.
public struct DryRunPlan: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let summary: String
    public let steps: [String]
    public let pendingCalls: [PendingToolCall]
    public let effortUsed: ReasoningEffort

    public init(
        id: UUID = UUID(),
        title: String,
        summary: String,
        steps: [String],
        pendingCalls: [PendingToolCall],
        effortUsed: ReasoningEffort
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.steps = steps
        self.pendingCalls = pendingCalls
        self.effortUsed = effortUsed
    }
}

/// Live progress callbacks emitted off the main thread during reasoning & tool execution.
public enum ReasoningProgressUpdate: Equatable, Sendable {
    case thinking(summary: String, effort: ReasoningEffort)
    case runningTool(name: String, detail: String, effort: ReasoningEffort)
    case escalating(to: ReasoningEffort)
}

/// Structured output returned by the reasoning engine.
public struct ReasoningResponse: Equatable, Sendable {
    public let summary: String
    public let detail: String?
    public let effortUsed: ReasoningEffort
    public let dryRunPlan: DryRunPlan?
    public let escalated: Bool
    /// True when the reply presents structured tool data (e.g., file list or inspection table)
    /// that benefits from a visual card even in voice mode.
    public let isStructuredToolResult: Bool

    public init(
        summary: String,
        detail: String? = nil,
        effortUsed: ReasoningEffort,
        dryRunPlan: DryRunPlan? = nil,
        escalated: Bool = false,
        isStructuredToolResult: Bool = false
    ) {
        self.summary = summary
        self.detail = detail
        self.effortUsed = effortUsed
        self.dryRunPlan = dryRunPlan
        self.escalated = escalated
        self.isStructuredToolResult = isStructuredToolResult
    }
}

/// Async OpenAI-compatible reasoning client running strictly off main/audio threads
/// at concurrency 1 with automatic model discovery, dynamic reasoning effort, graceful
/// parameter fallback, rolling conversation & action memory, Cua Driver UI tools, and
/// dry-run safety gating.
public protocol ReasoningClientProtocol: Sendable {
    var configuration: SplashConfiguration { get async }
    var conversationTurnCount: Int { get async }
    var supportedReasoningEfforts: [ReasoningEffort] { get async }
    func updateConfiguration(_ newConfig: SplashConfiguration) async
    func setOverlayHandler(_ handler: (@Sendable (OverlayCommand) async -> OverlayCommandResult)?) async
    func setCanvasStateProvider(_ provider: (@Sendable () async -> String?)?) async
    func notifyExternalAppSwitch(reason: String) async
    func injectSteeringGuidance(_ guidance: String) async
    func clearConversationMemory() async
    func checkServerStatus() async -> SplashServerStatus
    func classifyEffort(for prompt: String) async -> ReasoningEffort
    func run(
        prompt: String,
        onProgress: (@Sendable (ReasoningProgressUpdate) -> Void)?
    ) async throws -> ReasoningResponse
    func executeApprovedPlan(
        _ plan: DryRunPlan,
        onProgress: (@Sendable (ReasoningProgressUpdate) -> Void)?
    ) async throws -> ReasoningResponse
    func cancelInFlight() async
}

/// Lightweight stub kept for unit tests or offline previews.
public actor StubSplashClient: ReasoningClientProtocol {
    public var configuration: SplashConfiguration
    public var conversationTurnCount: Int { 0 }
    public var supportedReasoningEfforts: [ReasoningEffort] { ReasoningEffort.allCases }

    public init(configuration: SplashConfiguration = SplashConfiguration()) {
        self.configuration = configuration
    }

    public func updateConfiguration(_ newConfig: SplashConfiguration) async {
        configuration = newConfig
    }

    public func setOverlayHandler(_ handler: (@Sendable (OverlayCommand) async -> OverlayCommandResult)?) async {}
    public func setCanvasStateProvider(_ provider: (@Sendable () async -> String?)?) async {}
    public func notifyExternalAppSwitch(reason: String) async {}
    public func injectSteeringGuidance(_ guidance: String) async {}
    public func clearConversationMemory() async {}

    public func checkServerStatus() async -> SplashServerStatus {
        .offline(reason: "Stub")
    }

    public func classifyEffort(for prompt: String) async -> ReasoningEffort {
        configuration.thinkingPreference.fixedEffort
    }

    public func run(
        prompt: String,
        onProgress: (@Sendable (ReasoningProgressUpdate) -> Void)? = nil
    ) async throws -> ReasoningResponse {
        let effort = await classifyEffort(for: prompt)
        onProgress?(.thinking(summary: "Thinking…", effort: effort))
        return ReasoningResponse(summary: "Stub response for: \(prompt)", effortUsed: effort)
    }

    public func executeApprovedPlan(
        _ plan: DryRunPlan,
        onProgress: (@Sendable (ReasoningProgressUpdate) -> Void)? = nil
    ) async throws -> ReasoningResponse {
        ReasoningResponse(summary: "Approved: \(plan.title)", effortUsed: plan.effortUsed)
    }

    public func cancelInFlight() async {}
}
