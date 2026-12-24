import Foundation

/// A streaming transcript chunk emitted by Apple's on-device SpeechAnalyzer / DictationTranscriber
/// (or an optional FluidAudio VAD-assisted pipeline in future milestones).
public struct SpeechTranscriptEvent: Equatable, Sendable {
    public let text: String
    public let isFinal: Bool
    public let audioLevel: Double
    public let timestamp: Date

    public init(
        text: String,
        isFinal: Bool,
        audioLevel: Double = 0,
        timestamp: Date = .now
    ) {
        self.text = text
        self.isFinal = isFinal
        self.audioLevel = audioLevel
        self.timestamp = timestamp
    }
}

/// Lifecycle state of the on-device speech pipeline.
public enum SpeechPipelineStatus: Equatable, Sendable {
    case idle
    case requestingPermissions
    case preparingAssets
    case streaming
    case unavailable(reason: String)

    public var shortLabel: String {
        switch self {
        case .idle: return "Ready"
        case .requestingPermissions: return "Requesting mic permission…"
        case .preparingAssets: return "Preparing on-device speech model…"
        case .streaming: return "Listening on-device…"
        case let .unavailable(reason): return reason
        }
    }
}

/// Seam for Milestone 2: On-device streaming STT (`SpeechAnalyzer` + `DictationTranscriber` + `AssetInventory`)
/// with optional `FluidAudio` Neural Engine VAD / endpointing.
public protocol SpeechPipelineProtocol: Sendable {
    var status: SpeechPipelineStatus { get async }
    func setHardwareAECEnabled(_ enabled: Bool) async
    func startStreaming(
        onStatusChange: (@Sendable (SpeechPipelineStatus) -> Void)?
    ) async throws -> AsyncStream<SpeechTranscriptEvent>
    func finishAudioAndDrain(timeoutMilliseconds: Int) async -> String?
    func stopStreaming() async
}

/// Lightweight stub kept for unit tests or offline UI previews.
public actor StubSpeechPipeline: SpeechPipelineProtocol {
    public private(set) var status: SpeechPipelineStatus = .idle

    public init() {}

    public func setHardwareAECEnabled(_ enabled: Bool) async {}

    public func startStreaming(
        onStatusChange: (@Sendable (SpeechPipelineStatus) -> Void)? = nil
    ) async throws -> AsyncStream<SpeechTranscriptEvent> {
        status = .streaming
        onStatusChange?(.streaming)
        return AsyncStream { continuation in
            continuation.onTermination = { _ in
                Task { await self.markIdle() }
            }
        }
    }

    public func finishAudioAndDrain(timeoutMilliseconds: Int = 500) async -> String? {
        status = .idle
        return nil
    }

    public func stopStreaming() async {
        status = .idle
    }

    private func markIdle() {
        status = .idle
    }
}
