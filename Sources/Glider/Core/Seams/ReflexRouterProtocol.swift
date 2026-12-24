import Foundation

/// Safe, reversible action that can fire mid-sentence without waiting for LLM inference.
public struct ReflexAction: Equatable, Sendable, Identifiable {
    public let id: UUID
    /// Canonical deduplication key for this clause/action within a single utterance.
    public let dedupeKey: String
    public let title: String
    public let detail: String
    public let commandKind: CommandKind

    public enum CommandKind: Equatable, Sendable {
        case openURL(URL)
        case launchApp(bundleIdentifier: String?, appName: String)
        case closeApp(bundleIdentifier: String?, appName: String)
        case setMuted(Bool)
        case adjustVolume(deltaPercent: Int)
        case setVolume(percent: Int)
        case mediaPlayPause
        case mediaNextTrack
        case mediaPreviousTrack
        // Instant zero-model teaching canvas controls
        case canvasClear
        case canvasZoomIn(factor: Double)
        case canvasZoomOut(factor: Double)
        case canvasResetZoom
        case canvasCenter
        case canvasUndo
        case canvasDimRest
        case canvasUndim
        case canvasFocusPart(partName: String)
        case canvasRemovePart(partName: String)
        case custom(identifier: String)
    }

    public init(
        id: UUID = UUID(),
        dedupeKey: String,
        title: String,
        detail: String,
        commandKind: CommandKind
    ) {
        self.id = id
        self.dedupeKey = dedupeKey
        self.title = title
        self.detail = detail
        self.commandKind = commandKind
    }

    public var isCanvasCommand: Bool {
        switch commandKind {
        case .canvasClear, .canvasZoomIn, .canvasZoomOut, .canvasResetZoom,
             .canvasCenter, .canvasUndo, .canvasDimRest, .canvasUndim,
             .canvasFocusPart, .canvasRemovePart:
            return true
        default:
            return false
        }
    }
}

/// Result of evaluating a transcript against deterministic zero-LLM reflexes.
public struct ReflexEvaluation: Equatable, Sendable {
    /// Newly matched, non-duplicate reflex actions ready to execute immediately.
    public let matchedActions: [ReflexAction]
    /// Clauses that were NOT handled by any reflex and should be forwarded to the model.
    public let unhandledRemainder: String

    public init(matchedActions: [ReflexAction], unhandledRemainder: String) {
        self.matchedActions = matchedActions
        self.unhandledRemainder = unhandledRemainder
    }
}

/// Deterministic mid-sentence reflex matcher with clean model handoff.
public protocol ReflexRouterProtocol: Sendable {
    /// Resets per-utterance deduplication state when starting or aborting a session.
    func resetSession() async

    /// Evaluates a partial or finalized transcript, returning newly ready reflexes
    /// plus any unhandled clauses to forward to the model without re-executing fired clauses.
    func evaluate(
        in transcript: String,
        includeTrailingClause: Bool,
        visiblePartNames: [String],
        hasCanvasContent: Bool
    ) async -> ReflexEvaluation

    /// Executes a matched reversible reflex action off the main thread.
    func execute(_ action: ReflexAction) async throws
}

public extension ReflexRouterProtocol {
    func evaluate(in transcript: String, includeTrailingClause: Bool) async -> ReflexEvaluation {
        await evaluate(
            in: transcript,
            includeTrailingClause: includeTrailingClause,
            visiblePartNames: [],
            hasCanvasContent: false
        )
    }
}

/// Lightweight stub for tests.
public struct StubReflexRouter: ReflexRouterProtocol {
    public init() {}
    public func resetSession() async {}
    public func evaluate(
        in transcript: String,
        includeTrailingClause: Bool,
        visiblePartNames: [String],
        hasCanvasContent: Bool
    ) async -> ReflexEvaluation {
        ReflexEvaluation(matchedActions: [], unhandledRemainder: transcript)
    }
    public func execute(_ action: ReflexAction) async throws {}
}
