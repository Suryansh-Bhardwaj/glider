import AppKit
import Foundation

/// Errors surfaced cleanly to the pill UI when the AI backend is offline, unloaded, or returns an error.
public enum SplashClientError: LocalizedError, Sendable {
    case offline(String)
    case noModelLoaded
    case httpError(Int, String)
    case invalidResponse(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .offline(reason):
            return "Backend offline (\(reason))"
        case .noModelLoaded:
            return "No model loaded on backend"
        case let .httpError(code, msg):
            return "Backend HTTP \(code): \(msg)"
        case let .invalidResponse(detail):
            return "Backend error: \(detail)"
        case .cancelled:
            return "Cancelled"
        }
    }
}

/// Thread-safe holder for the active URLSessionDataTask so `cancelInFlight()` cancels immediately.
private final class ActiveRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?

    func set(_ newTask: URLSessionDataTask?) {
        lock.lock()
        task = newTask
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }
}

/// Lightweight snapshot of the currently frontmost macOS app & window title.
private struct ActiveAppSnapshot: Equatable, Sendable {
    let appName: String
    let bundleID: String
    let windowTitle: String

    var displayLabel: String {
        windowTitle.isEmpty ? appName : "\(appName) — \(windowTitle)"
    }
}

/// Live, current-UI screen observation stored strictly in PRESENT until invalidated.
private struct PresentScreenState: Sendable {
    let appSnapshot: ActiveAppSnapshot
    let source: String
    let summary: String
    let visionScreenshot: DownscaledScreenshot?
    let capturedAt: Date
}

/// Compact record of one completed conversation turn + tool actions/artifacts for rolling PAST memory.
private struct MemoryTurn: Sendable {
    let userPrompt: String
    let assistantSummary: String
    let toolHighlights: [String]
}

