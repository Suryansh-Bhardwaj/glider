import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import KeyboardShortcuts
import Observation
import Speech

/// Central @MainActor coordinator owning assistant state, live SpeechAnalyzer streaming with AEC,
/// self-echo transcript filtering, mid-sentence reflexes (including instant zero-model canvas
/// controls & compound commands), push-to-interrupt shortcut, hands-free voice loop, live barge-in,
/// short-term conversation memory, Low-locked reasoning effort, editable named-part teaching canvas
/// with camera & undo stack, Cua Driver virtual cursor & overlay annotations, dry-run confirmations,
/// global hotkeys, and kill switch.
@MainActor
@Observable
final class AppCoordinator {
    // MARK: - Observable UI State
    var assistantState: AssistantState = .idle
    private(set) var finalResponse = ""
    private var pinnedAnswer: AssistantState?
    var pillState: AssistantState { pinnedAnswer ?? assistantState }
    private func unpin() {
        if pinnedAnswer != nil, case .response = assistantState { assistantState = .idle }
        pinnedAnswer = nil
        finalResponse = ""
    }

    private var speechEpoch = UUID()
    private var turnID = UUID()
    private var activeToolName: String?
    private var isCriticalInFlightUIAction: Bool {
        activeToolName == "ui_interact"
    }
    private var stopTask: Task<Void, Never>?
    private var gatedUntil: ContinuousClock.Instant = .now
    private var gateClosed: Bool {
        disableVoiceBargeInOnSpeakers && (spokenFeedback.isSpeaking || ContinuousClock.now < gatedUntil)
    }
    private func playbackChanged(_ active: Bool) {
        isSpeakingAudio = active
        if !active { gatedUntil = .now.advanced(by: .milliseconds(700)) }
        guard disableVoiceBargeInOnSpeakers else { return }
        if active {
            resumeVoiceTask?.cancel()
            utteranceGeneration &+= 1
            GliderLogger.shared.info("AudioGate", "TTS started. Suspending STT, dropping partial/final input. Discarded buffered chars=\(lastEvaluatedTranscript.count)")
            stopListening(handoffRemainder: false)
        } else {
            GliderLogger.shared.info("AudioGate", "TTS ended. Discarding input for 700 ms")
            if continuousListeningAllowed && voiceSessionActive { scheduleVoiceLoopResume(after: 0.71) }
        }
    }

    /// Auto-clears an old diagram only when the user clearly switches to an unrelated task.
    /// Explicit clear/zoom/focus/undo commands are handled instantaneously by `LiveReflexRouter`.
    private func maybeAutoClearCanvasForUnrelatedTask(_ prompt: String) {
        guard hasCanvasContent else { return }
        let phrase = normalizeCommandPhrase(prompt)
        let related = phrase.range(
            of: #"\b(draw\w*|sketch\w*|canvas|background|foreground|stroke\w*|color\w*|colour\w*|picture|shapes?|diagram|illustration|part\w*|label\w*|zoom\w*|focus\w*|dim\w*|undim\w*|enlarge\w*|shrink\w*|resize\w*|center\w*|recenter\w*|undo|bigger|smaller|it|this|that|these|those|above|below|behind|beside|next to|on top)\b"#,
            options: .regularExpression
        ) != nil
        let newTask = phrase.range(
            of: #"^(?:please )?(?:open|launch|click|press|type|switch|search|look up|find|calculate|tell|read|send|write|summarize|run|play|set|what|when|who|where|why|how|can you open|new task|start over)\b"#,
            options: .regularExpression
        ) != nil
        let calculation = prompt.range(of: #"\d\s*[+*/×÷-]\s*\d"#, options: .regularExpression) != nil
        if (newTask || calculation) && !related {
            clearOverlay(recordUndo: true)
        }
    }

    private var allowOverlayClear = false
    private var didAnnotateInCurrentTurn = false
    private(set) var traceID: UUID?

    var inputText: String = ""
    var isPillVisible: Bool = true
    var highlights: [OverlayHighlight] = []
    var freeformDrawings: [FreeformDrawing] = []
    var canvasCamera: CanvasCameraState = .identity
    private var canvasUndoStack: [CanvasSnapshot] = []
    var virtualCursor: VirtualCursorState = VirtualCursorState()
    var isAgentCursorSuppressed: Bool = false
    var isPushToTalkActive: Bool = false
    private var isSteeringPTTActive: Bool = false
    var steeringDraft: SteeringDraft?
    var queuedPrompts: [String] = []
    var speechStatus: SpeechPipelineStatus = .idle
    var splashStatus: SplashServerStatus = .unknown
    var cuaDriverStatus: CuaDriverStatus = .unknown
    private var didAttemptCuaDriverAutoLaunch = false
    var selectedProviderPreset: APIProviderPreset
    var splashBaseURLText: String
    var backendAPIKeyText: String
    var backendModelOverrideText: String
    var hasStoredKeychainAPIKey: Bool = false
    var conversationTurnCount: Int = 0

    // Onboarding & Permissions
    var hasCompletedOnboarding: Bool
    var screenRecordingGranted: Bool = false
    var microphoneStatus: AVAuthorizationStatus = .notDetermined
    var speechRecognitionStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined

    // Sparkle Auto-Updates
    var isSparkleConfigured: Bool = false
    var automaticallyChecksForUpdates: Bool = true {
        didSet {
            UserDefaults.standard.set(automaticallyChecksForUpdates, forKey: Self.autoUpdateChecksKey)
            onSetAutomaticallyChecksForUpdates?(automaticallyChecksForUpdates)
        }
    }

    var selectedSettingsTab: SettingsTab = .general
    var availableReasoningEfforts: [ReasoningEffort] = ReasoningEffort.allCases
    var isRunningSelfTest: Bool = false
    var selfTestResults: [SelfTestStepResult] = []
    private var selfTestTask: Task<Void, Never>?
    private var selfTestWindow: NSWindow?

    var thinkingLevelPreference: ThinkingLevelPreference {
        didSet {
            UserDefaults.standard.set(thinkingLevelPreference.rawValue, forKey: Self.thinkingLevelKey)
            splashConfiguration.thinkingPreference = thinkingLevelPreference
            let updated = splashConfiguration
            let client = reasoningClient
            Task {
                await client.updateConfiguration(updated)
            }
        }
    }

    var executionMode: ExecutionMode {
        didSet {
            UserDefaults.standard.set(executionMode.rawValue, forKey: Self.executionModeKey)
            splashConfiguration.executionMode = executionMode
            let updated = splashConfiguration
            let client = reasoningClient
            let bridge = accessibilityBridge
            let mode = executionMode
            Task {
                await client.updateConfiguration(updated)
                await bridge.setExecutionMode(mode)
            }
        }
    }

    var voiceTriggerMode: VoiceTriggerMode {
        didSet {
            UserDefaults.standard.set(voiceTriggerMode.rawValue, forKey: Self.voiceTriggerModeKey)
            if voiceTriggerMode == .pushToTalkOnly {
                voiceSessionActive = false
                resumeVoiceTask?.cancel()
                stopBargeInWatch()
            }
        }
    }

    var speechOutputMode: SpeechOutputMode {
        didSet {
            if oldValue != speechOutputMode { unpin() }
            UserDefaults.standard.set(speechOutputMode.rawValue, forKey: Self.speechOutputModeKey)
            spokenFeedback.isEnabled = (speechOutputMode != .textOnly)
            if speechOutputMode == .textOnly {
                spokenFeedback.stopImmediately()
            } else if !isPushToTalkActive && !isSteeringPTTActive {
                voiceSessionActive = false
                resumeVoiceTask?.cancel()
                stopBargeInWatch()
            }
        }
    }

    var disableVoiceBargeInOnSpeakers: Bool {
        didSet {
            if disableVoiceBargeInOnSpeakers && spokenFeedback.isSpeaking { playbackChanged(true) }
            UserDefaults.standard.set(disableVoiceBargeInOnSpeakers, forKey: Self.disableSpeakerBargeInKey)
        }
    }

    var useHardwareAEC: Bool {
        didSet {
            UserDefaults.standard.set(useHardwareAEC, forKey: Self.useHardwareAECKey)
            let enabled = useHardwareAEC
            let pipeline = speechPipeline
            Task {
                await pipeline.setHardwareAECEnabled(enabled)
            }
        }
    }

    var voiceEngine: VoiceEngine {
        didSet {
            spokenFeedback.voiceEngine = voiceEngine
            kokoroAssetStatus = spokenFeedback.assetStatus
        }
    }

    var selectedKokoroVoiceID: String {
        didSet {
            spokenFeedback.selectedKokoroVoiceID = selectedKokoroVoiceID
            kokoroAssetStatus = spokenFeedback.assetStatus
        }
    }

    var kokoroAssetStatus: KokoroAssetStatus = .weightsMissing

    var selectedVoiceID: String {
        didSet {
            spokenFeedback.selectedVoiceID = selectedVoiceID
        }
    }

    var showTextCardsDuringVoice: Bool {
        didSet {
            UserDefaults.standard.set(showTextCardsDuringVoice, forKey: Self.showTextCardsDuringVoiceKey)
        }
    }

    var voiceSessionActive: Bool = false
    var isSpeakingAudio: Bool = false
    var isBargeInWatching: Bool = false
    var lastInputWasVoice: Bool = false
    var lastResponseIsStructured: Bool = false

    var lastReflexBadge: String?
    var liveAudioLevel: Double = 0
    var liveWaveBars: [Double] = [0.12, 0.12, 0.12, 0.12]
    var splashConfiguration: SplashConfiguration
    var lastKillSwitchTriggeredAt: Date?
    var accessibilityTrusted: Bool = GlobalKillSwitch.isAccessibilityTrusted

    var availableVoices: [VoiceOption] {
        spokenFeedback.availableVoices
    }

    var isSelectedKokoroVoiceDownloaded: Bool {
        spokenFeedback.isSelectedKokoroVoiceDownloaded
    }

    var areKokoroWeightsInstalled: Bool {
        spokenFeedback.areCoreMLWeightsInstalled
    }

    var spokenRepliesEnabled: Bool {
        speechOutputMode != .textOnly
    }

    var continuousListeningAllowed: Bool {
        speechOutputMode == .textOnly && (voiceTriggerMode == .continuousOnly || voiceTriggerMode == .both)
    }

    var pushToTalkAllowed: Bool {
        voiceTriggerMode == .pushToTalkOnly || voiceTriggerMode == .both
    }

    var hasCanvasContent: Bool {
        !freeformDrawings.isEmpty || !highlights.isEmpty
    }

    var visibleCanvasPartNames: [String] {
        freeformDrawings.flatMap { $0.parts.map(\.name) }
    }

    var isListening: Bool {
        if case .listening = assistantState { return true }
        return !isBargeInWatching && (
            speechStatus == .requestingPermissions
                || speechStatus == .preparingAssets
                || speechStatus == .streaming
        )
    }

    var isSplashBusy: Bool {
        splashTask != nil
    }

    var isDrivingScreen: Bool {
        (activeToolName == "ui_interact" || isAgentCursorSuppressed) && isSplashBusy
    }

    var canBargeIn: Bool {
        isSplashBusy || spokenFeedback.isSpeaking || {
            if case .response = assistantState { return true }
            if case .thinking = assistantState { return true }
            return false
        }()
    }

    var shouldShowResponseCard: Bool {
        guard case let .response(_, detail, _) = pillState else {
            return false
        }
        switch speechOutputMode {
        case .textOnly:
            return true
        case .voiceOnly:
            return detail != nil && (lastResponseIsStructured || showTextCardsDuringVoice)
        case .auto:
            guard detail != nil else { return !lastInputWasVoice }
            if !lastInputWasVoice || showTextCardsDuringVoice {
                return true
            }
            return lastResponseIsStructured
        }
    }

    // MARK: - Engines & Seams
    let speechPipeline: any SpeechPipelineProtocol
    let reflexRouter: any ReflexRouterProtocol
    let reasoningClient: any ReasoningClientProtocol
    let accessibilityBridge: any AccessibilityBridgeProtocol

    // MARK: - Services & Tasks
    private static let savedProviderPresetKey = "glider.providerPreset"
    private static let savedSplashURLKey = "glider.splashBaseURL"
    private static let legacyBackendAPIKeyKey = "glider.backendAPIKey"
    private static let savedBackendModelKey = "glider.backendModelOverride"
    private static let thinkingLevelKey = "glider.thinkingLevelPreference"
    private static let executionModeKey = "glider.executionMode"
    private static let voiceTriggerModeKey = "glider.voiceTriggerMode"
    private static let speechOutputModeKey = "glider.speechOutputMode"
    private static let disableSpeakerBargeInKey = "glider.disableVoiceBargeInOnSpeakers"
    private static let useHardwareAECKey = "glider.useHardwareAEC"
    private static let showTextCardsDuringVoiceKey = "glider.showTextCardsDuringVoice"
    private static let hasCompletedOnboardingKey = "glider.hasCompletedOnboarding"
    private static let autoUpdateChecksKey = "glider.automaticallyChecksForUpdates"

    private let demoController = DemoScenarioController()
    private let spokenFeedback = KokoroTTSService()
    private var killSwitch: GlobalKillSwitch?
    private var commandDoubleTapMonitor: CommandDoubleTapMonitor?
    private var speechTask: Task<Void, Never>?
    private var pauseHandoffTask: Task<Void, Never>?
    private var splashTask: Task<Void, Never>?
    private var reflexBadgeTask: Task<Void, Never>?
    private var statusResetTask: Task<Void, Never>?
    private var overlayAutoClearTask: Task<Void, Never>?
    private var cursorIdleTask: Task<Void, Never>?
    private var cursorAutoHideTask: Task<Void, Never>?
    private var drawingAnimationCursorEndTime: Date = .distantPast
    private var lastDrawingEndPoint: CGPoint?
    private var drawingExitTask: Task<Void, Never>?
    private var resumeVoiceTask: Task<Void, Never>?
    private var lastEvaluatedTranscript: String = ""
    private var activeDryRunPlan: DryRunPlan?
    private var utteranceGeneration: UInt64 = 0

    private static let incompleteTrailingWords: Set<String> = [
        "and", "or", "but", "so", "then", "also", "to", "for", "of", "with",
        "in", "on", "at", "by", "from", "about", "into", "onto", "the", "a",
        "an", "my", "your", "this", "that", "these", "those", "where", "when",
        "what", "which", "who", "how", "if", "i", "you", "can", "could",
        "would", "should", "please", "like", "says", "called", "named",
        "find", "open", "circle", "point", "send", "tell", "show", "draft", "is", "are"
    ]

    private static let memoryResetPhrases: Set<String> = [
        "new chat", "forget that", "forget everything", "clear memory",
        "reset memory", "reset conversation", "reset chat", "start over"
    ]

    private static let bargeInStopPhrases: Set<String> = [
        "stop", "cancel", "wait", "hold on", "never mind", "nevermind", "abort", "quiet", "shut up"
    ]

    var onVisibilityChanged: ((Bool) -> Void)?
    var onOverlayContentChanged: ((Bool) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenOnboarding: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onSetAutomaticallyChecksForUpdates: ((Bool) -> Void)?
    var onThreeDCommand: ((ThreeDCommand) -> OverlayCommandResult)?
    private var pttReleaseTask: Task<Void, Never>?
    var activeScreenFrameProvider: (() -> CGRect)?
    var globalPointToCanvasConverter: ((CGPoint) -> CGPoint)?
    var globalRectToCanvasConverter: ((CGRect) -> CGRect)?
    var cursorTopLeftProvider: (() -> CGPoint?)?

    init(
        speechPipeline: any SpeechPipelineProtocol = SpeechAnalyzerPipeline(),
        reflexRouter: any ReflexRouterProtocol = LiveReflexRouter(),
        reasoningClient: (any ReasoningClientProtocol)? = nil,
        accessibilityBridge: any AccessibilityBridgeProtocol = CuaDriverBridge()
    ) {
        let defaultSplashURL = APIProviderPreset.localSplash.defaultBaseURLString
        let savedURLString = UserDefaults.standard.string(forKey: Self.savedSplashURLKey)
            ?? defaultSplashURL
        let parsedURL = URL(string: savedURLString) ?? URL(string: defaultSplashURL)!
        let savedPresetRaw = UserDefaults.standard.string(forKey: Self.savedProviderPresetKey)
        let resolvedPreset = savedPresetRaw.flatMap(APIProviderPreset.init(rawValue:))
            ?? APIProviderPreset.infer(from: parsedURL.absoluteString)

        // Migrate any legacy plaintext API key from UserDefaults into macOS Keychain and scrub it.
        KeychainService.migrateLegacyUserDefaultsKeyIfNeeded(
            legacyKey: Self.legacyBackendAPIKeyKey,
            targetPreset: resolvedPreset
        )
        let savedAPIKey = KeychainService.loadAPIKey(for: resolvedPreset)
        let savedModel = UserDefaults.standard.string(forKey: Self.savedBackendModelKey) ?? ""

        let savedThinkingRaw = UserDefaults.standard.string(forKey: Self.thinkingLevelKey)
        let resolvedThinking = savedThinkingRaw.flatMap(ThinkingLevelPreference.init(rawValue:)) ?? .low
        let savedExecutionRaw = UserDefaults.standard.string(forKey: Self.executionModeKey)
        let resolvedExecutionMode = savedExecutionRaw.flatMap(ExecutionMode.init(rawValue:)) ?? .background
        let config = SplashConfiguration(
            baseURL: parsedURL,
            apiKey: savedAPIKey,
            modelOverride: savedModel,
            thinkingPreference: resolvedThinking,
            executionMode: resolvedExecutionMode
        )

        self.splashConfiguration = config
        self.selectedProviderPreset = resolvedPreset
        self.splashBaseURLText = parsedURL.absoluteString
        self.backendAPIKeyText = savedAPIKey
        self.backendModelOverrideText = savedModel
        self.hasStoredKeychainAPIKey = !savedAPIKey.isEmpty
        self.thinkingLevelPreference = resolvedThinking
        self.executionMode = resolvedExecutionMode
        self.hasCompletedOnboarding = UserDefaults.standard.bool(forKey: Self.hasCompletedOnboardingKey)
        if UserDefaults.standard.object(forKey: Self.autoUpdateChecksKey) != nil {
            self.automaticallyChecksForUpdates = UserDefaults.standard.bool(forKey: Self.autoUpdateChecksKey)
        }

        let savedTriggerRaw = UserDefaults.standard.string(forKey: Self.voiceTriggerModeKey)
        self.voiceTriggerMode = savedTriggerRaw.flatMap(VoiceTriggerMode.init(rawValue:)) ?? .both
        self.speechPipeline = speechPipeline
        self.reflexRouter = reflexRouter
        self.accessibilityBridge = accessibilityBridge
        self.reasoningClient = reasoningClient ?? SplashReasoningClient(
            configuration: config,
            toolExecutor: LocalToolExecutor(accessibilityBridge: accessibilityBridge)
        )

        let savedModeRaw = UserDefaults.standard.string(forKey: Self.speechOutputModeKey)
        let resolvedMode = savedModeRaw.flatMap(SpeechOutputMode.init(rawValue:)) ?? .auto
        self.speechOutputMode = resolvedMode
        self.disableVoiceBargeInOnSpeakers = UserDefaults.standard.bool(forKey: Self.disableSpeakerBargeInKey)
        self.useHardwareAEC = UserDefaults.standard.bool(forKey: Self.useHardwareAECKey)
        self.spokenFeedback.isEnabled = (resolvedMode != .textOnly)
        self.voiceEngine = spokenFeedback.voiceEngine
        self.selectedKokoroVoiceID = spokenFeedback.selectedKokoroVoiceID
        self.kokoroAssetStatus = spokenFeedback.assetStatus
        self.selectedVoiceID = spokenFeedback.selectedVoiceID
        self.showTextCardsDuringVoice = UserDefaults.standard.bool(forKey: Self.showTextCardsDuringVoiceKey)
        spokenFeedback.onPlaybackChange = { [weak self] active in self?.playbackChanged(active) }
        spokenFeedback.onAssetStatusChange = { [weak self] status in self?.kokoroAssetStatus = status }
    }

    func startServices() {
        refreshAccessibilityStatus()
        refreshSplashStatus()
        refreshCuaDriverStatus(autoLaunch: true)
        refreshConversationTurnCount()

        let client = reasoningClient
        let bridge = accessibilityBridge
        let initialMode = executionMode
        Task { [weak self] in
            await bridge.setExecutionMode(initialMode)
            await client.setOverlayHandler { [weak self] command in
                await MainActor.run { [weak self] in
                    self?.handleOverlayCommand(command) ?? .failure("Overlay canvas unavailable.")
                }
            }
            await client.setCanvasStateProvider { [weak self] in
                await MainActor.run {
                    self?.canvasStateSummaryForModel()
                }
            }
        }

        KeyboardShortcuts.onKeyUp(for: .toggleAssistant) { [weak self] in
            Task { @MainActor [weak self] in
                self?.togglePill()
            }
        }

        KeyboardShortcuts.onKeyUp(for: .pushToInterrupt) { [weak self] in
            Task { @MainActor [weak self] in
                self?.pushToInterrupt()
            }
        }

        KeyboardShortcuts.onKeyUp(for: .demoHighlight) { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerClickThroughHighlightDemo()
            }
        }

        KeyboardShortcuts.onKeyUp(for: .emergencyKillSwitch) { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerKillSwitch(source: "Shortcut")
            }
        }

        let killSwitch = GlobalKillSwitch { [weak self] in
            self?.triggerKillSwitch(source: "Double-Esc")
        }
        killSwitch.start()
        self.killSwitch = killSwitch

        let cmdMonitor = CommandDoubleTapMonitor(
            onActivate: { [weak self] in
                self?.handleCommandDoubleTapActivate()
            },
            onRelease: { [weak self] holdDuration in
                self?.handleCommandDoubleTapRelease(holdDuration: holdDuration)
            }
        )
        cmdMonitor.start()
        self.commandDoubleTapMonitor = cmdMonitor
    }