/// Fast, backend-agnostic OpenAI-compatible reasoning client (works with Splash, Ollama,
/// LM Studio, or any cloud OpenAI-compatible API).
/// - Reasoning effort locked to Low across turns & sessions (never drifts upward)
/// - Graceful parameter negotiation (400/422 step-down cached per endpoint + model)
/// - Anti-looping guardrails (duplicate tool-call break, consecutive failure cap, single recovery)
/// - Jarvis-style concise, action-oriented behavior
/// - Explicit PRESENT (live) vs PAST (history) turn & screen memory
public actor SplashReasoningClient: ReasoningClientProtocol {
    public private(set) var configuration: SplashConfiguration

    private let toolExecutor: LocalToolExecutor
    private let activeRequest = ActiveRequestBox()
    private let session: URLSession
    private var cachedModelID: String?
    public private(set) var supportedReasoningEfforts: [ReasoningEffort] = ReasoningEffort.allCases
    private var paramModeCache: [String: ReasoningParamMode] = [:]
    private var canvasStateProvider: (@Sendable () async -> String?)?
    private var activeRunID: UUID?
    private var isCancelledFlag = false

    // PRESENT (live) screen state — cleared & demoted to PAST on any mutating action or app/window switch
    private var presentScreenState: PresentScreenState?
    private var lastObservedApp: ActiveAppSnapshot?
    private var presentWasDemotedByAction = false
    // Live mid-run user steering guidance injected via Double-Tap ⌘ -> Steer
    private var pendingSteeringNotes: [String] = []

    // PAST (history) — strictly earlier turns, demoted screen summaries, and referenced file artifacts
    private var memoryTurns: [MemoryTurn] = []
    private var pastScreenHistory: [String] = []
    private var recentArtifacts: [String] = []
    private let maxMemoryTurns = 8
    private let maxPastScreenHistory = 6
    private let maxMemoryChars = 6000

    public var conversationTurnCount: Int {
        memoryTurns.count
    }

    enum ReasoningParamMode: String, Sendable {
        case openAIReasoningEffort
        case chatTemplateKwargs
        case plainSamplingOnly
    }

    private static let baseSystemPrompt = """
    You are Glider, a crisp, confident, Jarvis-style macOS assistant.
    Behavior, tone & strict action honesty:
    - Be direct, calm, and action-oriented. Zero filler ("Sure!", "Of course!", "I'd be happy to..."), zero rambling, zero over-explaining.
    - Lead with the result or answer in 1-2 crisp sentences (or compact bullets only when listing files/items).
    - STRICT ACTION RULE: Whenever the user asks you to perform an action (click, type, press a key, open/close an app, clear/edit/draw on the canvas, or play/continue a game round), NEVER reply with plain text claiming you performed the action or describing what you would do unless the corresponding tool returned `[OK]` in THIS turn.
    - If no tool has been called yet on an action request, invoke the right tool immediately instead of replying text-only.
    - Be strictly honest: if any tool returns an error, report the failure plainly and NEVER claim you drew, updated, cleared, typed, or clicked something that failed.

    Interactive teaching canvas (detailed, progressive multi-part drawings):
    - For any non-trivial drawing request:
      1. Plan the subject into at least 5–8 distinct named `parts` (e.g. primary silhouette/body, secondary structural parts, fine details/textures, highlights/accents) rather than a basic stick-figure or flat unnamed sketch.
      2. Draw progressively: start with the main base silhouette/layout in `draw_freeform` (centered inside ~60–75% of the canvas with `normalized: true` and coordinates in `0.0..1.0` so proportions stay balanced), then add or refine detailed parts one by one using `update_canvas` (`action: "add_part"` or `"update_part"`) so each part appears live on screen as it builds with real geometric detail instead of being rushed.
      3. Prefer smooth SVG paths/curves (`svg_d` using `Q`, `C`, `A`) over plain straight lines and bare circles, and apply clear visual hierarchy (thicker primary outlines ~4.0–5.0, thinner interior detail strokes ~1.8–2.8, purposeful accent colors and fills).
      4. Keep named parts clean, distinct, and accurately named so instant removal (e.g. "remove the front wheel"), zooming, and targeted edits work reliably.
    - When the user asks to tweak, zoom, focus, dim, resize, recolor, move, add to, or remove part of an existing diagram, ALWAYS call `update_canvas` on the existing named parts instead of redrawing the entire diagram from scratch. Supplying new `strokes` in `update_part` replaces the part's geometry cleanly.
    - For fuzzy or conceptual focus requests (e.g. "zoom in on the powerhouse"), resolve the concept to the matching part name from the Active Canvas ledger below and call `update_canvas(action: "focus_part", part_name: ...)`.
    - Only call `clear_overlay` if the user explicitly asks to clear or start over.
    - NEVER say a drawing, canvas, circle, highlight, or overlay was cleared or removed unless a `clear_overlay` or `update_canvas` tool call returned `[OK]` in this turn.

    macOS control, browser/web games & PRESENT vs PAST rule:
    - Your prompt context is strictly split into `### PAST` (earlier turns & superseded screen states) and `### PRESENT` (live state right now).
    - NEVER treat anything under `### PAST` or labeled `[PAST - ...]` as the current screen, active window content, or current browser/game prompt.
    - Ground all screen/app answers and actions exclusively in `### PRESENT`. If `### PRESENT` shows that the live screen observation is EMPTY, call `inspect_screen` FIRST before reading, clicking, typing, or answering about the screen.
    - STRICT AX-FIRST TARGETING HIERARCHY:
      a) Always prefer `inspect_screen` -> `ui_interact(element_index)` for clicks, typing, Calculator, TextEdit, Safari/Chrome controls, and standard web links/buttons. Use `point_or_draw` with `query` to snap via AX.
      b) Use `capture_screen_vision` / `coordinate_space: "vision_pixels"` ONLY when the target isn't exposed in AX (e.g., canvas games or missing AX elements) or when `point_or_draw` needs a visual region that AX didn't return.
    - When asked to read, answer, type, or interact inside a browser page or web game and `inspect_screen` does not show the page prompt or input box (e.g., it only returns browser toolbar/chrome AX elements), do NOT give up or reply that you cannot see it. Call `capture_screen_vision` as a fallback, locate the prompt and input box visually, and batch clicking the input box + typing + pressing Enter in one `ui_interact(action: "batch", steps: [...])` call.
    - SEQUENTIAL UI BATCHING: When you already know the next 2–3 sequential UI actions on the same screen (like clicking an input box, typing an answer, and pressing Enter), emit them together in a single batched `ui_interact` call (`action: "batch"`, `steps: [...]`) instead of spending separate turns on each step. Only take a new `inspect_screen` or `capture_screen_vision` after the batch finishes.
    - After any `click`, `type`, `press_key`, `batch`, or app switch, `PRESENT` is immediately demoted to `PAST` and cleared. NEVER invent a prompt or assume the round finished or advanced without refreshing `PRESENT` (`inspect_screen` first, or `capture_screen_vision` only if AX lacks the target).
    - For apps (Calculator, Finder, Messages, Safari, Chrome, etc.), use `ui_interact`:
      * `batch` with `steps: [...]` to chain 2+ known sequential UI actions (`click`, `double_click`, `type`, `press_key`, `press_enter`, `wait`, `focus_app`, etc.) in a single round.
      * `quit_app` to close/quit an entire application cleanly (e.g. "close Safari").
      * `close_tab` to close the current browser/app tab via Cmd+W (never hunt for a close-tab button in AX).
      * `focus_app` to switch to or open an app.
      * `click`, `double_click`, `type`, `press_key`, `press_enter`, `wait`, `find_in_finder`, and `draft_message` for UI interactions.
    - Never use System Events AppleScript for UI clicks, never invoke `cua-driver` via shell, and never auto-send messages or emails — draft and let the user confirm.
    - In Messages (and any chat app), NEVER claim a reply is ready, "good to go", or in the right thread if focus is on a recipient (`To:`) field. Only report a draft ready when the message body field inside the intended conversation thread is confirmed.
    - For files & photos, use `list_files`, `edit_photo` (`overwrite=false` by default), and `plan_file_operations` for moves/renames/deletes.
    - Web research: call `web_search` for up-to-date information or unfamiliar error codes. Call `fetch_webpage` ONLY when a `web_search` snippet isn't enough.
    - Fast terminal vs UI: prefer `run_shell_command` for fast file, system, clipboard, and app-launch tasks, while keeping AX (`inspect_screen` / `ui_interact`) for in-app UI interactions. Never invoke `cua-driver` via shell.
    - MANDATORY POST-ACTION VERIFICATION: Never blindly trust an `OK` from a state-changing action (typing, sending, opening views, calculations). Always verify the outcome via AX readback, `inspect_screen`, or `capture_screen_vision` fallback before claiming success. If `[AX verify: MISMATCH]` or `unverifiable` is reported, check the screen before reporting completion.
    - Interactive 3D overlay: when the user asks to visualize, model, or inspect something in 3D, call `render_3d_scene` with structured 3D objects (`box`, `sphere`, `cylinder`, `cone`, `torus`, `plane`, `capsule`, `pyramid`, `text`), positions, rotations, scales, hex colors, optional animations, and optional camera preset/framing. For complex mechanical, scientific, or astronomical subjects (e.g. jet engines, rockets, solar systems, molecules), build rich multi-part assemblies (15–40+ primitives, never a bare 3–5 primitive toy) with realistic PBR colors/metalness/roughness, distinct axis spacing when showing an exploded view, and concise centered billboard `text` labels for major parts. Call `render_3d_scene(action: "clear")` to close the 3D window.
    - Use prior turns and the recent actions/files ledger below to resolve file paths and non-visual context without asking the user to repeat them (but always re-capture the screen for live UI/game state).
    """

    public init(
        configuration: SplashConfiguration = SplashConfiguration(),
        toolExecutor: LocalToolExecutor = LocalToolExecutor()
    ) {
        self.configuration = configuration
        self.toolExecutor = toolExecutor

        let urlConfig = URLSessionConfiguration.ephemeral
        urlConfig.timeoutIntervalForRequest = max(configuration.requestTimeoutSeconds, 300)
        urlConfig.timeoutIntervalForResource = max(configuration.requestTimeoutSeconds + 60, 360)
        urlConfig.waitsForConnectivity = false
        self.session = URLSession(configuration: urlConfig)
    }

    public func updateConfiguration(_ newConfig: SplashConfiguration) async {
        configuration = newConfig
        cachedModelID = nil
        await toolExecutor.setExecutionMode(newConfig.executionMode)
    }

    public func setOverlayHandler(_ handler: (@Sendable (OverlayCommand) async -> OverlayCommandResult)?) async {
        await toolExecutor.setOverlayHandler(handler)
    }

    public func setCanvasStateProvider(_ provider: (@Sendable () async -> String?)?) async {
        canvasStateProvider = provider
    }

    public func notifyExternalAppSwitch(reason: String) async {
        let liveApp = await captureActiveAppSnapshot()
        demotePresentScreenState(reason: reason)
        presentWasDemotedByAction = true
        lastObservedApp = liveApp
    }

    public func injectSteeringGuidance(_ guidance: String) async {
        let trimmed = guidance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingSteeringNotes.append(trimmed)
        GliderLogger.shared.info("Steer", "Injected live steering guidance into active loop: \"\(trimmed.prefix(160))\"")
    }

    public func clearConversationMemory() async {
        presentScreenState = nil
        lastObservedApp = nil
        presentWasDemotedByAction = false
        pendingSteeringNotes.removeAll()
        memoryTurns.removeAll()
        pastScreenHistory.removeAll()
        recentArtifacts.removeAll()
        GliderLogger.shared.info("Memory", "Cleared PRESENT screen state, PAST conversation history, and artifact ledger.")
    }

    public func cancelInFlight() async {
        if activeRunID != nil {
            isCancelledFlag = true
        }
        pendingSteeringNotes.removeAll()
        activeRequest.cancel()
        await toolExecutor.cancelRunningProcess()
    }

    // MARK: - Model Auto-Discovery & Live Status

    public func checkServerStatus() async -> SplashServerStatus {
        let overrideModel = configuration.modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelsURL = configuration.baseURL.appendingPathComponent("models")
        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 4.0
        applyAuthHeader(to: &request)

        do {
            let (data, response) = try await performRequest(request)
            guard let http = response as? HTTPURLResponse else {
                return .offline(reason: "No HTTP response")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .offline(reason: "Invalid API key (HTTP \(http.statusCode))")
            }
            guard (200...299).contains(http.statusCode) else {
                // Some OpenAI-compatible gateways disable /models while /chat/completions works with an explicit model ID.
                if !overrideModel.isEmpty {
                    cachedModelID = overrideModel
                    return .online(modelID: overrideModel)
                }
                return .offline(reason: "HTTP \(http.statusCode)")
            }
            if !overrideModel.isEmpty {
                cachedModelID = overrideModel
                return .online(modelID: overrideModel)
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = json["data"] as? [[String: Any]],
                  let firstEntry = models.first,
                  let firstID = firstEntry["id"] as? String,
                  !firstID.isEmpty else {
                cachedModelID = nil
                return .offline(reason: "No model loaded")
            }
            cachedModelID = firstID
            supportedReasoningEfforts = parseSupportedReasoningEfforts(from: firstEntry)
            return .online(modelID: firstID)
        } catch is CancellationError {
            return .offline(reason: "Cancelled")
        } catch let urlErr as URLError {
            cachedModelID = nil
            if urlErr.code == .cannotConnectToHost || urlErr.code == .networkConnectionLost {
                let host = configuration.baseURL.host ?? "127.0.0.1"
                let portSuffix = configuration.baseURL.port.map { ":\($0)" } ?? ""
                return .offline(reason: "Not reachable at \(host)\(portSuffix)")
            }
            if urlErr.code == .timedOut {
                return .offline(reason: "Timed out")
            }
            return .offline(reason: urlErr.localizedDescription)
        } catch {
            cachedModelID = nil
            return .offline(reason: error.localizedDescription)
        }
    }

    // MARK: - Locked Low Reasoning Effort

    private func parseSupportedReasoningEfforts(from modelEntry: [String: Any]) -> [ReasoningEffort] {
        var candidates: [String] = []
        let topKeys = ["supported_reasoning_efforts", "reasoning_efforts", "thinking_levels"]
        for key in topKeys {
            if let list = modelEntry[key] as? [String], !list.isEmpty {
                candidates = list
                break
            }
        }
        if candidates.isEmpty, let caps = modelEntry["capabilities"] as? [String: Any] {
            for key in ["reasoning_efforts", "thinking_levels", "reasoning"] {
                if let list = caps[key] as? [String], !list.isEmpty {
                    candidates = list
                    break
                }
            }
        }
        var parsed: [ReasoningEffort] = []
        for raw in candidates {
            if let effort = ReasoningEffort(apiString: raw), !parsed.contains(effort) {
                parsed.append(effort)
            }
        }
        return parsed.isEmpty ? ReasoningEffort.allCases : parsed
    }

    public func classifyEffort(for prompt: String) async -> ReasoningEffort {
        configuration.thinkingPreference.fixedEffort
    }

    // MARK: - Main Run Entry Point

    public func run(
        prompt: String,
        onProgress: (@Sendable (ReasoningProgressUpdate) -> Void)? = nil
    ) async throws -> ReasoningResponse {
        let runID = UUID()
        activeRunID = runID
        isCancelledFlag = false
        pendingSteeringNotes.removeAll()
        defer {
            if activeRunID == runID {
                activeRunID = nil
            }
        }

        let overrideMode = detectExecutionModeOverride(in: prompt)
        let effectiveExecutionMode = overrideMode ?? configuration.executionMode
        await toolExecutor.setExecutionMode(effectiveExecutionMode)

        do {
        let effort: ReasoningEffort = configuration.thinkingPreference.fixedEffort
        let modelID = try await resolveModelID()
        let liveApp = await captureActiveAppSnapshot()

        // Demote PRESENT -> PAST if the frontmost app/window changed or the observation is stale (>15s).
        if let currentPresent = presentScreenState {
            if currentPresent.appSnapshot != liveApp {
                demotePresentScreenState(reason: "app/window switch to \(liveApp.displayLabel)")
                presentWasDemotedByAction = true
            } else if Date().timeIntervalSince(currentPresent.capturedAt) > 15.0 {
                demotePresentScreenState(reason: "stale screen observation (>15s)")
                presentWasDemotedByAction = true
            }
        } else if let prevApp = lastObservedApp, prevApp != liveApp {
            presentWasDemotedByAction = true
        }
        lastObservedApp = liveApp

        // Auto-refill PRESENT AX-first when starting a screen/app-interacting turn (or after demotion).
        // Only fall back to capture_screen_vision if AX fails, returns very few elements, or the user
        // explicitly asked to look at/describe/annotate the screen visually.
        if shouldAutoCapturePresent(for: prompt) {
            let wantsVisual = promptRequestsVisualScreen(prompt)
            onProgress?(.runningTool(name: "inspect_screen", detail: "Inspecting screen…", effort: effort))
            let axCall = PendingToolCall(
                id: "auto_present_ax",
                name: "inspect_screen",
                argumentsJSON: "{}"
            )
            let axOutput = await toolExecutor.execute(axCall)
            let elementCount = axOutput.success ? axElementCount(from: axOutput.content) : 0
            let needsVisionFallback = !axOutput.success || elementCount < 6 || wantsVisual

            if axOutput.success && !needsVisionFallback {
                presentScreenState = PresentScreenState(
                    appSnapshot: liveApp,
                    source: "inspect_screen",
                    summary: axOutput.content,
                    visionScreenshot: nil,
                    capturedAt: Date()
                )
                presentWasDemotedByAction = false
                GliderLogger.shared.info("PresentState", "Auto-refilled PRESENT via inspect_screen (\(elementCount) elements) for \(liveApp.displayLabel)")
            } else {
                let fallbackReason = !axOutput.success
                    ? "AX failed"
                    : (wantsVisual ? "user requested visual inspection" : "AX returned only \(elementCount) elements")
                onProgress?(.runningTool(name: "capture_screen_vision", detail: "Refreshing live screen…", effort: effort))
                let visionArgsData = try? JSONSerialization.data(
                    withJSONObject: ["reason": "Auto-refill fallback (\(fallbackReason)) for \(liveApp.appName)"],
                    options: [.sortedKeys]
                )
                let visionArgsJSON = visionArgsData.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                let visionCall = PendingToolCall(
                    id: "auto_present_capture",
                    name: "capture_screen_vision",
                    argumentsJSON: visionArgsJSON
                )
                let visionOutput = await toolExecutor.execute(visionCall)
                if visionOutput.success {
                    presentScreenState = PresentScreenState(
                        appSnapshot: liveApp,
                        source: "capture_screen_vision",
                        summary: axOutput.success ? "\(axOutput.content)\n\n[Vision fallback: \(fallbackReason)]\n\(visionOutput.content)" : visionOutput.content,
                        visionScreenshot: visionOutput.visionScreenshot,
                        capturedAt: Date()
                    )
                    presentWasDemotedByAction = false
                    GliderLogger.shared.info("PresentState", "Auto-refilled PRESENT via capture_screen_vision (\(fallbackReason)) for \(liveApp.displayLabel)")
                } else if axOutput.success {
                    presentScreenState = PresentScreenState(
                        appSnapshot: liveApp,
                        source: "inspect_screen",
                        summary: axOutput.content,
                        visionScreenshot: nil,
                        capturedAt: Date()
                    )
                    presentWasDemotedByAction = false
                    GliderLogger.shared.error("PresentState", "Vision fallback failed (\(visionOutput.content)); kept inspect_screen summary.")
                } else {
                    GliderLogger.shared.error("PresentState", "Auto-refill inspect_screen and capture_screen_vision both failed: \(visionOutput.content)")
                }
            }
        }

        GliderLogger.shared.info("Backend", "Run start (effort=\(effort.rawValue), execMode=\(effectiveExecutionMode.rawValue)\(overrideMode != nil ? "[override]" : ""), model=\(modelID), pastTurns=\(memoryTurns.count), hasPresent=\(presentScreenState != nil), frontApp=\(liveApp.displayLabel)): \(prompt.prefix(120))")

        let response = try await executeAgentLoop(
            prompt: prompt,
            liveApp: liveApp,
            modelID: modelID,
            effort: effort,
            effectiveExecutionMode: effectiveExecutionMode,
            isExecutionModeOverride: overrideMode != nil,
            onProgress: onProgress
        )
        await toolExecutor.setExecutionMode(configuration.executionMode)
        return response
        } catch {
            await toolExecutor.setExecutionMode(configuration.executionMode)
            throw error
        }
    }

    // MARK: - Approved Dry-Run Plan Execution

    public func executeApprovedPlan(
        _ plan: DryRunPlan,
        onProgress: (@Sendable (ReasoningProgressUpdate) -> Void)? = nil
    ) async throws -> ReasoningResponse {
        let runID = UUID()
        activeRunID = runID
        isCancelledFlag = false
        defer {
            if activeRunID == runID {
                activeRunID = nil
            }
        }
        let planEffort = plan.effortUsed
        var outputs: [String] = []
        var anyFailure = false

        for call in plan.pendingCalls {
            if isCancelledFlag || Task.isCancelled {
                throw SplashClientError.cancelled
            }
            onProgress?(.runningTool(name: call.name, detail: friendlyToolLabel(call), effort: planEffort))
            let result = await toolExecutor.execute(call)
            outputs.append(result.content)
            recordArtifacts(from: result.content)
            if isMutatingScreenOrAppCall(call) {
                demotePresentScreenState(reason: "action \(mutatingActionLabel(for: call))")
                presentWasDemotedByAction = true
                lastObservedApp = await captureActiveAppSnapshot()
            }
            if !result.success {
                anyFailure = true
            }
        }

        let combined = outputs.joined(separator: "\n")
        let firstLine = combined.split(separator: "\n").first.map(String.init) ?? plan.title
        let summary = anyFailure ? "Completed with issues" : (outputs.count == 1 ? firstLine : "Applied: \(plan.title)")

        appendMemoryTurn(
            userPrompt: "Approved plan: \(plan.title)",
            assistantSummary: summary,
            toolHighlights: outputs.map { String($0.prefix(180)) }
        )

        return ReasoningResponse(
            summary: summary,
            detail: combined.count > summary.count ? combined : nil,
            effortUsed: planEffort,
            isStructuredToolResult: outputs.count > 1
        )
    }

    // MARK: - Single-Concurrency Agentic Tool Loop (with Anti-Looping Guardrails)

    private func executeAgentLoop(
        prompt: String,
        liveApp: ActiveAppSnapshot,
        modelID: String,
        effort: ReasoningEffort,
        effectiveExecutionMode: ExecutionMode,
        isExecutionModeOverride: Bool,
        onProgress: (@Sendable (ReasoningProgressUpdate) -> Void)?
    ) async throws -> ReasoningResponse {
        var messages = await buildInitialMessages(
            currentPrompt: prompt,
            liveApp: liveApp,
            effectiveExecutionMode: effectiveExecutionMode,
            isExecutionModeOverride: isExecutionModeOverride
        )
        var usedStructuredTool = false
        var turnToolSummaries: [String] = []
        let structuredTools: Set<String> = ["list_files", "read_file_snippet"]

        // Anti-looping state (high ceiling for long multi-step workflows & multi-round games like Krillion)
        let maxRounds = 100
        let recentHistoryWindow = 8
        var recentBatchHistory: [(key: String, isPureReadOnly: Bool)] = []
        var lastBatchKey: String?
        var consecutiveIdenticalBatches = 0
        var signaturesSinceLastStateChange: [String: Int] = [:]
        var consecutiveToolFailures = 0
        var totalToolFailures = 0
        var recoveryAttempted = false
        var loopExitReason = "maxRounds=\(maxRounds)"

        for round in 0..<maxRounds {
            if isCancelledFlag || Task.isCancelled {
                throw SplashClientError.cancelled
            }

            if !pendingSteeringNotes.isEmpty {
                let notes = pendingSteeringNotes.joined(separator: "\n")
                pendingSteeringNotes.removeAll()
                messages.append([
                    "role": "user",
                    "content": "[LIVE USER STEERING — adjust your next step immediately while continuing the current task]:\n\(notes)"
                ])
            }

            pruneOldLoopContext(in: &messages)
            onProgress?(.thinking(summary: round == 0 ? "Thinking…" : "Working…", effort: effort))

            let completion = try await sendChatCompletion(
                modelID: modelID,
                messages: messages,
                effort: effort,
                allowTools: true
            )

            if isCancelledFlag || Task.isCancelled {
                throw SplashClientError.cancelled
            }

            // 1. Handle structured tool calls
            if !completion.toolCalls.isEmpty {
                GliderLogger.shared.info("Backend", "Round \(round + 1): \(completion.toolCalls.map(\.name).joined(separator: ", "))")

                // Guardrail A: Break on 3 identical consecutive batches, a back-to-back A -> B -> A -> B
                // 2-step cycle with no new/different state-changing tool calls in between, or 3+ repeated
                // read-only checks with no intervening state-changing action.
                let batchSignatures = completion.toolCalls.map { toolCallSignature($0) }
                let batchKey = batchSignatures.joined(separator: "||")
                let isPureReadOnlyBatch = completion.toolCalls.allSatisfy {
                    Self.readOnlyScreenCheckTools.contains($0.name)
                }
                if batchKey == lastBatchKey {
                    consecutiveIdenticalBatches += 1
                } else {
                    lastBatchKey = batchKey
                    consecutiveIdenticalBatches = 1
                }
                recentBatchHistory.append((key: batchKey, isPureReadOnly: isPureReadOnlyBatch))
                if recentBatchHistory.count > recentHistoryWindow {
                    recentBatchHistory.removeFirst(recentBatchHistory.count - recentHistoryWindow)
                }
                for sig in batchSignatures {
                    signaturesSinceLastStateChange[sig, default: 0] += 1
                }

                let isConsecutiveDuplicate = consecutiveIdenticalBatches >= 3
                let isTwoStepCycle: Bool = {
                    guard recentBatchHistory.count >= 4 else { return false }
                    let w = Array(recentBatchHistory.suffix(4))
                    return w[0].key == w[2].key && w[1].key == w[3].key && w[0].key != w[1].key
                }()
                let isRepeatedWithoutStateChange = isPureReadOnlyBatch && batchSignatures.allSatisfy {
                    (signaturesSinceLastStateChange[$0] ?? 0) >= 3
                }
                if isConsecutiveDuplicate {
                    loopExitReason = "consecutive_duplicate"
                    GliderLogger.shared.error("LoopGuard", "Breaking loop on round \(round + 1) (reason=\(loopExitReason)).")
                    break
                }
                if isTwoStepCycle {
                    loopExitReason = "cycle_detected"
                    GliderLogger.shared.error("LoopGuard", "Breaking loop on round \(round + 1) (reason=\(loopExitReason)).")
                    break
                }
                if isRepeatedWithoutStateChange {
                    loopExitReason = "repeated_without_state_change"
                    GliderLogger.shared.error("LoopGuard", "Breaking loop on round \(round + 1) (reason=\(loopExitReason)).")
                    break
                }

                var unsafeCalls: [PendingToolCall] = []
                var previewTitle = "Confirm action?"
                var previewSteps: [String] = []

                for call in completion.toolCalls {
                    switch await toolExecutor.classifySafety(of: call) {
                    case .safeImmediate:
                        break
                    case let .requiresConfirmation(title, steps):
                        unsafeCalls.append(call)
                        previewTitle = title
                        previewSteps.append(contentsOf: steps)
                    }
                }

                if !unsafeCalls.isEmpty {
                    let plan = DryRunPlan(
                        title: previewTitle,
                        summary: "\(previewSteps.count) step\(previewSteps.count == 1 ? "" : "s") ready",
                        steps: previewSteps,
                        pendingCalls: unsafeCalls,
                        effortUsed: effort
                    )
                    return ReasoningResponse(
                        summary: previewTitle,
                        detail: previewSteps.joined(separator: "\n"),
                        effortUsed: effort,
                        dryRunPlan: plan,
                        escalated: false,
                        isStructuredToolResult: true
                    )
                }

                let rawToolCalls: [[String: Any]] = completion.toolCalls.map { call in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": [
                            "name": call.name,
                            "arguments": call.argumentsJSON
                        ]
                    ]
                }

                var assistantMsg: [String: Any] = [
                    "role": "assistant",
                    "tool_calls": rawToolCalls
                ]
                assistantMsg["content"] = completion.content ?? ""
                messages.append(assistantMsg)

                var pendingVisionShots: [DownscaledScreenshot] = []
                var roundHadFailure = false
                var roundMutatedState = false

                for call in completion.toolCalls {
                    if isCancelledFlag || Task.isCancelled {
                        throw SplashClientError.cancelled
                    }
                    if structuredTools.contains(call.name) {
                        usedStructuredTool = true
                    }
                    onProgress?(.runningTool(name: call.name, detail: friendlyToolLabel(call), effort: effort))
                    let compactArgs = call.argumentsJSON.replacingOccurrences(of: "\n", with: " ").prefix(260)
                    GliderLogger.shared.info("Tool", "CALL \(call.name)(\(compactArgs))")
                    let output = await toolExecutor.execute(call)
                    let boundedOutput = output.content.count > 4000
                        ? String(output.content.prefix(4000)) + "\n…[truncated]"
                        : output.content

                    if output.success {
                        GliderLogger.shared.info("Tool", "OK   \(call.name) -> \(boundedOutput.replacingOccurrences(of: "\n", with: " ").prefix(260))")
                        consecutiveToolFailures = 0
                    } else {
                        GliderLogger.shared.error("Tool", "ERR  \(call.name) -> \(boundedOutput.replacingOccurrences(of: "\n", with: " ").prefix(360))")
                        roundHadFailure = true
                        consecutiveToolFailures += 1
                        totalToolFailures += 1
                    }

                    let summaryTag = (call.name == "capture_screen_vision" || call.name == "inspect_screen")
                        ? "[PAST - no longer current] "
                        : ""
                    turnToolSummaries.append("\(summaryTag)\(call.name) [\(output.success ? "OK" : "ERROR")]: \(boundedOutput.prefix(160))")
                    recordArtifacts(from: output.content)

                    var toolMessageContent = output.success ? boundedOutput : "ERROR: \(boundedOutput)"

                    // Keep PRESENT vs PAST strictly synchronized with live tool execution.
                    if output.success && (call.name == "capture_screen_vision" || call.name == "inspect_screen") {
                        let currentApp = await captureActiveAppSnapshot()
                        lastObservedApp = currentApp
                        presentScreenState = PresentScreenState(
                            appSnapshot: currentApp,
                            source: call.name,
                            summary: String(boundedOutput.prefix(1200)),
                            visionScreenshot: output.visionScreenshot,
                            capturedAt: Date()
                        )
                        presentWasDemotedByAction = false
                    } else if isMutatingScreenOrAppCall(call) {
                        roundMutatedState = true
                        let reason = "action \(mutatingActionLabel(for: call))"
                        let hadPresent = (presentScreenState != nil)
                        demotePresentScreenState(reason: reason)
                        presentWasDemotedByAction = true
                        lastObservedApp = await captureActiveAppSnapshot()
                        if hadPresent && output.success {
                            toolMessageContent += "\n[PRESENT screen state demoted to PAST after \(reason). Call inspect_screen first (or capture_screen_vision only if AX lacks the target) if you need the updated screen.]"
                        }
                    } else if !Self.readOnlyScreenCheckTools.contains(call.name) {
                        roundMutatedState = true
                    }

                    messages.append([
                        "role": "tool",
                        "tool_call_id": call.id,
                        "name": call.name,
                        "content": toolMessageContent
                    ])
                    if let shot = output.visionScreenshot, !shot.jpegBase64.isEmpty {
                        pendingVisionShots.append(shot)
                    }
                }

                if roundMutatedState {
                    signaturesSinceLastStateChange.removeAll()
                }

                for shot in pendingVisionShots {
                    let currentApp = await captureActiveAppSnapshot()
                    messages.append([
                        "role": "user",
                        "content": [
                            [
                                "type": "text",
                                "text": "### PRESENT (live state right now)\nFrontmost app/window: \(currentApp.displayLabel)\nFallback downscaled screenshot (\(shot.imageWidth)x\(shot.imageHeight)) attached.\n\nTargeting hierarchy:\n1) Prefer inspect_screen -> ui_interact(element_index) for clicks, typing, Calculator, TextEdit, Safari/Chrome controls, and standard web links/buttons.\n2) Use coordinate_space=\"vision_pixels\" ONLY when the target isn't exposed in AX (e.g., canvas games or missing AX elements) or when point_or_draw needs a visual region that AX didn't return."
                            ],
                            [
                                "type": "image_url",
                                "image_url": [
                                    "url": "data:image/jpeg;base64,\(shot.jpegBase64)"
                                ]
                            ]
                        ]
                    ])
                }

                // Guardrail B: Stop retrying if tools keep failing.
                if consecutiveToolFailures >= 2 || totalToolFailures >= 3 {
                    loopExitReason = "tool_failures(consecutive=\(consecutiveToolFailures),total=\(totalToolFailures))"
                    GliderLogger.shared.error(
                        "LoopGuard",
                        "Aborting tool loop after \(consecutiveToolFailures) consecutive / \(totalToolFailures) total tool failures (reason=\(loopExitReason))."
                    )
                    break
                }

                if roundHadFailure {
                    GliderLogger.shared.info("Backend", "Tool failure on round \(round + 1) (consecutive=\(consecutiveToolFailures), total=\(totalToolFailures)).")
                }
                continue
            }

            // 2. Final assistant text response
            let rawText = completion.content ?? ""
            let cleaned = stripThinkTags(rawText)

            // Guardrail C: Detect raw pseudo-tool-call dumps emitted as plain text instead of real tool calls.
            if !cleaned.isEmpty && !looksLikePseudoToolCallLoop(cleaned) {
                let (headline, detail) = splitHeadlineAndDetail(cleaned)
                appendMemoryTurn(
                    userPrompt: prompt,
                    assistantSummary: cleaned,
                    toolHighlights: turnToolSummaries
                )
                return ReasoningResponse(
                    summary: headline,
                    detail: detail,
                    effortUsed: effort,
                    dryRunPlan: nil,
                    escalated: false,
                    isStructuredToolResult: usedStructuredTool && detail != nil
                )
            }

            // Guardrail D: At most ONE recovery attempt per turn — never loop on empty/garbled text!
            if !recoveryAttempted {
                recoveryAttempted = true
                GliderLogger.shared.error(
                    "LoopGuard",
                    "Empty or malformed text on round \(round + 1) (finish_reason=\(completion.finishReason ?? "nil")). Issuing single tool-free recovery."
                )
                messages.append([
                    "role": "user",
                    "content": "Respond in 1-2 direct sentences summarizing the outcome. Do not output JSON or tool call tags."
                ])
                if let recovery = try? await sendChatCompletion(
                    modelID: modelID,
                    messages: messages,
                    effort: effort,
                    allowTools: false
                ) {
                    let recoveredText = stripThinkTags(recovery.content ?? "")
                    if !recoveredText.isEmpty && !looksLikePseudoToolCallLoop(recoveredText) {
                        let (headline, detail) = splitHeadlineAndDetail(recoveredText)
                        appendMemoryTurn(
                            userPrompt: prompt,
                            assistantSummary: recoveredText,
                            toolHighlights: turnToolSummaries
                        )
                        return ReasoningResponse(
                            summary: headline,
                            detail: detail,
                            effortUsed: effort,
                            dryRunPlan: nil,
                            escalated: false,
                            isStructuredToolResult: usedStructuredTool && detail != nil
                        )
                    }
                }
            }

            // Synthesize cleanly from completed tool output if available instead of spinning or throwing.
            if let lastTool = turnToolSummaries.last {
                let fallback = conciseFallback(from: lastTool)
                appendMemoryTurn(userPrompt: prompt, assistantSummary: fallback, toolHighlights: turnToolSummaries)
                return ReasoningResponse(
                    summary: fallback,
                    detail: turnToolSummaries.count > 1 ? turnToolSummaries.joined(separator: "\n") : nil,
                    effortUsed: effort,
                    dryRunPlan: nil,
                    escalated: false,
                    isStructuredToolResult: turnToolSummaries.count > 1
                )
            }

            throw SplashClientError.invalidResponse("Empty model output (finish_reason=\(completion.finishReason ?? "unknown"))")
        }

        // Loop exited via round cap or anti-loop guardrail: perform ONE tool-free wrap-up call.
        GliderLogger.shared.info("LoopGuard", "Exiting tool loop (reason=\(loopExitReason)); issuing single tool-free wrap-up.")
        messages.append([
            "role": "user",
            "content": "Give a crisp 1-2 sentence summary of what succeeded or failed. Do not call tools."
        ])
        if let finalWrap = try? await sendChatCompletion(modelID: modelID, messages: messages, effort: effort, allowTools: false) {
            let cleaned = stripThinkTags(finalWrap.content ?? "")
            if !cleaned.isEmpty && !looksLikePseudoToolCallLoop(cleaned) {
                let (headline, detail) = splitHeadlineAndDetail(cleaned)
                appendMemoryTurn(userPrompt: prompt, assistantSummary: cleaned, toolHighlights: turnToolSummaries)
                return ReasoningResponse(
                    summary: headline,
                    detail: detail,
                    effortUsed: effort,
                    dryRunPlan: nil,
                    escalated: false,
                    isStructuredToolResult: usedStructuredTool && detail != nil
                )
            }
        }

        let fallbackSummary = turnToolSummaries.last.map { conciseFallback(from: $0) } ?? "Action stopped to avoid retrying."
        appendMemoryTurn(userPrompt: prompt, assistantSummary: fallbackSummary, toolHighlights: turnToolSummaries)
        return ReasoningResponse(
            summary: fallbackSummary,
            detail: turnToolSummaries.isEmpty ? nil : turnToolSummaries.joined(separator: "\n"),
            effortUsed: effort,
            dryRunPlan: nil,
            escalated: false,
            isStructuredToolResult: !turnToolSummaries.isEmpty
        )
    }

    private static let readOnlyScreenCheckTools: Set<String> = [
        "inspect_screen",
        "capture_screen_vision"
    ]

    private func toolCallSignature(_ call: PendingToolCall) -> String {
        let normalizedArgs = call.argumentsJSON
            .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
        return "\(call.name)::\(normalizedArgs)"
    }

    private static let estimatedToolSchemaTokens: Int = {
        guard let data = try? JSONSerialization.data(
            withJSONObject: LocalToolExecutor.openAIToolSchemas,
            options: [.sortedKeys]
        ) else {
            return 5_500
        }
        return max(1, data.count / 4)
    }()

    /// Lightweight, read-only token estimate for the prompt sent to Splash.
    /// Counts static tool schemas, text (~4 chars/token), and vision attachments (~1,600 tokens each).
    private func estimatePromptTokens(for messages: [[String: Any]]) -> Int {
        var total = Self.estimatedToolSchemaTokens
        for msg in messages {
            total += 6 // role + message framing overhead
            if let text = msg["content"] as? String {
                total += text.count / 4
            } else if let parts = msg["content"] as? [[String: Any]] {
                for part in parts {
                    if (part["type"] as? String) == "image_url" {
                        total += 1_600
                    } else if let text = part["text"] as? String {
                        total += text.count / 4
                    }
                }
            }
            if let toolCalls = msg["tool_calls"] as? [[String: Any]] {
                for call in toolCalls {
                    total += 8
                    if let fn = call["function"] as? [String: Any] {
                        if let name = fn["name"] as? String {
                            total += name.count / 4
                        }
                        if let args = fn["arguments"] as? String {
                            total += args.count / 4
                        }
                    }
                }
            }
        }
        return total
    }

    /// Hysteresis (batch) pruning for the active tool-loop `messages`:
    /// keeps `messages` strictly append-only between cleanup batches so Splash's KV prefix cache
    /// stays valid across turns, only batch-pruning when a high-water mark or token safety valve hits.
    private func pruneOldLoopContext(
        in messages: inout [[String: Any]],
        screenshotTriggerCount: Int = 8,
        keepScreenshots: Int = 2,
        axTriggerCount: Int = 12,
        keepAXTrees: Int = 4,
        tokenSafetyValve: Int = 38_000
    ) {
        var screenshotIndices: [Int] = []
        var axToolIndices: [Int] = []

        for (index, msg) in messages.enumerated() {
            let role = msg["role"] as? String
            if role == "user", let parts = msg["content"] as? [[String: Any]] {
                let hasImage = parts.contains { ($0["type"] as? String) == "image_url" }
                if hasImage {
                    screenshotIndices.append(index)
                }
            } else if role == "tool",
                      (msg["name"] as? String) == "inspect_screen",
                      let content = msg["content"] as? String,
                      content.count > 350 {
                axToolIndices.append(index)
            }
        }

        let beforeScreenshots = screenshotIndices.count
        let beforeAX = axToolIndices.count
        let estTokens = estimatePromptTokens(for: messages)

        let screenshotTriggered = beforeScreenshots >= screenshotTriggerCount
        let axTriggered = beforeAX >= axTriggerCount
        let tokenValveTriggered = estTokens >= tokenSafetyValve

        let shouldPruneScreenshots = screenshotTriggered || (tokenValveTriggered && beforeScreenshots > keepScreenshots)
        let shouldPruneAX = axTriggered || (tokenValveTriggered && beforeAX > keepAXTrees)

        // Stay strictly append-only between batch prune events.
        guard shouldPruneScreenshots || shouldPruneAX else { return }

        var prunedScreenshots = 0
        if shouldPruneScreenshots && beforeScreenshots > keepScreenshots {
            for idx in screenshotIndices.dropLast(keepScreenshots) {
                var replacement = "[Older screenshot pruned to save context]"
                if let parts = messages[idx]["content"] as? [[String: Any]] {
                    for part in parts {
                        if let text = part["text"] as? String,
                           let range = text.range(of: "User request:") {
                            let preservedRequest = String(text[range.lowerBound...])
                            replacement = "[Older screenshot pruned to save context]\n\n\(preservedRequest)"
                            break
                        }
                    }
                }
                messages[idx]["content"] = replacement
                prunedScreenshots += 1
            }
        }

        var prunedAX = 0
        if shouldPruneAX && beforeAX > keepAXTrees {
            for idx in axToolIndices.dropLast(keepAXTrees) {
                messages[idx]["content"] = "[Older inspect_screen tree pruned to save context]"
                prunedAX += 1
            }
        }

        if prunedScreenshots > 0 || prunedAX > 0 {
            let afterScreenshots = beforeScreenshots - prunedScreenshots
            let afterAX = beforeAX - prunedAX
            let postEstTokens = estimatePromptTokens(for: messages)
            var triggers: [String] = []
            if screenshotTriggered { triggers.append("screenshots") }
            if axTriggered { triggers.append("ax") }
            if tokenValveTriggered { triggers.append("token_valve") }
            let triggerLabel = triggers.joined(separator: "+")

            GliderLogger.shared.info(
                "ContextPrune",
                "batch_prune screenshots=\(beforeScreenshots)->\(afterScreenshots) ax=\(beforeAX)->\(afterAX) est_tokens=\(estTokens)->\(postEstTokens) trigger=\(triggerLabel)"
            )
        }
    }

    private func looksLikePseudoToolCallLoop(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("<tool_call>") || trimmed.contains("<function=") || trimmed.contains("```tool_code") {
            return true
        }
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") && trimmed.contains("\"arguments\"") && trimmed.contains("\"name\"") {
            return true
        }
        return false
    }

    private func conciseFallback(from toolSummary: String) -> String {
        if let colonRange = toolSummary.range(of: ": ") {
            let body = String(toolSummary[colonRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                return body.count > 110 ? String(body.prefix(107)) + "…" : body
            }
        }
        return toolSummary
    }

    // MARK: - PRESENT vs PAST Screen & Turn Memory

    private func captureActiveAppSnapshot() async -> ActiveAppSnapshot {
        await MainActor.run { () -> ActiveAppSnapshot in
            let selfPID = getpid()
            let isExcludedApp: (NSRunningApplication) -> Bool = { app in
                if app.processIdentifier == selfPID { return true }
                let bid = (app.bundleIdentifier ?? "").lowercased()
                let name = (app.localizedName ?? "").lowercased()
                return bid.contains("cuadriver") || name == "cuadriver" || name == "cua driver"
            }

            let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []

            var targetApp = NSWorkspace.shared.frontmostApplication
            var resolvedWindowTitle = ""
            if let front = targetApp, isExcludedApp(front) {
                targetApp = nil
                for win in windowList {
                    let layer = (win[kCGWindowLayer as String] as? Int) ?? -1
                    guard layer == 0 else { continue }
                    let ownerPID = (win[kCGWindowOwnerPID as String] as? Int32) ?? -1
                    guard ownerPID > 0, ownerPID != selfPID,
                          let candidate = NSRunningApplication(processIdentifier: ownerPID),
                          candidate.activationPolicy == .regular,
                          !isExcludedApp(candidate) else {
                        continue
                    }
                    targetApp = candidate
                    if let name = win[kCGWindowName as String] as? String {
                        resolvedWindowTitle = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    break
                }
            }

            let appName = targetApp?.localizedName ?? "Unknown"
            let bundleID = targetApp?.bundleIdentifier ?? ""
            var windowTitle = resolvedWindowTitle
            if windowTitle.isEmpty, let pid = targetApp?.processIdentifier {
                for win in windowList {
                    let ownerPID = (win[kCGWindowOwnerPID as String] as? Int32) ?? -1
                    let layer = (win[kCGWindowLayer as String] as? Int) ?? -1
                    if ownerPID == pid && layer == 0 {
                        if let name = win[kCGWindowName as String] as? String,
                           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            windowTitle = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            break
                        }
                    }
                }
            }
            return ActiveAppSnapshot(appName: appName, bundleID: bundleID, windowTitle: windowTitle)
        }
    }

    private func demotePresentScreenState(reason: String) {
        guard let current = presentScreenState else { return }
        let compactSummary = current.summary
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(220)
        let entry = "[PAST - superseded by \(reason)] \(current.appSnapshot.displayLabel) (\(current.source)): \(compactSummary)"
        pastScreenHistory.append(entry)
        if pastScreenHistory.count > maxPastScreenHistory {
            pastScreenHistory.removeFirst(pastScreenHistory.count - maxPastScreenHistory)
        }
        presentScreenState = nil
        GliderLogger.shared.info("PresentState", "Demoted PRESENT -> PAST (\(reason)) for \(current.appSnapshot.displayLabel)")
    }

    private func isMutatingScreenOrAppCall(_ call: PendingToolCall) -> Bool {
        switch call.name {
        case "ui_interact":
            let args = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any]
            if let steps = (args?["steps"] as? [Any]) ?? (args?["batch"] as? [Any]), !steps.isEmpty {
                return true
            }
            let action = ((args?["action"] as? String) ?? "").lowercased()
            let mutating: Set<String> = [
                "batch", "click", "double_click", "type", "press_key", "press_enter", "hotkey",
                "focus_app", "bring_to_front", "launch_app", "quit_app",
                "close_tab", "find_in_finder", "draft_message"
            ]
            return mutating.contains(action)
        case "open_target", "run_applescript":
            return true
        default:
            return false
        }
    }

    private func mutatingActionLabel(for call: PendingToolCall) -> String {
        if call.name == "ui_interact",
           let args = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any] {
            if let steps = (args["steps"] as? [Any]) ?? (args["batch"] as? [Any]), !steps.isEmpty {
                return "ui_interact(batch:\(steps.count) steps)"
            }
            if let action = args["action"] as? String, !action.isEmpty {
                return "ui_interact(\(action))"
            }
        }
        return call.name
    }

    /// Determines whether to auto-refill PRESENT (AX-first via inspect_screen) before round 1.
    private func shouldAutoCapturePresent(for prompt: String) -> Bool {
        guard presentScreenState == nil else { return false }
        let lower = prompt.lowercased()

        // Skip auto-capture on pure canvas drawing or local file requests unless they explicitly reference the screen.
        let isPureCanvasOrFile = lower.range(
            of: #"\b(draw|sketch|diagram|canvas|paint|rename|move file|list files|downloads|desktop folder)\b"#,
            options: .regularExpression
        ) != nil
        let mentionsScreenOrUI = lower.range(
            of: #"\b(screen|window|safari|chrome|browser|page|tab|round|prompt|game|krillion|click|type|press|button|input|field|box|answer|read|see|look|next|try again|submit|enter|right now|on screen|what does it say|what'?s on|describe|annotate|screenshot|highlight|circle)\b"#,
            options: .regularExpression
        ) != nil

        if mentionsScreenOrUI {
            return true
        }
        if presentWasDemotedByAction && !isPureCanvasOrFile {
            return true
        }
        return false
    }

    /// True only when the user explicitly asks to look at, describe, or visually annotate the screen.
    private func promptRequestsVisualScreen(_ prompt: String) -> Bool {
        let lower = prompt.lowercased()
        return lower.range(
            of: #"\b(look at|describe|what do you see|what'?s on (my |the )?screen|what is on (my |the )?screen|annotate|screenshot|visual(ly)?|point at|circle|highlight|draw around|where on (my |the )?screen|read (the )?(image|picture|photo))\b"#,
            options: .regularExpression
        ) != nil
    }

    /// Parses the labeled AX element count returned by `inspect_screen`.
    private func axElementCount(from output: String) -> Int {
        if let regex = try? NSRegularExpression(pattern: #"(\d+)\s+labeled element"#, options: [.caseInsensitive]) {
            let ns = output as NSString
            if let match = regex.firstMatch(in: output, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges >= 2,
               let count = Int(ns.substring(with: match.range(at: 1))) {
                return count
            }
        }
        return output.split(separator: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("#") || trimmed.contains("] \"")
        }.count
    }

    private func detectExecutionModeOverride(in prompt: String) -> ExecutionMode? {
        let bgPattern = #"(?i)\b(in the background|in background|background mode|without stealing focus|don'?t steal focus|do not steal focus|without switching windows?|silently in the background|keep it in the background)\b"#
        let fgPattern = #"(?i)\b(in the foreground|in foreground|foreground mode|bring (?:it |the window |the app )?to (?:the )?front|activate (?:the )?(?:app|window)|switch to (?:it|the window))\b"#
        if prompt.range(of: fgPattern, options: .regularExpression) != nil {
            return .foreground
        }
        if prompt.range(of: bgPattern, options: .regularExpression) != nil {
            return .background
        }
        return nil
    }

    private func buildInitialMessages(
        currentPrompt: String,
        liveApp: ActiveAppSnapshot,
        effectiveExecutionMode: ExecutionMode,
        isExecutionModeOverride: Bool
    ) async -> [[String: Any]] {
        // Keep the system message 100% static across turns so Splash's KV prefix cache
        // reuses the entire tool-schema + base-system-prompt prefix on every request.
        // Dynamic PAST and PRESENT state belongs in the user turn below.
        var pastLines: [String] = []
        var charBudget = maxMemoryChars
        var selectedTurns: [MemoryTurn] = []
        for turn in memoryTurns.reversed() {
            let cost = turn.userPrompt.count + turn.assistantSummary.count + 80
            if charBudget - cost < 0, !selectedTurns.isEmpty {
                break
            }
            charBudget -= cost
            selectedTurns.append(turn)
        }
        for (idx, turn) in selectedTurns.reversed().enumerated() {
            var line = "- Turn \(idx + 1) | User: \"\(turn.userPrompt)\" | Assistant: \"\(turn.assistantSummary)\""
            if !turn.toolHighlights.isEmpty {
                let compactTools = turn.toolHighlights.suffix(3).joined(separator: " ; ")
                line += " | Actions: [\(compactTools)]"
            }
            pastLines.append(line)
        }
        for demoted in pastScreenHistory.suffix(4) {
            pastLines.append("- \(demoted)")
        }
        if !recentArtifacts.isEmpty {
            let artifacts = recentArtifacts.suffix(8).joined(separator: ", ")
            pastLines.append("- Recent files/artifacts: \(artifacts)")
        }

        let pastBlock = "### PAST (earlier turns & superseded screen states — do NOT treat as current)\n"
            + (pastLines.isEmpty ? "- (none)" : pastLines.joined(separator: "\n"))

        // Section 2: PRESENT (live state right now)
        let modeSource = isExecutionModeOverride ? "per-prompt override" : "default setting"
        var presentLines: [String] = [
            "- Frontmost app/window: \(liveApp.displayLabel)",
            "- Execution Mode: \(effectiveExecutionMode.shortLabel) (\(modeSource))"
        ]
        if let canvasLedger = await canvasStateProvider?(), !canvasLedger.isEmpty {
            presentLines.append("- Active Canvas (use `update_canvas` to edit/focus without redrawing):\n\(canvasLedger)")
        }
        if let present = presentScreenState {
            presentLines.append("- Live screen observation (\(present.source)): \(present.summary)")
            if present.visionScreenshot != nil {
                presentLines.append("- Live screenshot is attached to the current user message below.")
            }
        } else {
            presentLines.append("- Live screen observation: EMPTY (no fresh screen observation for the current state yet — call `inspect_screen` FIRST before reading, clicking, typing, or answering about the screen; use `capture_screen_vision` only as a fallback).")
        }

        let presentBlock = "### PRESENT (live state right now)\n" + presentLines.joined(separator: "\n")
        let dynamicContext = "\(pastBlock)\n\n\(presentBlock)"

        var messages: [[String: Any]] = [
            ["role": "system", "content": Self.baseSystemPrompt]
        ]

        if let shot = presentScreenState?.visionScreenshot, !shot.jpegBase64.isEmpty {
            messages.append([
                "role": "user",
                "content": [
                    [
                        "type": "text",
                        "text": "\(dynamicContext)\n\nFallback downscaled screenshot (\(shot.imageWidth)x\(shot.imageHeight)) attached.\n\nTargeting hierarchy:\n1) Prefer inspect_screen -> ui_interact(element_index) for clicks, typing, Calculator, TextEdit, Safari/Chrome controls, and standard web links/buttons.\n2) Use coordinate_space=\"vision_pixels\" ONLY when the target isn't exposed in AX (e.g., canvas games or missing AX elements) or when point_or_draw needs a visual region that AX didn't return.\n\nUser request: \(currentPrompt)"
                    ],
                    [
                        "type": "image_url",
                        "image_url": [
                            "url": "data:image/jpeg;base64,\(shot.jpegBase64)"
                        ]
                    ]
                ]
            ])
        } else {
            messages.append([
                "role": "user",
                "content": "\(dynamicContext)\n\nUser request: \(currentPrompt)"
            ])
        }

        return messages
    }

    private func appendMemoryTurn(userPrompt: String, assistantSummary: String, toolHighlights: [String]) {
        let turn = MemoryTurn(
            userPrompt: String(userPrompt.prefix(400)),
            assistantSummary: String(assistantSummary.prefix(600)),
            toolHighlights: toolHighlights
        )
        memoryTurns.append(turn)
        if memoryTurns.count > maxMemoryTurns {
            memoryTurns.removeFirst(memoryTurns.count - maxMemoryTurns)
        }
    }

    private func recordArtifacts(from toolOutput: String) {
        let pattern = #"(?:~|/Users/[^\s,;:"'()]+)[^\s,;:"'()]*"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let ns = toolOutput as NSString
        let matches = regex.matches(in: toolOutput, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            let path = ns.substring(with: match.range)
                .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]"))
            guard path.count > 2 else { continue }
            if !recentArtifacts.contains(path) {
                recentArtifacts.append(path)
                if recentArtifacts.count > 12 {
                    recentArtifacts.removeFirst()
                }
            }
        }
    }

    // MARK: - HTTP Chat Completions (Backend-Agnostic Parameter Negotiation)

    private struct CompletionMessage {
        let content: String?
        let reasoningContent: String?
        let finishReason: String?
        let toolCalls: [PendingToolCall]
    }

    private func paramCacheKey(modelID: String) -> String {
        "\(configuration.baseURL.absoluteString.lowercased())|\(modelID.lowercased())"
    }

    private func applyAuthHeader(to request: inout URLRequest) {
        let key = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
    }

    private func sendChatCompletion(
        modelID: String,
        messages: [[String: Any]],
        effort: ReasoningEffort,
        allowTools: Bool
    ) async throws -> CompletionMessage {
        let url = configuration.baseURL.appendingPathComponent("chat/completions")
        let cacheKey = paramCacheKey(modelID: modelID)
        let preferredMode = paramModeCache[cacheKey] ?? .openAIReasoningEffort

        let modesToTry: [ReasoningParamMode]
        switch preferredMode {
        case .openAIReasoningEffort:
            modesToTry = [.openAIReasoningEffort, .chatTemplateKwargs, .plainSamplingOnly]
        case .chatTemplateKwargs:
            modesToTry = [.chatTemplateKwargs, .plainSamplingOnly]
        case .plainSamplingOnly:
            modesToTry = [.plainSamplingOnly]
        }

        let timeout = requestTimeout(for: effort)
        let tokenBudget = maxTokens(for: effort)
        let toolsCount = LocalToolExecutor.openAIToolSchemas.count
        let toolChoiceLabel = allowTools ? "auto" : "none"

        var lastError: Error = SplashClientError.invalidResponse("No response from backend")
        for mode in modesToTry {
            let body = buildPayload(
                modelID: modelID,
                messages: messages,
                effort: effort,
                mode: mode,
                allowTools: allowTools
            )
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            applyAuthHeader(to: &request)
            request.timeoutInterval = timeout
            // Use .sortedKeys so Swift's per-process randomized Dictionary hash seed never
            // shuffles tool-schema or message keys between POSTs and invalidates Splash's KV prefix cache.
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

            GliderLogger.shared.info(
                "Backend",
                "POST /chat/completions effort=\(effort.rawValue) mode=\(mode.rawValue) max_tokens=\(tokenBudget) timeout=\(Int(timeout))s tools=\(toolsCount) tool_choice=\(toolChoiceLabel) msgs=\(messages.count)"
            )

            do {
                let (data, response) = try await performRequest(request)
                guard let http = response as? HTTPURLResponse else {
                    GliderLogger.shared.error("Backend", "Non-HTTP response object (effort=\(effort.rawValue), mode=\(mode.rawValue))")
                    throw SplashClientError.invalidResponse("Non-HTTP response")
                }

                // Gracefully step down on HTTP 400 / 422 when a provider rejects reasoning_effort or chat_template_kwargs.
                if (http.statusCode == 400 || http.statusCode == 422), mode != .plainSamplingOnly {
                    let snippet = String(decoding: data.prefix(240), as: UTF8.self)
                    GliderLogger.shared.info("Backend", "HTTP \(http.statusCode) on effort=\(effort.rawValue) mode=\(mode.rawValue), stepping down. Body: \(snippet)")
                    continue
                }

                guard (200...299).contains(http.statusCode) else {
                    let msg = String(decoding: data.prefix(360), as: UTF8.self)
                    GliderLogger.shared.error("Backend", "HTTP \(http.statusCode) (effort=\(effort.rawValue), mode=\(mode.rawValue)): \(msg)")
                    throw SplashClientError.httpError(http.statusCode, msg)
                }

                paramModeCache[cacheKey] = mode
                return try parseCompletionResponse(data)
            } catch let urlErr as URLError {
                if urlErr.code == .cancelled {
                    throw SplashClientError.cancelled
                }
                if urlErr.code == .cannotConnectToHost || urlErr.code == .networkConnectionLost {
                    cachedModelID = nil
                    GliderLogger.shared.error("Backend", "Connection lost (effort=\(effort.rawValue), mode=\(mode.rawValue), code=\(urlErr.code.rawValue)): \(urlErr.localizedDescription)")
                    throw SplashClientError.offline("Server unreachable")
                }
                if urlErr.code == .timedOut {
                    GliderLogger.shared.error("Backend", "Request timed out after \(Int(timeout))s (effort=\(effort.rawValue), mode=\(mode.rawValue), max_tokens=\(tokenBudget))")
                    throw SplashClientError.offline("Request timed out after \(Int(timeout))s")
                }
                GliderLogger.shared.error("Backend", "URLError code=\(urlErr.code.rawValue) (effort=\(effort.rawValue), mode=\(mode.rawValue)): \(urlErr.localizedDescription)")
                lastError = SplashClientError.offline(urlErr.localizedDescription)
                break
            } catch {
                GliderLogger.shared.error("Backend", "Request failed (effort=\(effort.rawValue), mode=\(mode.rawValue)): \(error.localizedDescription)")
                lastError = error
                break
            }
        }

        throw lastError
    }

    private func requestTimeout(for effort: ReasoningEffort) -> TimeInterval {
        switch effort {
        case .off, .low:
            return max(configuration.requestTimeoutSeconds, 90)
        case .medium:
            return max(configuration.requestTimeoutSeconds, 150)
        case .high:
            return max(configuration.requestTimeoutSeconds, 210)
        case .xhigh:
            return max(configuration.requestTimeoutSeconds, 300)
        }
    }

    private func maxTokens(for effort: ReasoningEffort) -> Int {
        switch effort {
        case .off:
            return 4096
        case .low:
            return 4096
        case .medium:
            return 6144
        case .high:
            return 12288
        case .xhigh:
            return 16384
        }
    }

    private func buildPayload(
        modelID: String,
        messages: [[String: Any]],
        effort: ReasoningEffort,
        mode: ReasoningParamMode,
        allowTools: Bool
    ) -> [String: Any] {
        let tokenBudget = maxTokens(for: effort)

        var payload: [String: Any] = [
            "model": modelID,
            "messages": messages,
            "stream": false,
            "max_tokens": tokenBudget,
            "temperature": 0.6,
            "top_p": 0.95
        ]

        // Always pass identical tool schemas across ALL turns (including recovery/wrap-up)
        // so the rendered prompt prefix stays byte-for-byte identical for KV prefix cache reuse.
        payload["tools"] = LocalToolExecutor.openAIToolSchemas
        if allowTools {
            payload["tool_choice"] = "auto"
        } else if mode != .plainSamplingOnly {
            payload["tool_choice"] = "none"
        }

        switch mode {
        case .openAIReasoningEffort:
            payload["reasoning_effort"] = effort.apiValue
        case .chatTemplateKwargs:
            payload["chat_template_kwargs"] = ["enable_thinking": effort != .off]
        case .plainSamplingOnly:
            // Pure standard OpenAI chat-completions payload — compatible with Ollama, LM Studio, and cloud APIs.
            break
        }

        return payload
    }

    private func parseCompletionResponse(_ data: Data) throws -> CompletionMessage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String(decoding: data.prefix(240), as: UTF8.self)
            GliderLogger.shared.error("Backend", "Malformed JSON: \(raw)")
            throw SplashClientError.invalidResponse("Malformed JSON")
        }

        if let errObj = root["error"] as? [String: Any],
           let errMsg = errObj["message"] as? String {
            GliderLogger.shared.error("Backend", "API error payload: \(errMsg)")
            throw SplashClientError.invalidResponse(String(errMsg.prefix(120)))
        }

        guard let choices = root["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            let keys = root.keys.sorted().joined(separator: ",")
            GliderLogger.shared.error("Backend", "Missing choices/message in JSON (keys: \(keys))")
            throw SplashClientError.invalidResponse("Missing choices in response")
        }

        let finishReason = first["finish_reason"] as? String
        let content = message["content"] as? String
        let reasoningContent = (message["reasoning_content"] as? String)
            ?? (message["reasoning"] as? String)

        var parsedCalls: [PendingToolCall] = []
        if let rawCalls = message["tool_calls"] as? [[String: Any]] {
            for item in rawCalls {
                let id = (item["id"] as? String) ?? UUID().uuidString
                if let fn = item["function"] as? [String: Any],
                   let name = fn["name"] as? String {
                    let argsStr: String
                    if let s = fn["arguments"] as? String {
                        argsStr = s
                    } else if let obj = fn["arguments"],
                              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
                        argsStr = String(decoding: d, as: UTF8.self)
                    } else {
                        argsStr = "{}"
                    }
                    parsedCalls.append(PendingToolCall(id: id, name: name, argumentsJSON: argsStr))
                }
            }
        }

        if finishReason == "length" {
            GliderLogger.shared.error(
                "Backend",
                "Response hit token limit (finish_reason=length, tool_calls=\(parsedCalls.count), contentLen=\(content?.count ?? 0), reasoningLen=\(reasoningContent?.count ?? 0))"
            )
        }

        return CompletionMessage(
            content: content,
            reasoningContent: reasoningContent,
            finishReason: finishReason,
            toolCalls: parsedCalls
        )
    }

    private func resolveModelID() async throws -> String {
        let overrideModel = configuration.modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overrideModel.isEmpty {
            cachedModelID = overrideModel
            return overrideModel
        }
        if let cachedModelID, !cachedModelID.isEmpty {
            return cachedModelID
        }
        switch await checkServerStatus() {
        case let .online(modelID):
            return modelID
        case let .offline(reason):
            if reason.lowercased().contains("no model") {
                throw SplashClientError.noModelLoaded
            }
            throw SplashClientError.offline(reason)
        case .unknown, .checking:
            throw SplashClientError.offline("Unavailable")
        }
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let box = activeRequest
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    box.set(nil)
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: SplashClientError.invalidResponse("Empty HTTP body"))
                    }
                }
                box.set(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    // MARK: - Formatting Helpers

    private func friendlyToolLabel(_ call: PendingToolCall) -> String {
        switch call.name {
        case "inspect_screen", "capture_screen_vision": return "Looking at screen…"
        case "point_or_draw", "draw_freeform": return "Drawing…"
        case "update_canvas": return "Updating canvas…"
        case "clear_overlay": return "Clearing drawing…"
        case "ui_interact":
            let args = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any]
            if let steps = (args?["steps"] as? [Any]) ?? (args?["batch"] as? [Any]), !steps.isEmpty {
                return "Running \(steps.count) UI steps…"
            }
            switch (args?["action"] as? String)?.lowercased() {
            case "batch": return "Running UI steps…"
            case "click", "double_click":
                if let q = args?["query"] as? String, !q.isEmpty, q.count <= 20,
                   q.rangeOfCharacter(from: .newlines) == nil, !q.contains("{") {
                    return "Clicking “\(q)”…"
                }
                return "Clicking…"
            case "type", "draft_message": return "Typing…"
            case "press_key": return "Pressing key…"
            case "press_enter": return "Pressing Enter…"
            case "wait", "sleep": return "Waiting…"
            case "focus_app": return "Opening app…"
            case "quit_app": return "Closing app…"
            case "close_tab": return "Closing tab…"
            default: return "Working…"
            }
        case "list_files", "read_file_snippet": return "Reading files…"
        case "open_target": return "Opening…"
        case "edit_photo": return "Editing photo…"
        case "web_search": return "Searching web…"
        case "fetch_webpage": return "Reading webpage…"
        case "run_shell_command": return "Running command…"
        case "render_3d_scene": return "Rendering 3D scene…"
        default: return "Working…"
        }
    }

    private func stripThinkTags(_ text: String) -> String {
        GliderAnswer.clean(text)
    }

    private func splitHeadlineAndDetail(_ text: String) -> (String, String?) {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard let first = lines.first else {
            return (text, nil)
        }

        if lines.count == 1 && first.count <= 95 {
            return (first, nil)
        }

        let headline = first.count > 95 ? String(first.prefix(92)) + "…" : first
        return (headline, text)
    }
}

// Keep explicit final sections even when the model omits a closing tag.
// An ambiguous reasoning-only tail is left to the client's existing recovery request.
enum GliderAnswer {
    static func clean(_ input: String) -> String {
        var visible = ""
        var hidden = ""
        var depth = 0
        var rest = input[...]
        let tag = #"(?i)<\s*/?\s*(?:think(?:ing)?|reasoning|thoughts?|analysis|final(?:_answer)?)\s*>"#
        while let r = rest.range(of: tag, options: .regularExpression) {
            let piece = rest[..<r.lowerBound]
            if depth > 0 { hidden += piece } else { visible += piece }
            let token = rest[r].lowercased()
            if token.contains("final") {
                if !token.contains("/") { depth = 0; hidden = ""; visible += "\n" }
            } else if token.contains("/") {
                if depth == 0 { visible = "" } else { depth -= 1 }
                if depth == 0 { hidden = ""; visible += "\n" }
            } else { depth += 1 }
            rest = rest[r.upperBound...]
        }
        let marker = #"(?im)^[ \t#*]*(?:final(?:\s+(?:answer|response))?|answer|response)[ \t*]*(?::|：|$)[ \t*]*"#
        if depth == 0 { visible += rest }
        else {
            hidden += rest
            if let m = hidden.range(of: marker, options: .regularExpression) {
                visible += "\n" + hidden[m.upperBound...]
            }
        }
        var result = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.range(of: #"(?i)^[#* \t]*(?:reasoning|thoughts?|thinking|analysis|chain of thought|internal (?:reasoning|monologue)|thought process)[ \t*]*(?:[:：]|\n|$)"#, options: .regularExpression) != nil {
            guard let m = result.range(of: marker, options: .regularExpression) else { return "" }
            result = String(result[m.upperBound...])
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