    func stopServices() {
        utteranceGeneration &+= 1
        voiceSessionActive = false
        isPushToTalkActive = false
        isSteeringPTTActive = false
        resumeVoiceTask?.cancel()
        stopListening(handoffRemainder: false)
        cancelSplashWork()
        spokenFeedback.stopImmediately()
        demoController.cancel()
        statusResetTask?.cancel()
        overlayAutoClearTask?.cancel()
        cursorIdleTask?.cancel()
        cursorAutoHideTask?.cancel()
        resetDrawingAnimationTimeline()
        killSwitch?.stop()
        commandDoubleTapMonitor?.stop()
    }

    func refreshAccessibilityStatus() {
        accessibilityTrusted = GlobalKillSwitch.isAccessibilityTrusted
    }

    func refreshAllPermissions() {
        accessibilityTrusted = GlobalKillSwitch.isAccessibilityTrusted
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        speechRecognitionStatus = SFSpeechRecognizer.authorizationStatus()
    }

    func requestMicrophonePermission() {
        Task { @MainActor [weak self] in
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            self?.refreshAllPermissions()
        }
    }

    func requestSpeechRecognitionPermission() {
        SFSpeechRecognizer.requestAuthorization { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllPermissions()
            }
        }
    }

    func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        refreshAllPermissions()
        openPrivacyPane("Privacy_ScreenCapture")
    }

    func openPrivacyPane(_ pane: String) {
        var components = URLComponents()
        components.scheme = "x-apple.systempreferences"
        components.path = "com.apple.preference.security"
        components.query = pane
        if let url = components.url {
            NSWorkspace.shared.open(url)
        }
    }

    func completeOnboarding() {
        hasCompletedOnboarding = true
        UserDefaults.standard.set(true, forKey: Self.hasCompletedOnboardingKey)
    }

    func openOnboarding() {
        refreshAllPermissions()
        onOpenOnboarding?()
    }

    func checkForUpdates() {
        onCheckForUpdates?()
    }

    func refreshCuaDriverStatus(autoLaunch: Bool = false) {
        cuaDriverStatus = .checking
        let bridge = accessibilityBridge
        let shouldTryAutoLaunch = autoLaunch && !didAttemptCuaDriverAutoLaunch
        Task.detached(priority: .utility) { [weak self] in
            var status = await bridge.checkDriverStatus()
            if shouldTryAutoLaunch,
               case .offline = status,
               FileManager.default.fileExists(atPath: "/Applications/CuaDriver.app") {
                await MainActor.run { [weak self] in
                    self?.didAttemptCuaDriverAutoLaunch = true
                }
                GliderLogger.shared.info("CuaDriver", "Socket offline on startup; auto-launching /Applications/CuaDriver.app in background.")
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-g", "-a", "CuaDriver"]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try? proc.run()
                proc.waitUntilExit()

                for _ in 0..<4 {
                    try? await Task.sleep(for: .milliseconds(900))
                    status = await bridge.checkDriverStatus()
                    if case .online = status {
                        break
                    }
                }
            }
            await MainActor.run { [weak self] in
                self?.cuaDriverStatus = status
            }
        }
    }

    func refreshConversationTurnCount() {
        let client = reasoningClient
        Task.detached(priority: .utility) { [weak self] in
            let count = await client.conversationTurnCount
            await MainActor.run {
                self?.conversationTurnCount = count
            }
        }
    }

    func clearConversationMemory(silent: Bool = false) {
        unpin()
        utteranceGeneration &+= 1
        cancelSplashWork()
        spokenFeedback.stopImmediately()
        clearOverlay()
        conversationTurnCount = 0

        let client = reasoningClient
        Task.detached(priority: .userInitiated) {
            await client.clearConversationMemory()
        }

        if !silent {
            showPill()
            showTransientBanner("Memory cleared · New chat", isWarning: false, duration: 1.5)
        }
    }

    func testSelectedVoice() {
        spokenFeedback.testCurrentVoice()
    }

    func downloadSelectedKokoroVoice() {
        spokenFeedback.downloadSelectedKokoroVoice()
    }

    func refreshKokoroStatus() {
        spokenFeedback.refreshAssetStatus()
        kokoroAssetStatus = spokenFeedback.assetStatus
    }

    func selectProviderPreset(_ preset: APIProviderPreset) {
        selectedProviderPreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: Self.savedProviderPresetKey)

        if !preset.defaultBaseURLString.isEmpty {
            splashBaseURLText = preset.defaultBaseURLString
        }
        backendModelOverrideText = preset.defaultModelID

        let storedKey = KeychainService.loadAPIKey(for: preset)
        backendAPIKeyText = storedKey
        hasStoredKeychainAPIKey = !storedKey.isEmpty

        if !splashBaseURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            applySplashBaseURL()
        }
    }

    func clearCurrentPresetAPIKey() {
        _ = KeychainService.deleteAPIKey(for: selectedProviderPreset)
        UserDefaults.standard.removeObject(forKey: Self.legacyBackendAPIKeyKey)
        backendAPIKeyText = ""
        hasStoredKeychainAPIKey = false
        splashConfiguration.apiKey = ""

        let updated = splashConfiguration
        let client = reasoningClient
        Task { [weak self] in
            await client.updateConfiguration(updated)
            await MainActor.run {
                self?.refreshSplashStatus()
            }
        }
    }

    func applyBackendPreset(baseURL: String, modelOverride: String? = nil) {
        splashBaseURLText = baseURL
        if let modelOverride {
            backendModelOverrideText = modelOverride
        }
        applySplashBaseURL()
    }

    func applyLocalBackendPreset(port: Int) {
        switch port {
        case 8000: selectProviderPreset(.localSplash)
        case 11434: selectProviderPreset(.ollama)
        case 1234: selectProviderPreset(.lmStudio)
        default:
            var components = URLComponents()
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = port
            components.path = "/v1"
            if let urlString = components.string {
                applyBackendPreset(baseURL: urlString)
            }
        }
    }

    func applySplashBaseURL() {
        let trimmed = splashBaseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            splashStatus = .offline(reason: "Invalid URL")
            return
        }
        let cleanedKey = backendAPIKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedModel = backendModelOverrideText.trimmingCharacters(in: .whitespacesAndNewlines)

        UserDefaults.standard.set(selectedProviderPreset.rawValue, forKey: Self.savedProviderPresetKey)
        UserDefaults.standard.set(url.absoluteString, forKey: Self.savedSplashURLKey)
        UserDefaults.standard.removeObject(forKey: Self.legacyBackendAPIKeyKey)
        UserDefaults.standard.set(cleanedModel, forKey: Self.savedBackendModelKey)

        _ = KeychainService.saveAPIKey(cleanedKey, for: selectedProviderPreset)
        hasStoredKeychainAPIKey = !cleanedKey.isEmpty

        splashConfiguration.baseURL = url
        splashConfiguration.apiKey = cleanedKey
        splashConfiguration.modelOverride = cleanedModel
        splashConfiguration.thinkingPreference = thinkingLevelPreference
        splashConfiguration.executionMode = executionMode

        let updated = splashConfiguration
        let client = reasoningClient
        Task { [weak self] in
            await client.updateConfiguration(updated)
            await MainActor.run {
                self?.refreshSplashStatus()
            }
        }
    }

    func refreshSplashStatus() {
        splashStatus = .checking
        let client = reasoningClient
        Task.detached(priority: .utility) { [weak self] in
            let status = await client.checkServerStatus()
            let efforts = await client.supportedReasoningEfforts
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.splashStatus = status
                self.availableReasoningEfforts = efforts.isEmpty ? ReasoningEffort.allCases : efforts
                let currentEffort = self.thinkingLevelPreference.fixedEffort
                if !self.availableReasoningEfforts.contains(currentEffort), let first = self.availableReasoningEfforts.first {
                    self.thinkingLevelPreference = ThinkingLevelPreference.from(effort: first)
                }
            }
        }
    }

    // MARK: - Pill Visibility & State Transitions

    func togglePill() {
        if isPillVisible {
            hidePill()
        } else {
            showPill()
        }
    }

    func showPill() {
        isPillVisible = true
        onVisibilityChanged?(true)
    }

    func hidePill() {
        unpin()
        utteranceGeneration &+= 1
        voiceSessionActive = false
        resumeVoiceTask?.cancel()
        stopListening(handoffRemainder: false)
        cancelSplashWork()
        spokenFeedback.stopImmediately()
        demoController.cancel()
        assistantState = .idle
        isPillVisible = false
        onVisibilityChanged?(false)
    }

    func setState(_ newState: AssistantState) {
        statusResetTask?.cancel()
        if !isPillVisible {
            showPill()
        }
        assistantState = newState
    }

    func dismissResponse() {
        unpin()
        statusResetTask?.cancel()
        spokenFeedback.stopImmediately()
        if case .response = assistantState {
            assistantState = .idle
        }
    }

    // MARK: - Double-Tap ⌘ Push-to-Talk & 3-Way Active Run Steering

    func setAgentCursorSuppressed(_ suppressed: Bool) {
        let changed = isAgentCursorSuppressed != suppressed
        isAgentCursorSuppressed = suppressed
        if suppressed {
            traceID = nil
            cursorIdleTask?.cancel()
            cursorAutoHideTask?.cancel()
            resetDrawingAnimationTimeline()
            virtualCursor.isVisible = false
        }
        if changed || suppressed {
            notifyOverlayVisibility()
        }
    }

    private func handleCommandDoubleTapActivate() {
        guard pushToTalkAllowed else {
            GliderLogger.shared.info("PTT", "Ignoring Double-Tap ⌘ because Voice Trigger Mode is Continuous (Always-On).")
            return
        }
        pttReleaseTask?.cancel()
        pttReleaseTask = nil

        if isSplashBusy {
            GliderLogger.shared.info("Steer", "Double-Tap ⌘ activated during active run -> steering voice capture")
            resumeVoiceTask?.cancel()
            pauseHandoffTask?.cancel()
            spokenFeedback.stopImmediately()
            gatedUntil = .now
            stopBargeInWatch()
            isPushToTalkActive = false
            isSteeringPTTActive = true
            steeringDraft = SteeringDraft(prompt: "", isCapturingVoice: true)
            showPill()
            startSteeringVoiceCapture()
            return
        }

        GliderLogger.shared.info("PTT", "Double-Tap ⌘ push-to-talk activated")
        unpin()
        utteranceGeneration &+= 1
        resumeVoiceTask?.cancel()
        pauseHandoffTask?.cancel()
        statusResetTask?.cancel()
        demoController.cancel()
        spokenFeedback.stopImmediately()
        gatedUntil = .now
        steeringDraft = nil
        isSteeringPTTActive = false
        stopListening(handoffRemainder: false)
        showPill()
        voiceSessionActive = continuousListeningAllowed
        startListening(pushToTalk: true)
    }

    private func handleCommandDoubleTapRelease(holdDuration: Double) {
        guard pushToTalkAllowed else { return }
        let wasSteering = isSteeringPTTActive
        let wasPTT = isPushToTalkActive
        guard wasSteering || wasPTT else { return }

        isSteeringPTTActive = false
        isPushToTalkActive = false
        pauseHandoffTask?.cancel()
        pauseHandoffTask = nil

        let generation = utteranceGeneration
        let capturedBeforeDrain = lastEvaluatedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let pipeline = speechPipeline
        let previousStop = stopTask

        pttReleaseTask?.cancel()
        let drainTask = Task { @MainActor [weak self] in
            await previousStop?.value
            let drained = await pipeline.finishAudioAndDrain(timeoutMilliseconds: 500)
            guard let self, !Task.isCancelled else { return }

            // Cleanly detach the stream consumer now that the pipeline has drained & torn down.
            self.speechEpoch = UUID()
            self.speechTask?.cancel()
            self.speechTask = nil
            self.isBargeInWatching = false
            self.speechStatus = .idle
            self.liveAudioLevel = 0
            self.liveWaveBars = [0.12, 0.12, 0.12, 0.12]

            let liveSnapshot = self.lastEvaluatedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            self.lastEvaluatedTranscript = ""

            let bestText: String = {
                let candidates = [drained?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", liveSnapshot, capturedBeforeDrain]
                    .filter { !$0.isEmpty }
                return candidates.max(by: { $0.count < $1.count }) ?? ""
            }()

            if wasSteering {
                GliderLogger.shared.info("Steer", "Double-Tap ⌘ released after \(String(format: "%.2f", holdDuration))s (chars=\(bestText.count))")
                self.steeringDraft = SteeringDraft(prompt: bestText, isCapturingVoice: false)
                return
            }

            guard self.utteranceGeneration == generation else { return }
            GliderLogger.shared.info("PTT", "Double-Tap ⌘ released after \(String(format: "%.2f", holdDuration))s -> settled handoff (chars=\(bestText.count))")
            if !bestText.isEmpty {
                self.lastInputWasVoice = true
                self.finalizeUtteranceAndHandoff(transcript: bestText, generation: generation)
            } else {
                let router = self.reflexRouter
                Task.detached(priority: .userInitiated) {
                    await router.resetSession()
                }
                if case .listening = self.assistantState {
                    self.assistantState = .idle
                }
            }
        }
        pttReleaseTask = drainTask
        stopTask = drainTask
    }

    // MARK: - Interactive Self-Test Diagnostic

    func openSettings(tab: SettingsTab? = nil) {
        if let tab {
            selectedSettingsTab = tab
        }
        onOpenSettings?()
    }

    func runSelfTest(openDiagnosticsTab: Bool = false) {
        guard !isRunningSelfTest else { return }
        if openDiagnosticsTab {
            openSettings(tab: .diagnostics)
        }
        isRunningSelfTest = true
        selfTestResults = [
            SelfTestStepResult(id: "backend", title: "Backend & Model", status: .pending, detail: "Waiting…"),
            SelfTestStepResult(id: "driver", title: "Cua Driver & AX Permission", status: .pending, detail: "Waiting…"),
            SelfTestStepResult(id: "cursor", title: "Cursor, Click, Type & AX Readback", status: .pending, detail: "Waiting…")
        ]

        selfTestTask?.cancel()
        selfTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isRunningSelfTest = false
                self.closeSelfTestWindow()
            }

            // Step A: Backend & model reachability
            self.updateSelfTestStep("backend", status: .running, detail: "Checking…")
            let serverStatus = await self.reasoningClient.checkServerStatus()
            let efforts = await self.reasoningClient.supportedReasoningEfforts
            self.splashStatus = serverStatus
            self.availableReasoningEfforts = efforts.isEmpty ? ReasoningEffort.allCases : efforts
            switch serverStatus {
            case let .online(modelID):
                self.updateSelfTestStep("backend", status: .passed, detail: "Online · \(modelID)")
            case let .offline(reason):
                self.updateSelfTestStep("backend", status: .failed, detail: "Offline (\(reason))")
            case .unknown, .checking:
                self.updateSelfTestStep("backend", status: .failed, detail: "Unavailable")
            }

            // Step B: Cua Driver socket + native AX permission
            self.updateSelfTestStep("driver", status: .running, detail: "Checking…")
            let driverStatus = await self.accessibilityBridge.checkDriverStatus()
            self.cuaDriverStatus = driverStatus
            self.refreshAccessibilityStatus()
            let axOK = self.accessibilityTrusted
            let driverOK = driverStatus.isOnline
            let driverDetail = "Cua Driver: \(driverStatus.shortLabel) · Native AX: \(axOK ? "Granted" : "Not granted")"
            self.updateSelfTestStep("driver", status: (driverOK || axOK) ? .passed : .failed, detail: driverDetail)

            // Step C: Ephemeral test field -> cursor glide -> click -> type -> AX readback
            self.updateSelfTestStep("cursor", status: .running, detail: "Opening temporary test field…")
            let testValue = "Glider test OK"
            let (panel, textField) = self.presentSelfTestWindow()
            try? await Task.sleep(for: .milliseconds(260))

            guard let screen = panel.screen ?? NSScreen.main else {
                self.updateSelfTestStep("cursor", status: .failed, detail: "No active screen available.")
                return
            }
            let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
            let fieldRectInWindow = textField.convert(textField.bounds, to: nil)
            let fieldRectOnScreen = panel.convertToScreen(fieldRectInWindow)
            let globalTopLeftCenter = CGPoint(
                x: fieldRectOnScreen.midX,
                y: primaryH - fieldRectOnScreen.midY
            )

            _ = self.handleOverlayCommand(.setCursorSuppressed(false))
            _ = self.handleOverlayCommand(.glideCursor(globalPoint: globalTopLeftCenter, mode: .gliding, label: "Self-Test"))
            try? await Task.sleep(for: .milliseconds(360))
            _ = self.handleOverlayCommand(.clickPulse(globalPoint: globalTopLeftCenter, label: "Self-Test"))
            try? await Task.sleep(for: .milliseconds(160))

            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(textField)
            textField.stringValue = ""
            _ = self.handleOverlayCommand(.glideCursor(globalPoint: globalTopLeftCenter, mode: .typing, label: "Typing test"))
            try? await Task.sleep(for: .milliseconds(180))
            textField.stringValue = testValue
            try? await Task.sleep(for: .milliseconds(150))

            let readback = self.readAXValue(from: textField)
            if let readback, readback.contains(testValue) {
                self.updateSelfTestStep("cursor", status: .passed, detail: "Cursor moved, clicked, typed & AX verified (\(readback))")
            } else if textField.stringValue == testValue {
                let note = axOK ? "AX value readback returned nil" : "Native AX not granted (in-app value matched)"
                self.updateSelfTestStep("cursor", status: axOK ? .failed : .passed, detail: note)
            } else {
                self.updateSelfTestStep("cursor", status: .failed, detail: "Expected \(testValue), got \(readback ?? textField.stringValue)")
            }

            try? await Task.sleep(for: .milliseconds(380))
            _ = self.handleOverlayCommand(.hideCursor)
            self.closeSelfTestWindow()

            let passedCount = self.selfTestResults.filter { $0.status == .passed }.count
            let totalCount = self.selfTestResults.count
            self.showTransientBanner("Self-Test: \(passedCount)/\(totalCount) passed", isWarning: passedCount < totalCount, duration: 2.8)
        }
    }

    private func updateSelfTestStep(_ id: String, status: SelfTestStepStatus, detail: String) {
        if let idx = selfTestResults.firstIndex(where: { $0.id == id }) {
            selfTestResults[idx].status = status
            selfTestResults[idx].detail = detail
        }
    }

    private func presentSelfTestWindow() -> (NSWindow, NSTextField) {
        closeSelfTestWindow()
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 112),
            styleMask: [.titled, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "Glider Self-Test"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.center()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 112))
        let label = NSTextField(labelWithString: "Temporary safe target — closes automatically")
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.frame = NSRect(x: 18, y: 74, width: 284, height: 18)

        let textField = NSTextField(frame: NSRect(x: 18, y: 36, width: 284, height: 26))
        textField.placeholderString = "Self-test input…"
        textField.setAccessibilityLabel("Glider Self-Test Input")

        content.addSubview(label)
        content.addSubview(textField)
        panel.contentView = content
        panel.makeKeyAndOrderFront(nil)
        self.selfTestWindow = panel
        return (panel, textField)
    }

    private func closeSelfTestWindow() {
        selfTestWindow?.orderOut(nil)
        selfTestWindow?.close()
        selfTestWindow = nil
    }

    private func readAXValue(from control: NSControl) -> String? {
        let appElem = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let raw = focusedRef,
           CFGetTypeID(raw) == AXUIElementGetTypeID() {
            let focused = unsafeDowncast(raw, to: AXUIElement.self)
            var valueRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valueRef) == .success,
               let s = valueRef as? String {
                return s
            }
        }
        return control.accessibilityValue() as? String
    }

    private func startSteeringVoiceCapture() {
        isBargeInWatching = false
        lastEvaluatedTranscript = ""
        liveAudioLevel = 0
        liveWaveBars = [0.12, 0.12, 0.12, 0.12]
        speechTask?.cancel()
        speechStatus = .requestingPermissions
        startSpeechStream(bargeInMode: false)
    }

    func updateSteeringPrompt(_ text: String) {
        guard var draft = steeringDraft else { return }
        draft.prompt = text
        steeringDraft = draft
    }

    func dismissSteeringDraft() {
        if isSteeringPTTActive {
            isSteeringPTTActive = false
            stopListening(handoffRemainder: false)
        }
        steeringDraft = nil
    }

    func applySteeringQueue() {
        let prompt = (steeringDraft?.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        dismissSteeringDraft()
        guard !prompt.isEmpty else { return }
        queuedPrompts.append(prompt)
        GliderLogger.shared.info("Steer", "Queued follow-up prompt (count=\(queuedPrompts.count)): \"\(prompt)\"")
        flashReflexBadge("Queued (\(queuedPrompts.count))")
    }

    func applySteeringSteer() {
        let prompt = (steeringDraft?.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        dismissSteeringDraft()
        guard !prompt.isEmpty else { return }
        GliderLogger.shared.info("Steer", "Injecting live steering guidance: \"\(prompt)\"")
        let client = reasoningClient
        Task {
            await client.injectSteeringGuidance(prompt)
        }
        flashReflexBadge("Steered")
    }

    func applySteeringPivot() {
        let prompt = (steeringDraft?.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        dismissSteeringDraft()
        guard !prompt.isEmpty else { return }
        GliderLogger.shared.info("Steer", "Pivoting active run immediately to: \"\(prompt)\"")
        utteranceGeneration &+= 1
        spokenFeedback.stopImmediately()
        cancelSplashWork()
        sendToSplash(prompt: prompt, fromVoice: lastInputWasVoice)
    }

    // MARK: - Push-to-Interrupt & Live SpeechAnalyzer

    /// Push-to-interrupt shortcut: immediately stops current speech, cancels any in-flight
    /// model turn, bypasses speaker echo cooldown, and starts listening for the next command.
    func pushToInterrupt() {
        GliderLogger.shared.info("Interrupt", "Push-to-interrupt triggered.")
        unpin()
        utteranceGeneration &+= 1
        resumeVoiceTask?.cancel()
        pauseHandoffTask?.cancel()
        statusResetTask?.cancel()
        demoController.cancel()
        isPushToTalkActive = false
        isSteeringPTTActive = false
        steeringDraft = nil

        spokenFeedback.stopImmediately()
        // Explicit user interrupt overrides the 700ms speaker reverb gate immediately.
        gatedUntil = .now
        cancelSplashWork()
        stopListening(handoffRemainder: false)

        showPill()
        voiceSessionActive = continuousListeningAllowed
        startListening()
    }

    func bargeInOrToggleMicrophone() {
        resumeVoiceTask?.cancel()

        if canBargeIn {
            pushToInterrupt()
            return
        }

        toggleMicrophone()
    }

    func toggleMicrophone() {
        spokenFeedback.stopImmediately()
        resumeVoiceTask?.cancel()
        if isListening || voiceSessionActive {
            voiceSessionActive = false
            isPushToTalkActive = false
            stopListening(handoffRemainder: isListening && !lastEvaluatedTranscript.isEmpty)
        } else {
            gatedUntil = .now
            voiceSessionActive = continuousListeningAllowed
            startListening()
        }
    }

    func stopVoiceSession() {
        utteranceGeneration &+= 1
        voiceSessionActive = false
        isPushToTalkActive = false
        isSteeringPTTActive = false
        resumeVoiceTask?.cancel()
        spokenFeedback.stopImmediately()
        stopListening(handoffRemainder: false)
    }

    func startListening(pushToTalk: Bool = false) {
        if gateClosed {
            if continuousListeningAllowed && voiceSessionActive { scheduleVoiceLoopResume(after: 0.72) }
            return
        }
        if disableVoiceBargeInOnSpeakers { GliderLogger.shared.info("AudioGate", "Opening fresh speech stream") }
        spokenFeedback.stopImmediately()
        resumeVoiceTask?.cancel()
        demoController.cancel()
        statusResetTask?.cancel()
        pauseHandoffTask?.cancel()
        isBargeInWatching = false
        isPushToTalkActive = pushToTalk
        lastEvaluatedTranscript = ""
        lastReflexBadge = nil
        liveAudioLevel = 0
        liveWaveBars = [0.12, 0.12, 0.12, 0.12]

        if !isPillVisible {
            showPill()
        }

        speechTask?.cancel()
        speechStatus = .requestingPermissions
        if activeDryRunPlan == nil {
            assistantState = .listening(transcript: "", audioLevel: 0)
        }

        startSpeechStream(bargeInMode: false)
    }

    private func startBargeInWatch() {
        guard continuousListeningAllowed && voiceSessionActive else { return }
        if gateClosed {
            return
        }
        guard !isBargeInWatching else { return }
        pauseHandoffTask?.cancel()
        speechTask?.cancel()
        isBargeInWatching = true
        lastEvaluatedTranscript = ""
        liveAudioLevel = 0
        liveWaveBars = [0.12, 0.12, 0.12, 0.12]
        startSpeechStream(bargeInMode: true)
    }

    private func stopBargeInWatch() {
        guard isBargeInWatching else { return }
        isBargeInWatching = false
        stopListening(handoffRemainder: false)
    }

    private func startSpeechStream(bargeInMode: Bool) {
        let pipeline = speechPipeline
        let router = reflexRouter

        let epoch = UUID()
        speechEpoch = epoch
        let pendingStop = stopTask
        speechTask = Task { [weak self] in
            await pendingStop?.value
            guard !Task.isCancelled, self?.speechEpoch == epoch, self?.gateClosed == false else { return }
            if !bargeInMode {
                await router.resetSession()
            }
            guard !Task.isCancelled, self?.speechEpoch == epoch, self?.gateClosed == false else { return }

            do {
                let coordinator = self
                let stream = try await pipeline.startStreaming { [weak coordinator] status in
                    Task { @MainActor [weak coordinator] in
                        guard let coordinator, coordinator.speechEpoch == epoch, !coordinator.gateClosed else { return }
                        coordinator.speechStatus = status
                        guard !coordinator.isBargeInWatching else { return }
                        if status == .preparingAssets, coordinator.activeDryRunPlan == nil {
                            coordinator.assistantState = .listening(transcript: "Preparing speech…", audioLevel: 0)
                        } else if status == .streaming {
                            if case .listening(let text, _) = coordinator.assistantState, text == "Preparing speech…" {
                                coordinator.assistantState = .listening(transcript: "", audioLevel: 0)
                            }
                        }
                    }
                }

                for await event in stream {
                    guard !Task.isCancelled, self?.speechEpoch == epoch, self?.gateClosed == false else {
                        if !event.text.isEmpty { GliderLogger.shared.info("AudioGate", "Dropped stale or gated transcript final=\(event.isFinal)") }
                        break
                    }
                    self?.handleTranscriptEvent(event)
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if self.isBargeInWatching {
                            self.isBargeInWatching = false
                            return
                        }
                        self.voiceSessionActive = false
                        self.speechStatus = .unavailable(reason: error.localizedDescription)
                        self.showTransientBanner(error.localizedDescription, isWarning: true, duration: 3.0)
                    }
                }
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.speechEpoch == epoch && self.speechTask?.isCancelled == false {
                    self.speechStatus = .idle
                    self.isBargeInWatching = false
                    self.liveAudioLevel = 0
                    self.liveWaveBars = [0.12, 0.12, 0.12, 0.12]
                    if case .listening = self.assistantState {
                        self.assistantState = .idle
                    }
                }
            }
        }
    }

    func stopListening(handoffRemainder: Bool) {
        speechEpoch = UUID()
        let pendingTranscript = lastEvaluatedTranscript
        let generation = utteranceGeneration
        speechTask?.cancel()
        speechTask = nil
        pauseHandoffTask?.cancel()
        pauseHandoffTask = nil
        isBargeInWatching = false
        lastEvaluatedTranscript = ""
        speechStatus = .idle
        liveAudioLevel = 0
        liveWaveBars = [0.12, 0.12, 0.12, 0.12]

        let pipeline = speechPipeline
        let previous = stopTask
        stopTask = Task {
            await previous?.value
            await pipeline.stopStreaming()
        }

        if handoffRemainder, !pendingTranscript.isEmpty {
            lastInputWasVoice = true
            finalizeUtteranceAndHandoff(transcript: pendingTranscript, generation: generation)
        } else {
            let router = reflexRouter
            Task.detached(priority: .userInitiated) {
                await router.resetSession()
            }
            if case .listening = assistantState {
                assistantState = .idle
            }
        }
    }

    // MARK: - Self-Echo Transcript Filter (AEC Companion Guard)

    private func isLikelySelfEcho(_ incoming: String) -> Bool {
        let inEchoWindow = spokenFeedback.isSpeaking
            || (spokenFeedback.lastSpokenFinishedAt.map { Date().timeIntervalSince($0) < 1.35 } ?? false)
        guard inEchoWindow else { return false }

        let spoken = normalizeCommandPhrase(spokenFeedback.lastSpokenText)
        let candidate = normalizeCommandPhrase(incoming)
        guard !candidate.isEmpty, !spoken.isEmpty else { return false }

        if Self.bargeInStopPhrases.contains(candidate) && !spoken.contains(candidate) {
            return false
        }

        if spoken.contains(candidate) || candidate.contains(spoken) {
            return true
        }

        let spokenWords = Set(spoken.split(separator: " ").map(String.init))
        let candidateWords = candidate.split(separator: " ").map(String.init)
        guard !candidateWords.isEmpty else { return true }

        if spokenFeedback.isSpeaking && candidateWords.count == 1 {
            return true
        }

        let overlapCount = candidateWords.filter { spokenWords.contains($0) }.count
        let overlapRatio = Double(overlapCount) / Double(candidateWords.count)
        return overlapRatio >= 0.45
    }

    private func handleTranscriptEvent(_ event: SpeechTranscriptEvent) {
        guard !gateClosed else {
            GliderLogger.shared.info("AudioGate", "Dropped partial/final during playback or cooldown")
            return
        }
        let level = event.audioLevel
        liveAudioLevel = level
        liveWaveBars = [
            liveWaveBars[1],
            liveWaveBars[2],
            liveWaveBars[3],
            max(0.10, level)
        ]

        let cleaned = event.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if isSteeringPTTActive {
            if !cleaned.isEmpty {
                lastEvaluatedTranscript = cleaned
                steeringDraft = SteeringDraft(prompt: cleaned, isCapturingVoice: true)
            }
            return
        }

        if !cleaned.isEmpty && isLikelySelfEcho(cleaned) {
            return
        }

        if isBargeInWatching {
            guard !cleaned.isEmpty else { return }
            let normalized = normalizeCommandPhrase(cleaned)
            if Self.bargeInStopPhrases.contains(normalized)
                || Self.bargeInStopPhrases.contains(where: { normalized.hasPrefix("\($0) ") || normalized.hasSuffix(" \($0)") }) {
                GliderLogger.shared.info("BargeIn", "Voice barge-in stop triggered: \"\(cleaned)\"")
                utteranceGeneration &+= 1
                spokenFeedback.stopImmediately()
                cancelSplashWork()
                stopListening(handoffRemainder: false)
                showTransientBanner("Stopped", isWarning: true, duration: 1.0)
                if voiceSessionActive {
                    scheduleVoiceLoopResume(after: 0.75)
                }
                return
            }

            let wordCount = cleaned.split(whereSeparator: \.isWhitespace).count
            if wordCount >= 2 && cleaned.count >= 8 {
                if isCriticalInFlightUIAction {
                    GliderLogger.shared.info("BargeIn", "Ignoring voice barge-in redirect during in-flight \(activeToolName ?? "ui_interact"): \"\(cleaned)\"")
                    return
                }
                GliderLogger.shared.info("BargeIn", "Voice barge-in redirect triggered: \"\(cleaned)\"")
                utteranceGeneration &+= 1
                spokenFeedback.stopImmediately()
                cancelSplashWork()
                isBargeInWatching = false
                assistantState = .listening(transcript: cleaned, audioLevel: 0)
                lastEvaluatedTranscript = cleaned
                scheduleNaturalPauseHandoff(for: cleaned)
            }
            return
        }

        if activeDryRunPlan != nil {
            if !cleaned.isEmpty {
                let lower = normalizeCommandPhrase(cleaned)
                let confirmWords = ["confirm", "yes", "go ahead", "do it", "approve", "send it", "proceed"]
                let cancelWords = ["cancel", "no", "never mind", "nevermind", "dont", "don't", "stop", "abort"]
                if confirmWords.contains(where: { lower == $0 || lower.hasSuffix(" \($0)") }) {
                    stopListening(handoffRemainder: false)
                    confirmPendingAction()
                    return
                }
                if cancelWords.contains(where: { lower == $0 || lower.hasSuffix(" \($0)") }) {
                    stopListening(handoffRemainder: false)
                    cancelPendingAction()
                    return
                }
            }
            return
        }

        if pinnedAnswer != nil {
            guard !normalizeCommandPhrase(cleaned).isEmpty else { return }
            unpin()
        }
        if case .listening(let existing, _) = assistantState {
            if existing != cleaned {
                assistantState = .listening(transcript: cleaned, audioLevel: 0)
            }
        } else {
            assistantState = .listening(transcript: cleaned, audioLevel: 0)
        }

        guard !cleaned.isEmpty else { return }
        let transcriptChanged = cleaned != lastEvaluatedTranscript
        guard transcriptChanged || event.isFinal else { return }

        lastEvaluatedTranscript = cleaned
        if isPushToTalkActive {
            // Hold-to-talk sends immediately on ⌘ release with zero silence-timeout wait.
            return
        }
        fireMidSentenceReflexes(for: cleaned, includeTrailingClause: false)
        scheduleNaturalPauseHandoff(for: cleaned)
    }

    private func scheduleNaturalPauseHandoff(for cleaned: String) {
        let pauseSeconds = naturalPauseDuration(for: cleaned)
        pauseHandoffTask?.cancel()
        pauseHandoffTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(pauseSeconds * 1000)))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isListening, self.lastEvaluatedTranscript == cleaned else { return }
                self.stopListening(handoffRemainder: true)
            }
        }
    }

    private func naturalPauseDuration(for transcript: String) -> Double {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(".") || trimmed.hasSuffix("?") || trimmed.hasSuffix("!") {
            return 1.85
        }
        let words = trimmed
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init)
        guard let lastWord = words.last else { return 2.4 }

        if Self.incompleteTrailingWords.contains(lastWord) || words.count <= 2 {
            return 3.4
        }
        return 2.2
    }

    private func normalizeCommandPhrase(_ raw: String) -> String {
        raw.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted)
            .joined()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isMemoryResetCommand(_ text: String) -> Bool {
        let normalized = normalizeCommandPhrase(text)
        return Self.memoryResetPhrases.contains(normalized)
    }

    private func executeCanvasReflex(_ action: ReflexAction) {
        switch action.commandKind {
        case .canvasClear:
            clearOverlay(recordUndo: true)
        case let .canvasZoomIn(factor):
            zoomCanvasIn(factor: CGFloat(factor))
        case let .canvasZoomOut(factor):
            zoomCanvasOut(factor: CGFloat(factor))
        case .canvasResetZoom:
            resetCanvasZoom()
        case .canvasCenter:
            centerCanvas()
        case .canvasUndo:
            _ = undoLastCanvasChange()
        case .canvasDimRest:
            dimNonFocusedParts()
        case .canvasUndim:
            undimAllParts()
        case let .canvasFocusPart(partName):
            _ = focusCanvasPart(matching: partName, zoomScale: nil, dimRest: true)
        case let .canvasRemovePart(partName):
            _ = removeCanvasPart(matching: partName)
        default:
            break
        }
    }

    private nonisolated static func reflexChangesForegroundApp(_ action: ReflexAction) -> Bool {
        switch action.commandKind {
        case .launchApp, .closeApp, .openURL:
            return true
        default:
            return false
        }
    }

    private func fireMidSentenceReflexes(for transcript: String, includeTrailingClause: Bool) {
        let router = reflexRouter
        let client = reasoningClient
        let partNames = visibleCanvasPartNames
        let hasCanvas = hasCanvasContent
        Task.detached(priority: .userInitiated) { [weak self] in
            let evaluation = await router.evaluate(
                in: transcript,
                includeTrailingClause: includeTrailingClause,
                visiblePartNames: partNames,
                hasCanvasContent: hasCanvas
            )
            for action in evaluation.matchedActions {
                if Task.isCancelled { break }
                if action.isCanvasCommand {
                    await MainActor.run { [weak self] in
                        self?.executeCanvasReflex(action)
                        self?.flashReflexBadge(action.title)
                    }
                } else {
                    do {
                        try await router.execute(action)
                        if Self.reflexChangesForegroundApp(action) {
                            await client.notifyExternalAppSwitch(reason: "reflex: \(action.title)")
                        }
                        await MainActor.run { [weak self] in
                            self?.flashReflexBadge(action.title)
                        }
                    } catch {
                        GliderLogger.shared.error("Reflex", "Mid-sentence action '\(action.title)' failed: \(error.localizedDescription)")
                        await MainActor.run { [weak self] in
                            self?.showTransientBanner(error.localizedDescription, isWarning: true, duration: 3.0)
                        }
                    }
                }
            }
        }
    }

    private func finalizeUtteranceAndHandoff(transcript: String, generation: UInt64) {
        let cleanedNormalized = normalizeCommandPhrase(transcript)
        if cleanedNormalized.isEmpty || isLikelySelfEcho(transcript) {
            if voiceSessionActive {
                scheduleVoiceLoopResume(after: 0.45)
            } else if case .listening = assistantState {
                assistantState = .idle
            }
            return
        }

        if isMemoryResetCommand(transcript) {
            clearConversationMemory()
            if shouldSpeak(fromVoice: true) {
                speakWithOptionalBargeIn("Starting fresh.") { [weak self] in
                    guard let self, self.voiceSessionActive else { return }
                    self.scheduleVoiceLoopResume(after: 0.55)
                }
            } else if voiceSessionActive {
                scheduleVoiceLoopResume(after: 0.7)
            }
            return
        }

        let router = reflexRouter
        let client = reasoningClient
        let partNames = visibleCanvasPartNames
        let hasCanvas = hasCanvasContent
        Task.detached(priority: .userInitiated) { [weak self] in
            let evaluation = await router.evaluate(
                in: transcript,
                includeTrailingClause: true,
                visiblePartNames: partNames,
                hasCanvasContent: hasCanvas
            )
            await router.resetSession()

            var executedCanvasReflex = false
            var succeededActions: [ReflexAction] = []
            var failedMessages: [String] = []
            for action in evaluation.matchedActions {
                if Task.isCancelled { break }
                if action.isCanvasCommand {
                    executedCanvasReflex = true
                    succeededActions.append(action)
                    await MainActor.run { [weak self] in
                        self?.executeCanvasReflex(action)
                        self?.flashReflexBadge(action.title)
                    }
                } else {
                    do {
                        try await router.execute(action)
                        succeededActions.append(action)
                        if Self.reflexChangesForegroundApp(action) {
                            await client.notifyExternalAppSwitch(reason: "reflex: \(action.title)")
                        }
                        await MainActor.run { [weak self] in
                            self?.flashReflexBadge(action.title)
                        }
                    } catch {
                        GliderLogger.shared.error("Reflex", "Action '\(action.title)' failed: \(error.localizedDescription)")
                        failedMessages.append(error.localizedDescription)
                    }
                }
            }

            let remainder = evaluation.unhandledRemainder.trimmingCharacters(in: .whitespacesAndNewlines)
            await MainActor.run { [weak self] in
                guard let self, self.utteranceGeneration == generation else { return }
                if !remainder.isEmpty {
                    if !executedCanvasReflex {
                        self.maybeAutoClearCanvasForUnrelatedTask(remainder)
                    }
                    self.sendToSplash(prompt: remainder, fromVoice: true)
                } else if !failedMessages.isEmpty {
                    self.showTransientBanner(failedMessages.joined(separator: " · "), isWarning: true, duration: 3.5)
                    if self.voiceSessionActive {
                        self.scheduleVoiceLoopResume(after: 1.5)
                    }
                } else if !succeededActions.isEmpty {
                    let summary = succeededActions.map(\.title).joined(separator: " · ")
                    self.setState(.fastAction(title: summary, detail: "Instant"))
                    if self.voiceSessionActive {
                        self.scheduleVoiceLoopResume(after: 1.0)
                    } else {
                        self.scheduleReturnToIdle(after: 1.5)
                    }
                } else if self.voiceSessionActive {
                    self.scheduleVoiceLoopResume(after: 0.35)
                } else if case .listening = self.assistantState {
                    self.assistantState = .idle
                }
            }
        }
    }

    private func speakWithOptionalBargeIn(_ text: String, onFinished: @escaping @MainActor () -> Void) {
        if !disableVoiceBargeInOnSpeakers && continuousListeningAllowed && voiceSessionActive {
            startBargeInWatch()
        }

        spokenFeedback.speak(text) { [weak self] in
            guard let self else { return }
            self.stopBargeInWatch()
            onFinished()
        }
    }

    private func scheduleVoiceLoopResume(after delaySeconds: Double = 0.55) {
        resumeVoiceTask?.cancel()
        guard continuousListeningAllowed && voiceSessionActive else { return }
        resumeVoiceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delaySeconds * 1000)))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.voiceSessionActive,
                      !self.isListening,
                      !self.isSplashBusy,
                      !self.spokenFeedback.isSpeaking else { return }
                self.startListening()
            }
        }
    }

    private func flashReflexBadge(_ title: String) {
        reflexBadgeTask?.cancel()
        lastReflexBadge = title
        reflexBadgeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            self?.lastReflexBadge = nil
        }
    }

    // MARK: - Text Input Bar Submission

    func submitTextInput() {
        let query = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        inputText = ""
        utteranceGeneration &+= 1
        let generation = utteranceGeneration
        lastInputWasVoice = false
        voiceSessionActive = false
        activeDryRunPlan = nil
        stopListening(handoffRemainder: false)
        spokenFeedback.stopImmediately()

        unpin()
        cancelSplashWork()
        if isMemoryResetCommand(query) {
            clearConversationMemory()
            return
        }

        let router = reflexRouter
        let client = reasoningClient
        let partNames = visibleCanvasPartNames
        let hasCanvas = hasCanvasContent
        Task.detached(priority: .userInitiated) { [weak self] in
            await router.resetSession()
            let evaluation = await router.evaluate(
                in: query,
                includeTrailingClause: true,
                visiblePartNames: partNames,
                hasCanvasContent: hasCanvas
            )
            await router.resetSession()

            var executedCanvasReflex = false
            var succeededActions: [ReflexAction] = []
            var failedMessages: [String] = []
            for action in evaluation.matchedActions {
                if action.isCanvasCommand {
                    executedCanvasReflex = true
                    succeededActions.append(action)
                    await MainActor.run { [weak self] in
                        self?.executeCanvasReflex(action)
                    }
                } else {
                    do {
                        try await router.execute(action)
                        succeededActions.append(action)
                        if Self.reflexChangesForegroundApp(action) {
                            await client.notifyExternalAppSwitch(reason: "reflex: \(action.title)")
                        }
                    } catch {
                        GliderLogger.shared.error("Reflex", "Text reflex '\(action.title)' failed: \(error.localizedDescription)")
                        failedMessages.append(error.localizedDescription)
                    }
                }
            }

            let remainder = evaluation.unhandledRemainder.trimmingCharacters(in: .whitespacesAndNewlines)
            await MainActor.run { [weak self] in
                guard let self, self.utteranceGeneration == generation else { return }
                if !remainder.isEmpty {
                    if let firstReflex = succeededActions.first {
                        self.flashReflexBadge(firstReflex.title)
                    }
                    if !executedCanvasReflex {
                        self.maybeAutoClearCanvasForUnrelatedTask(remainder)
                    }
                    self.sendToSplash(prompt: remainder, fromVoice: false)
                } else if !failedMessages.isEmpty {
                    self.showTransientBanner(failedMessages.joined(separator: " · "), isWarning: true, duration: 3.5)
                } else if !succeededActions.isEmpty {
                    let summary = succeededActions.map(\.title).joined(separator: " · ")
                    self.setState(.fastAction(title: summary, detail: "Instant"))
                    self.scheduleReturnToIdle(after: 1.5)
                }
            }
        }
    }

    // MARK: - Model Execution (Low-Locked)

    func sendToSplash(prompt: String, fromVoice: Bool = false) {
        allowOverlayClear = normalizeCommandPhrase(prompt).range(of: #"\b(clear|erase|wipe|start over|remove everything|delete everything)\b"#, options: .regularExpression) != nil
        didAnnotateInCurrentTurn = false
        cancelSplashWork()
        statusResetTask?.cancel()
        resumeVoiceTask?.cancel()
        activeDryRunPlan = nil
        lastInputWasVoice = fromVoice

        if !isPillVisible {
            showPill()
        }

        let client = reasoningClient
        unpin()
        assistantState = .thinking(summary: "Thinking…", effort: .low)

        if voiceSessionActive {
            startBargeInWatch()
        }

        turnID = UUID()
        let turn = turnID
        splashTask = Task.detached(priority: .userInitiated) { [weak self] in
            let initialEffort = await client.classifyEffort(for: prompt)
            await MainActor.run { [weak self] in
                guard let self, self.turnID == turn, self.splashTask != nil else { return }
                self.assistantState = .thinking(summary: "Thinking…", effort: initialEffort)
            }

            do {
                let coordinator = self
                let response = try await client.run(prompt: prompt) { [weak coordinator] progress in
                    Task { @MainActor [weak coordinator] in
                        guard let coordinator, coordinator.turnID == turn, coordinator.splashTask != nil else { return }
                        switch progress {
                        case let .thinking(summary, effort):
                            coordinator.activeToolName = nil
                            coordinator.assistantState = .thinking(summary: summary, effort: effort)
                        case let .runningTool(name, detail, effort):
                            coordinator.activeToolName = name
                            coordinator.assistantState = .thinking(summary: detail, effort: effort)
                        case let .escalating(effort):
                            coordinator.activeToolName = nil
                            coordinator.assistantState = .thinking(summary: "Working…", effort: effort)
                        }
                    }
                }

                await MainActor.run { [weak self] in
                    guard let self, self.turnID == turn else { return }
                    self.splashTask = nil
                    self.activeToolName = nil
                    self.refreshConversationTurnCount()
                    self.handleSplashResponse(response)
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    if self?.turnID == turn { self?.splashTask = nil }
                }
            } catch let err as SplashClientError {
                if case .cancelled = err {
                    await MainActor.run { [weak self] in if self?.turnID == turn { self?.splashTask = nil } }
                    return
                }
                await MainActor.run { [weak self] in
                    guard let self, self.turnID == turn else { return }
                    self.splashTask = nil
                    self.stopBargeInWatch()
                    if case let .offline(reason) = err {
                        self.splashStatus = .offline(reason: reason)
                    } else if case .noModelLoaded = err {
                        self.splashStatus = .offline(reason: "No model loaded")
                    }
                    self.showTransientBanner(err.localizedDescription, isWarning: true, duration: 4.0)
                    if self.voiceSessionActive {
                        self.scheduleVoiceLoopResume(after: 2.0)
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.turnID == turn else { return }
                    self.splashTask = nil
                    self.stopBargeInWatch()
                    self.showTransientBanner(error.localizedDescription, isWarning: true, duration: 4.0)
                    if self.voiceSessionActive {
                        self.scheduleVoiceLoopResume(after: 2.0)
                    }
                }
            }
        }
    }

    private func shouldSpeak(fromVoice: Bool) -> Bool {
        switch speechOutputMode {
        case .auto: return fromVoice
        case .voiceOnly: return true
        case .textOnly: return false
        }
    }

    private func handleSplashResponse(_ response: ReasoningResponse) {
        lastResponseIsStructured = response.isStructuredToolResult
        let speakNow = shouldSpeak(fromVoice: lastInputWasVoice)

        if let plan = response.dryRunPlan {
            activeDryRunPlan = plan
            assistantState = .confirmation(
                ConfirmationRequest(
                    title: plan.title,
                    detail: plan.summary,
                    previewSteps: plan.steps,
                    confirmLabel: "Confirm",
                    cancelLabel: "Cancel",
                    dryRunPlan: plan
                )
            )
            if speakNow {
                speakWithOptionalBargeIn("Ready to \(plan.title). Say confirm or cancel.") { [weak self] in
                    guard let self, self.voiceSessionActive, self.activeDryRunPlan != nil else { return }
                    self.scheduleVoiceLoopResume(after: 0.55)
                }
            } else {
                stopBargeInWatch()
                if voiceSessionActive {
                    scheduleVoiceLoopResume(after: 0.4)
                }
            }
            return
        }

        let headline = GliderAnswer.clean(response.summary)
        let body = GliderAnswer.clean(response.detail ?? "")
        let answer = body.isEmpty ? headline : body
        finalResponse = answer.isEmpty ? "No final answer returned. Please try again." : answer
        let state = AssistantState.response(
            summary: headline.isEmpty ? String(finalResponse.prefix(95)) : headline,
            detail: body.isEmpty ? nil : body,
            effort: response.effortUsed
        )
        assistantState = state
        if speechOutputMode == .textOnly {
            pinnedAnswer = state
            GliderLogger.shared.info("TextOnly", "answerChars=\(finalResponse.count) cardVisible=\(shouldShowResponseCard)")
        }

        if speakNow {
            let spokenText = finalResponse
            speakWithOptionalBargeIn(spokenText) { [weak self] in
                guard let self else { return }
                if !self.queuedPrompts.isEmpty {
                    let nextPrompt = self.queuedPrompts.removeFirst()
                    self.sendToSplash(prompt: nextPrompt, fromVoice: self.lastInputWasVoice)
                    return
                }
                if self.continuousListeningAllowed && self.voiceSessionActive {
                    self.scheduleVoiceLoopResume(after: 0.65)
                }
            }
        } else {
            stopBargeInWatch()
            if !queuedPrompts.isEmpty {
                let nextPrompt = queuedPrompts.removeFirst()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard let self, !self.isSplashBusy else { return }
                    self.sendToSplash(prompt: nextPrompt, fromVoice: self.lastInputWasVoice)
                }
            } else if continuousListeningAllowed && voiceSessionActive {
                scheduleVoiceLoopResume(after: 0.5)
            }
        }
    }

    private func cancelSplashWork() {
        turnID = UUID()
        let hadWork = splashTask != nil
        splashTask?.cancel()
        splashTask = nil
        activeToolName = nil
        activeDryRunPlan = nil
        guard hadWork else { return }
        let client = reasoningClient
        Task.detached(priority: .userInitiated) {
            await client.cancelInFlight()
        }
    }

    // MARK: - Kill Switch

    func triggerKillSwitch(source: String = "Double-Esc") {
        unpin()
        utteranceGeneration &+= 1
        voiceSessionActive = false
        isPushToTalkActive = false
        isSteeringPTTActive = false
        pttReleaseTask?.cancel()
        pttReleaseTask = nil
        steeringDraft = nil
        queuedPrompts.removeAll()
        isAgentCursorSuppressed = false
        resumeVoiceTask?.cancel()
        demoController.cancel()
        statusResetTask?.cancel()
        reflexBadgeTask?.cancel()
        spokenFeedback.stopImmediately()
        lastReflexBadge = nil

        let wasBusy = isListening || isBargeInWatching || isSplashBusy || assistantState.isActiveWork || !highlights.isEmpty || !freeformDrawings.isEmpty || virtualCursor.isVisible
        stopListening(handoffRemainder: false)
        cancelSplashWork()
        clearOverlay()
        _ = onThreeDCommand?(.clear)
        lastKillSwitchTriggeredAt = .now

        if wasBusy {
            showPill()
            showTransientBanner("Stopped", isWarning: true, duration: 1.0)
        } else if isPillVisible {
            hidePill()
        }
    }

    // MARK: - Confirmation Actions

    func confirmPendingAction() {
        spokenFeedback.stopImmediately()
        resumeVoiceTask?.cancel()
        demoController.cancel()

        guard let plan = activeDryRunPlan else {
            showTransientBanner("Approved", isWarning: false, duration: 1.4)
            return
        }

        activeDryRunPlan = nil
        let client = reasoningClient
        assistantState = .thinking(summary: "Applying plan…", effort: .low)

        turnID = UUID()
        let turn = turnID
        splashTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let coordinator = self
                let result = try await client.executeApprovedPlan(plan) { [weak coordinator] progress in
                    Task { @MainActor [weak coordinator] in
                        if coordinator?.turnID == turn, coordinator?.splashTask != nil, case let .runningTool(_, detail, effort) = progress {
                            coordinator?.assistantState = .thinking(summary: detail, effort: effort)
                        }
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self, self.turnID == turn else { return }
                    self.splashTask = nil
                    self.refreshConversationTurnCount()
                    self.handleSplashResponse(result)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.turnID == turn else { return }
                    self.splashTask = nil
                    self.showTransientBanner(error.localizedDescription, isWarning: true, duration: 3.5)
                    if self.voiceSessionActive {
                        self.scheduleVoiceLoopResume(after: 1.8)
                    }
                }
            }
        }
    }

    func cancelPendingAction() {
        spokenFeedback.stopImmediately()
        resumeVoiceTask?.cancel()
        demoController.cancel()
        activeDryRunPlan = nil
        assistantState = .idle
        if voiceSessionActive {
            scheduleVoiceLoopResume(after: 0.45)
        }
    }

    // MARK: - Interactive Teaching Canvas Camera, Undo & Named-Part Operations

    private func pushCanvasUndoSnapshot() {
        let snapshot = CanvasSnapshot(
            drawings: freeformDrawings,
            highlights: highlights,
            camera: canvasCamera
        )
        canvasUndoStack.append(snapshot)
        if canvasUndoStack.count > 20 {
            canvasUndoStack.removeFirst(canvasUndoStack.count - 20)
        }
    }

    func zoomCanvasIn(factor: CGFloat = 1.35) {
        guard hasCanvasContent else { return }
        pushCanvasUndoSnapshot()
        canvasCamera.scale = min(4.0, max(0.4, canvasCamera.scale * factor))
    }

    func zoomCanvasOut(factor: CGFloat = 1.35) {
        guard hasCanvasContent else { return }
        pushCanvasUndoSnapshot()
        canvasCamera.scale = min(4.0, max(0.4, canvasCamera.scale / max(1.05, factor)))
    }

    func resetCanvasZoom() {
        guard hasCanvasContent || canvasCamera != .identity else { return }
        pushCanvasUndoSnapshot()
        canvasCamera = .identity
    }

    func centerCanvas() {
        guard let union = combinedCanvasBounds() else { return }
        pushCanvasUndoSnapshot()
        let screenSize = activeCanvasSize()
        canvasCamera.offset = CGSize(
            width: screenSize.width / 2 - union.midX,
            height: screenSize.height / 2 - union.midY
        )
    }

    func dimNonFocusedParts() {
        guard !freeformDrawings.isEmpty else { return }
        pushCanvasUndoSnapshot()
        if canvasCamera.focusedPartID == nil {
            canvasCamera.focusedPartID = freeformDrawings.last?.parts.last?.id
        }
        canvasCamera.dimNonFocusedParts = true
    }

    func undimAllParts() {
        guard canvasCamera.dimNonFocusedParts || canvasCamera.focusedPartID != nil else { return }
        pushCanvasUndoSnapshot()
        canvasCamera.dimNonFocusedParts = false
        canvasCamera.focusedPartID = nil
    }

    @discardableResult
    func focusCanvasPart(matching query: String, zoomScale: CGFloat? = nil, dimRest: Bool = true) -> String? {
        guard let (drawingIdx, partIdx) = locatePart(matching: query) else { return nil }
        pushCanvasUndoSnapshot()
        let part = freeformDrawings[drawingIdx].parts[partIdx]
        let partBounds = part.computedBounds
        let screenSize = activeCanvasSize()

        if !partBounds.isEmpty && partBounds != .zero {
            let autoScaleX = (screenSize.width * 0.42) / max(48, partBounds.width)
            let autoScaleY = (screenSize.height * 0.42) / max(48, partBounds.height)
            let computedScale = min(3.4, max(1.5, min(autoScaleX, autoScaleY)))
            canvasCamera.scale = min(4.0, max(1.1, zoomScale ?? computedScale))
            canvasCamera.offset = CGSize(
                width: screenSize.width / 2 - partBounds.midX,
                height: screenSize.height / 2 - partBounds.midY
            )
        } else if let zoomScale {
            canvasCamera.scale = min(4.0, max(1.1, zoomScale))
        }

        canvasCamera.focusedPartID = part.id
        canvasCamera.dimNonFocusedParts = dimRest
        return part.name
    }

    @discardableResult
    func undoLastCanvasChange() -> Bool {
        guard let previous = canvasUndoStack.popLast() else { return false }
        freeformDrawings = previous.drawings
        highlights = previous.highlights
        canvasCamera = previous.camera
        notifyOverlayVisibility()
        return true
    }

    func canvasStateSummaryForModel() -> String? {
        guard !freeformDrawings.isEmpty else { return nil }
        var lines: [String] = []
        for drawing in freeformDrawings {
            let title = drawing.title ?? "Diagram"
            let partList = drawing.parts.map { "\"\($0.name)\" (id: \($0.id), scale: \(String(format: "%.2f", $0.scale)))" }.joined(separator: ", ")
            lines.append("- \(title): [\(partList)]")
        }
        let focusedName = canvasCamera.focusedPartID.flatMap { id in
            freeformDrawings.flatMap(\.parts).first(where: { $0.id == id })?.name
        } ?? "none"
        lines.append("- Camera: zoom=\(String(format: "%.2f", canvasCamera.scale))x, focused=\(focusedName), dim_rest=\(canvasCamera.dimNonFocusedParts)")
        return lines.joined(separator: "\n")
    }

    private func activeCanvasSize() -> CGSize {
        let frame = activeScreenFrameProvider?() ?? NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return frame.size
    }

    private func combinedCanvasBounds() -> CGRect? {
        var rect = CGRect.null
        for drawing in freeformDrawings {
            let b = drawing.effectiveBounds
            if !b.isEmpty && b != .zero {
                rect = rect.union(b)
            }
        }
        for hl in highlights {
            rect = rect.union(hl.rect)
        }
        return rect.isNull ? nil : rect
    }

    private func locatePart(matching query: String) -> (Int, Int)? {
        let lower = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return nil }
        let slug = DrawingPart.slug(from: query)

        // 1. Exact ID or name match
        for (dIdx, drawing) in freeformDrawings.enumerated().reversed() {
            for (pIdx, part) in drawing.parts.enumerated() {
                if part.id.lowercased() == lower || part.id.lowercased() == slug || part.name.lowercased() == lower {
                    return (dIdx, pIdx)
                }
            }
        }

        // 2. Direct visible-part matcher (handles articles, plurals, unambiguous tokens)
        if let matched = LiveReflexRouter.matchVisiblePart(target: query, visiblePartNames: visibleCanvasPartNames) {
            for (dIdx, drawing) in freeformDrawings.enumerated().reversed() {
                if let pIdx = drawing.parts.firstIndex(where: { $0.name == matched }) {
                    return (dIdx, pIdx)
                }
            }
        }

        // 3. Substring fallback for model-issued update_canvas queries
        for (dIdx, drawing) in freeformDrawings.enumerated().reversed() {
            for (pIdx, part) in drawing.parts.enumerated() {
                if part.name.lowercased().contains(lower) || lower.contains(part.name.lowercased()) {
                    return (dIdx, pIdx)
                }
            }
        }

        return nil
    }

    @discardableResult
    func removeCanvasPart(matching query: String) -> String? {
        guard let (dIdx, pIdx) = locatePart(matching: query) else { return nil }
        pushCanvasUndoSnapshot()
        let removed = freeformDrawings[dIdx].parts[pIdx]
        freeformDrawings[dIdx].parts.remove(at: pIdx)
        if freeformDrawings[dIdx].parts.isEmpty {
            freeformDrawings.remove(at: dIdx)
        }
        if canvasCamera.focusedPartID == removed.id {
            canvasCamera.focusedPartID = nil
            canvasCamera.dimNonFocusedParts = false
        }
        notifyOverlayVisibility()
        return removed.name
    }

    private func isGeometryVisibleOnActiveCanvas(_ bounds: CGRect) -> Bool {
        guard !bounds.isNull, !bounds.isInfinite,
              bounds.minX.isFinite, bounds.minY.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              (bounds.width > 1 || bounds.height > 1) else {
            return false
        }
        let screenRect = CGRect(origin: .zero, size: activeCanvasSize()).insetBy(dx: -80, dy: -80)
        return screenRect.intersects(bounds)
    }

    private func visiblePartsDescription() -> String {
        let names = visibleCanvasPartNames
        return names.isEmpty ? "none (canvas is empty)" : names.joined(separator: ", ")
    }

    private func applyCanvasUpdate(_ action: CanvasUpdateAction) -> OverlayCommandResult {
        switch action {
        case let .focusPart(query, zoomScale, dimRest):
            guard let focused = focusCanvasPart(matching: query, zoomScale: zoomScale, dimRest: dimRest) else {
                return .failure("Part '\(query)' not found on canvas. Visible parts: \(visiblePartsDescription()).")
            }
            return .ok("Focused on part '\(focused)'\(dimRest ? " and dimmed the rest" : "").")

        case let .updatePart(query, scale, dx, dy, colorSpec, fillColorSpec, opacity, newName, addedStrokes, addedLabels, replaceStrokes):
            guard let (dIdx, pIdx) = locatePart(matching: query) else {
                return .failure("Part '\(query)' not found on canvas. Visible parts: \(visiblePartsDescription()).")
            }
            let originalPart = freeformDrawings[dIdx].parts[pIdx]
            var part = originalPart
            var mutated = false

            if let scale {
                let clamped = min(3.5, max(0.25, scale))
                if abs(clamped - part.scale) > 0.001 {
                    part.scale = clamped
                    mutated = true
                }
            }
            if let dx, dx.isFinite, abs(dx) > 0.01 {
                part.offset.width += dx
                mutated = true
            }
            if let dy, dy.isFinite, abs(dy) > 0.01 {
                part.offset.height += dy
                mutated = true
            }
            if let opacity {
                let clamped = min(1.0, max(0.08, opacity))
                if abs(clamped - part.opacity) > 0.001 {
                    part.opacity = clamped
                    mutated = true
                }
            }
            if let newName, !newName.isEmpty, newName != part.name {
                part.name = newName
                mutated = true
            }
            let mappedAddedStrokes = mapGlobalStrokesToCanvas(addedStrokes, referenceBounds: freeformDrawings[dIdx].bounds)
            let mappedAddedLabels = mapGlobalLabelsToCanvas(addedLabels, referenceBounds: freeformDrawings[dIdx].bounds)
            if replaceStrokes, !mappedAddedStrokes.isEmpty {
                part.strokes = mappedAddedStrokes
                mutated = true
            } else if !mappedAddedStrokes.isEmpty {
                part.strokes.append(contentsOf: mappedAddedStrokes)
                mutated = true
            }
            if !mappedAddedLabels.isEmpty {
                part.labels.append(contentsOf: mappedAddedLabels)
                mutated = true
            }
            if colorSpec != nil || fillColorSpec != nil {
                var colorChanged = false
                part.strokes = part.strokes.map { s in
                    let nextColor = colorSpec ?? s.colorSpec
                    let nextFill = fillColorSpec ?? s.fillColorSpec
                    if nextColor != s.colorSpec || nextFill != s.fillColorSpec {
                        colorChanged = true
                    }
                    return FreeformStroke(
                        id: s.id,
                        points: s.points,
                        svgPath: s.svgPath,
                        colorSpec: nextColor,
                        lineWidth: s.lineWidth,
                        fillColorSpec: nextFill,
                        closed: s.closed
                    )
                }
                if colorChanged { mutated = true }
            }

            guard mutated else {
                return .failure("No visible changes were applied to part '\(originalPart.name)'. Supply updated strokes, color, fill, scale, dx/dy, opacity, or new_name.")
            }

            let updatedBounds = part.computedBounds
            guard !part.strokes.isEmpty || !part.labels.isEmpty, isGeometryVisibleOnActiveCanvas(updatedBounds) else {
                return .failure("Updated geometry for '\(part.name)' is empty or landed off-screen (\(Int(updatedBounds.minX)), \(Int(updatedBounds.minY)), \(Int(updatedBounds.width))x\(Int(updatedBounds.height))).")
            }

            pushCanvasUndoSnapshot()
            if !mappedAddedStrokes.isEmpty {
                part = schedulePartsAnimation([part]).first ?? part
                traceID = freeformDrawings[dIdx].id
            }
            freeformDrawings[dIdx].parts[pIdx] = part
            notifyOverlayVisibility()
            return .ok("Updated part '\(part.name)' in place (\(part.strokes.count) stroke(s)).")

        case let .addPart(globalPart):
            let mapped = convertGlobalPartToCanvas(globalPart)
            let b = mapped.computedBounds
            guard (!mapped.strokes.isEmpty || !mapped.labels.isEmpty), isGeometryVisibleOnActiveCanvas(b) else {
                return .failure("Added part '\(mapped.name)' has empty or off-screen geometry.")
            }
            pushCanvasUndoSnapshot()
            let scheduled = schedulePartsAnimation([mapped]).first ?? mapped
            if freeformDrawings.isEmpty {
                canvasCamera = .identity
                freeformDrawings.append(FreeformDrawing(title: scheduled.name, bounds: b, parts: [scheduled]))
            } else {
                freeformDrawings[freeformDrawings.count - 1].parts.append(scheduled)
            }
            traceID = freeformDrawings.last?.id
            notifyOverlayVisibility()
            return .ok("Added named part '\(scheduled.name)' to the canvas.")

        case let .removePart(query):
            guard let removedName = removeCanvasPart(matching: query) else {
                return .failure("Part '\(query)' not found on canvas. Visible parts: \(visiblePartsDescription()).")
            }
            return .ok("Removed part '\(removedName)'.")

        case let .zoomIn(factor):
            guard hasCanvasContent else { return .failure("Canvas is empty; nothing to zoom.") }
            zoomCanvasIn(factor: factor)
            return .ok("Zoomed canvas in to \(String(format: "%.2f", canvasCamera.scale))x.")
        case let .zoomOut(factor):
            guard hasCanvasContent else { return .failure("Canvas is empty; nothing to zoom.") }
            zoomCanvasOut(factor: factor)
            return .ok("Zoomed canvas out to \(String(format: "%.2f", canvasCamera.scale))x.")
        case .resetZoom:
            resetCanvasZoom()
            return .ok("Reset canvas zoom to 100%.")
        case .center:
            guard hasCanvasContent else { return .failure("Canvas is empty; nothing to center.") }
            centerCanvas()
            return .ok("Centered canvas.")
        case .dimRest:
            guard !freeformDrawings.isEmpty else { return .failure("Canvas is empty; nothing to dim.") }
            dimNonFocusedParts()
            return .ok("Dimmed non-focused parts.")
        case .undim:
            undimAllParts()
            return .ok("Restored full brightness on all parts.")
        case .undo:
            guard undoLastCanvasChange() else { return .failure("Nothing to undo on canvas.") }
            return .ok("Undid last canvas change.")
        }
    }

    // MARK: - Overlay, Freeform Drawing & Bubbly Virtual Cursor Control

    @discardableResult
    func handleOverlayCommand(_ command: OverlayCommand) -> OverlayCommandResult {
        switch command {
        case let .setCursorSuppressed(suppressed):
            setAgentCursorSuppressed(suppressed)
            return .ok("Updated cursor suppression.")

        case let .glideCursor(globalPoint, mode, label):
            guard !isAgentCursorSuppressed else {
                return .ok("Virtual cursor suppressed while Cua Driver is active.")
            }
            if mode != .pointing { traceID = nil }
            let localPt = globalPointToCanvasConverter?(globalPoint) ?? globalPoint
            cursorIdleTask?.cancel()
            cursorAutoHideTask?.cancel()
            virtualCursor.position = localPt
            virtualCursor.mode = mode
            virtualCursor.label = label
            virtualCursor.isVisible = true
            notifyOverlayVisibility()
            scheduleCursorIdleTransition()
            return .ok("Moved virtual cursor.")

        case let .clickPulse(globalPoint, label):
            guard !isAgentCursorSuppressed else {
                return .ok("Virtual cursor suppressed while Cua Driver is active.")
            }
            traceID = nil
            let localPt = globalPointToCanvasConverter?(globalPoint) ?? globalPoint
            cursorIdleTask?.cancel()
            cursorAutoHideTask?.cancel()
            virtualCursor.position = localPt
            virtualCursor.mode = .clicking
            virtualCursor.label = label
            virtualCursor.isVisible = true
            virtualCursor.clickPulseID = UUID()
            notifyOverlayVisibility()
            scheduleCursorIdleTransition()
            return .ok("Pulsed virtual cursor.")

        case .hideCursor:
            traceID = nil
            cursorIdleTask?.cancel()
            cursorAutoHideTask?.cancel()
            resetDrawingAnimationTimeline()
            virtualCursor.isVisible = false
            notifyOverlayVisibility()
            return .ok("Hid virtual cursor.")

        case let .showAnnotation(globalRect, shape, label, subtitle, style, _):
            let localRect = globalRectToCanvasConverter?(globalRect) ?? globalRect
            guard isGeometryVisibleOnActiveCanvas(localRect) else {
                return .failure("Annotation rect landed off-screen or was invalid.")
            }
            pushCanvasUndoSnapshot()
            let shouldTraceCursor = !isAgentCursorSuppressed
            let item = OverlayHighlight(
                rect: localRect,
                label: label,
                subtitle: subtitle,
                style: style,
                shape: shape,
                animateCursorAlongPath: shouldTraceCursor
            )
            didAnnotateInCurrentTurn = true
            traceID = shouldTraceCursor ? item.id : nil
            overlayAutoClearTask?.cancel()
            highlights.append(item)
            notifyOverlayVisibility()
            return .ok("Drew annotation.")

        case let .showFreeformDrawing(globalDrawing, _):
            isAgentCursorSuppressed = false
            var localDrawing = convertGlobalFreeformToCanvas(globalDrawing)
            let renderedBounds = localDrawing.parts.reduce(CGRect.null) { acc, part in
                let b = part.computedBounds
                return b.isEmpty ? acc : acc.union(b)
            }
            guard !localDrawing.parts.isEmpty, isGeometryVisibleOnActiveCanvas(renderedBounds) else {
                GliderLogger.shared.error("Canvas", "Rejected draw_freeform: empty or off-screen bounds=\(renderedBounds)")
                return .failure("Drawing failed validation: geometry was empty or landed off-screen (\(Int(renderedBounds.minX)), \(Int(renderedBounds.minY)), \(Int(renderedBounds.width))x\(Int(renderedBounds.height))).")
            }
            pushCanvasUndoSnapshot()
            // Guarantee fresh camera/focus/opacity state when starting a new drawing on a blank canvas.
            if freeformDrawings.isEmpty {
                canvasCamera = .identity
            }
            localDrawing.parts = schedulePartsAnimation(localDrawing.parts)
            didAnnotateInCurrentTurn = true
            traceID = localDrawing.id
            freeformDrawings.append(localDrawing)
            notifyOverlayVisibility()
            return .ok("Rendered \(localDrawing.parts.count) named part(s).")

        case let .updateCanvas(action):
            isAgentCursorSuppressed = false
            return applyCanvasUpdate(action)

        case let .threeD(command):
            return onThreeDCommand?(command) ?? .failure("3D overlay unavailable.")

        case .clearAll:
            if allowOverlayClear || didAnnotateInCurrentTurn {
                clearOverlay(recordUndo: true)
                return .ok("Cleared all screen drawings and highlights.")
            }
            return .failure("Overlay clear was blocked because the user did not ask to clear the canvas.")
        }
    }

    private func convertGlobalPartToCanvas(_ part: DrawingPart) -> DrawingPart {
        let b = part.computedBounds
        let localB = globalRectToCanvasConverter?(b) ?? b
        let dx = localB.minX - b.minX
        let dy = localB.minY - b.minY
        let mappedStrokes = mapStrokes(part.strokes, dx: dx, dy: dy)
        let mappedLabels = mapLabels(part.labels, dx: dx, dy: dy)
        return DrawingPart(
            id: part.id,
            name: part.name,
            strokes: mappedStrokes,
            labels: mappedLabels,
            scale: part.scale,
            offset: part.offset,
            opacity: part.opacity
        )
    }

    private func mapGlobalStrokesToCanvas(_ strokes: [FreeformStroke], referenceBounds: CGRect) -> [FreeformStroke] {
        guard !strokes.isEmpty else { return [] }
        let sampleBounds = strokes.first?.computedBounds ?? referenceBounds
        let localSample = globalRectToCanvasConverter?(sampleBounds) ?? sampleBounds
        return mapStrokes(strokes, dx: localSample.minX - sampleBounds.minX, dy: localSample.minY - sampleBounds.minY)
    }

    private func mapGlobalLabelsToCanvas(_ labels: [FreeformTextLabel], referenceBounds: CGRect) -> [FreeformTextLabel] {
        guard !labels.isEmpty else { return [] }
        let pt = labels[0].position
        let localPt = globalPointToCanvasConverter?(pt) ?? pt
        return mapLabels(labels, dx: localPt.x - pt.x, dy: localPt.y - pt.y)
    }

    private func mapStrokes(_ strokes: [FreeformStroke], dx: CGFloat, dy: CGFloat) -> [FreeformStroke] {
        strokes.map { stroke in
            let mappedPoints = stroke.points.map { pt in
                globalPointToCanvasConverter?(pt) ?? CGPoint(x: pt.x + dx, y: pt.y + dy)
            }
            let mappedSVG: String? = stroke.svgPath.map { svg in
                (abs(dx) > 0.1 || abs(dy) > 0.1) ? translateAbsoluteSVG(svg, dx: dx, dy: dy) : svg
            }
            return FreeformStroke(
                id: stroke.id,
                points: mappedPoints,
                svgPath: mappedSVG,
                colorSpec: stroke.colorSpec,
                lineWidth: stroke.lineWidth,
                fillColorSpec: stroke.fillColorSpec,
                closed: stroke.closed
            )
        }
    }

    private func mapLabels(_ labels: [FreeformTextLabel], dx: CGFloat, dy: CGFloat) -> [FreeformTextLabel] {
        labels.map { lbl in
            let localPt = globalPointToCanvasConverter?(lbl.position) ?? CGPoint(x: lbl.position.x + dx, y: lbl.position.y + dy)
            return FreeformTextLabel(
                id: lbl.id,
                text: lbl.text,
                position: localPt,
                colorSpec: lbl.colorSpec,
                fontSize: lbl.fontSize
            )
        }
    }

    private func convertGlobalFreeformToCanvas(_ drawing: FreeformDrawing) -> FreeformDrawing {
        let localBounds = globalRectToCanvasConverter?(drawing.bounds) ?? drawing.bounds
        let dx = localBounds.minX - drawing.bounds.minX
        let dy = localBounds.minY - drawing.bounds.minY

        let mappedParts: [DrawingPart] = drawing.parts.map { part in
            DrawingPart(
                id: part.id,
                name: part.name,
                strokes: mapStrokes(part.strokes, dx: dx, dy: dy),
                labels: mapLabels(part.labels, dx: dx, dy: dy),
                scale: part.scale,
                offset: part.offset,
                opacity: part.opacity
            )
        }

        return FreeformDrawing(
            id: drawing.id,
            title: drawing.title,
            bounds: localBounds,
            parts: mappedParts,
            animateCursorAlongPath: drawing.animateCursorAlongPath
        )
    }

    private func translateAbsoluteSVG(_ d: String, dx: CGFloat, dy: CGFloat) -> String {
        let pattern = #"[A-Za-z]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return d }
        let ns = d as NSString
        let tokens = regex.matches(in: d, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }

        var out: [String] = []
        var idx = 0
        var cmd: Character = "M"

        func num() -> CGFloat? {
            guard idx < tokens.count, let v = Double(tokens[idx]) else { return nil }
            idx += 1
            return CGFloat(v)
        }
        func fmt(_ v: CGFloat) -> String { String(format: "%.1f", v) }

        while idx < tokens.count {
            let tok = tokens[idx]
            if tok.count == 1, let ch = tok.first, ch.isLetter {
                cmd = ch
                out.append(tok)
                idx += 1
                if ch == "Z" || ch == "z" { continue }
            }

            switch cmd {
            case "M", "L", "T":
                if let x = num(), let y = num() {
                    out.append(contentsOf: [fmt(x + dx), fmt(y + dy)])
                } else { idx += 1 }
            case "H":
                if let x = num() { out.append(fmt(x + dx)) } else { idx += 1 }
            case "V":
                if let y = num() { out.append(fmt(y + dy)) } else { idx += 1 }
            case "Q", "S":
                if let x1 = num(), let y1 = num(), let x = num(), let y = num() {
                    out.append(contentsOf: [fmt(x1 + dx), fmt(y1 + dy), fmt(x + dx), fmt(y + dy)])
                } else { idx += 1 }
            case "C":
                if let x1 = num(), let y1 = num(), let x2 = num(), let y2 = num(), let x = num(), let y = num() {
                    out.append(contentsOf: [fmt(x1 + dx), fmt(y1 + dy), fmt(x2 + dx), fmt(y2 + dy), fmt(x + dx), fmt(y + dy)])
                } else { idx += 1 }
            case "A":
                if let rx = num(), let ry = num(), let rot = num(), let la = num(), let sw = num(), let x = num(), let y = num() {
                    out.append(contentsOf: [fmt(rx), fmt(ry), fmt(rot), fmt(la), fmt(sw), fmt(x + dx), fmt(y + dy)])
                } else { idx += 1 }
            default:
                out.append(tokens[idx])
                idx += 1
            }
        }
        return out.joined(separator: " ")
    }

    func setHighlights(_ newHighlights: [OverlayHighlight]) {
        highlights = newHighlights
        notifyOverlayVisibility()
    }

    func clearHighlights() {
        overlayAutoClearTask?.cancel()
        guard !highlights.isEmpty else { return }
        highlights = []
        notifyOverlayVisibility()
        scheduleCursorIdleTransition()
    }

    func clearFreeformDrawings() {
        guard !freeformDrawings.isEmpty else { return }
        pushCanvasUndoSnapshot()
        resetDrawingAnimationTimeline()
        freeformDrawings = []
        canvasCamera = .identity
        notifyOverlayVisibility()
        scheduleCursorIdleTransition()
    }

    func clearOverlay(recordUndo: Bool = false) {
        if recordUndo && hasCanvasContent {
            pushCanvasUndoSnapshot()
        }
        traceID = nil
        overlayAutoClearTask?.cancel()
        cursorIdleTask?.cancel()
        cursorAutoHideTask?.cancel()
        resetDrawingAnimationTimeline()
        highlights = []
        freeformDrawings = []
        canvasCamera = .identity
        virtualCursor.isVisible = false
        notifyOverlayVisibility()
    }

    /// Schedules one or more newly added drawing parts sequentially on the shared cursor timeline so
    /// multi-batch drawings glide seamlessly from the previous batch's endpoint and hide only after
    /// the final batch completes.
    private func schedulePartsAnimation(_ parts: [DrawingPart]) -> [DrawingPart] {
        var cursorTime = max(Date(), drawingAnimationCursorEndTime)
        var scheduled: [DrawingPart] = []
        scheduled.reserveCapacity(parts.count)

        for var part in parts {
            if !part.strokes.isEmpty {
                part.entryPoint = lastDrawingEndPoint
                part.animationStartDate = cursorTime
                if part.entryPoint != nil {
                    cursorTime = cursorTime.addingTimeInterval(DrawingPart.entryGlideDuration)
                }
                for (idx, stroke) in part.strokes.enumerated() {
                    let timing = stroke.estimateTiming()
                    cursorTime = cursorTime.addingTimeInterval(timing.duration)
                    if idx + 1 < part.strokes.count {
                        cursorTime = cursorTime.addingTimeInterval(DrawingPart.strokeLiftPause)
                    }
                    if let endPt = timing.endPoint {
                        lastDrawingEndPoint = endPt
                    }
                }
                scheduled.append(part)
            } else {
                part.animationStartDate = cursorTime
                scheduled.append(part)
            }
        }

        drawingAnimationCursorEndTime = cursorTime
        cursorIdleTask?.cancel()
        cursorAutoHideTask?.cancel()
        drawingExitTask?.cancel()

        isAgentCursorSuppressed = false
        virtualCursor.isVisible = true
        virtualCursor.mode = .drawing
        virtualCursor.label = nil

        let expectedEndTime = cursorTime
        drawingExitTask = Task { [weak self] in
            let waitSeconds = max(0.05, expectedEndTime.timeIntervalSinceNow + 0.18)
            try? await Task.sleep(for: .milliseconds(Int(waitSeconds * 1000)))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, Date() >= self.drawingAnimationCursorEndTime else { return }
                self.traceID = nil
                if let endPt = self.lastDrawingEndPoint {
                    self.virtualCursor.position = endPt
                }
                self.virtualCursor.mode = .idle
                self.virtualCursor.label = nil
                self.lastDrawingEndPoint = nil
                self.scheduleCursorIdleTransition()
            }
        }

        return scheduled
    }

    private func resetDrawingAnimationTimeline() {
        drawingAnimationCursorEndTime = .distantPast
        lastDrawingEndPoint = nil
        drawingExitTask?.cancel()
        drawingExitTask = nil
    }

    private func notifyOverlayVisibility() {
        let hasCursor = virtualCursor.isVisible && !isAgentCursorSuppressed
        let hasContent = !highlights.isEmpty || !freeformDrawings.isEmpty || hasCursor
        onOverlayContentChanged?(hasContent)
    }

    private func scheduleOverlayAutoClear(after seconds: Double) {
        overlayAutoClearTask?.cancel()
        overlayAutoClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.clearHighlights()
        }
    }

    private func scheduleCursorIdleTransition() {
        cursorIdleTask?.cancel()
        cursorAutoHideTask?.cancel()

        cursorIdleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.virtualCursor.isVisible else { return }
                self.virtualCursor.mode = .idle
                self.virtualCursor.label = nil
            }
        }

        cursorAutoHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(24.0))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.voiceSessionActive || self.isSplashBusy || !self.highlights.isEmpty || !self.freeformDrawings.isEmpty {
                    self.scheduleCursorIdleTransition()
                    return
                }
                self.virtualCursor.isVisible = false
                self.notifyOverlayVisibility()
            }
        }
    }

    // MARK: - Menu Bar Demo & State Preview Triggers

    func triggerClickThroughHighlightDemo() {
        voiceSessionActive = false
        stopListening(handoffRemainder: false)
        showPill()
        let frame = activeScreenFrameProvider?() ?? NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let cursor = cursorTopLeftProvider?()
        demoController.runClickThroughHighlightDemo(
            screenFrame: frame,
            cursorPointTopLeft: cursor,
            onUpdateHighlights: { [weak self] items in
                self?.setHighlights(items)
            },
            onStateChange: { [weak self] state in
                self?.setState(state)
            }
        )
    }

    func triggerFullWalkthroughDemo() {
        voiceSessionActive = false
        stopListening(handoffRemainder: false)
        showPill()
        let frame = activeScreenFrameProvider?() ?? NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        demoController.runFullStateWalkthrough(
            screenFrame: frame,
            onUpdateHighlights: { [weak self] items in
                self?.setHighlights(items)
            },
            onStateChange: { [weak self] state in
                self?.setState(state)
            }
        )
    }

    func previewListeningState() {
        voiceSessionActive = false
        stopListening(handoffRemainder: false)
        showPill()
        clearOverlay()
        demoController.startListeningPreview { [weak self] state in
            guard let self else { return }
            if case let .listening(text, level) = state {
                self.liveAudioLevel = level
                self.liveWaveBars = [self.liveWaveBars[1], self.liveWaveBars[2], self.liveWaveBars[3], max(0.12, level)]
                self.setState(.listening(transcript: text, audioLevel: 0))
            } else {
                self.setState(state)
            }
        }
    }

    func previewFastActionState() {
        voiceSessionActive = false
        stopListening(handoffRemainder: false)
        demoController.cancel()
        clearOverlay()
        setState(.fastAction(title: "YouTube", detail: "Reflex"))
    }

    func previewThinkingState(effort: ReasoningEffort = .low) {
        voiceSessionActive = false
        stopListening(handoffRemainder: false)
        demoController.cancel()
        clearOverlay()
        setState(.thinking(summary: "Working…", effort: effort))
    }

    func previewConfirmationState() {
        voiceSessionActive = false
        stopListening(handoffRemainder: false)
        demoController.cancel()
        setState(
            .confirmation(
                ConfirmationRequest(
                    title: "Organize 14 Downloads into 3 folders?",
                    detail: "Dry-run preview",
                    previewSteps: [
                        "Create folder ~/Downloads/Images",
                        "Create folder ~/Downloads/PDFs",
                        "Move 8 screenshots → ~/Downloads/Images",
                        "Move 6 documents → ~/Downloads/PDFs"
                    ],
                    confirmLabel: "Confirm",
                    cancelLabel: "Cancel"
                )
            )
        )
    }

    func resetToIdle() {
        unpin()
        utteranceGeneration &+= 1
        voiceSessionActive = false
        stopListening(handoffRemainder: false)
        cancelSplashWork()
        demoController.cancel()
        clearOverlay()
        setState(.idle)
    }

    // MARK: - Private Timers

    private func showTransientBanner(_ message: String, isWarning: Bool, duration: Double) {
        statusResetTask?.cancel()
        assistantState = .statusBanner(message: message, isWarning: isWarning)
        scheduleReturnToIdle(after: duration)
    }

    private func scheduleReturnToIdle(after seconds: Double) {
        statusResetTask?.cancel()
        statusResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            if let self, !self.isListening, !self.isSplashBusy {
                self.assistantState = .idle
            }
        }
    }
}
