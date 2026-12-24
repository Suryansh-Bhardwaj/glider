import AppKit
import ImageIO
import ApplicationServices
import CoreGraphics
import Foundation

/// Errors thrown by `CuaDriverBridge` when Cua Driver is offline or an action cannot be completed.
public enum CuaDriverError: LocalizedError, Sendable {
    case binaryNotFound(String)
    case daemonOffline(String)
    case executionFailed(String)
    case accessibilityDenied
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .binaryNotFound(path):
            return "Cua Driver not found at \(path)"
        case let .daemonOffline(reason):
            return "Cua Driver offline (\(reason))"
        case let .executionFailed(msg):
            return "Cua Driver error: \(msg)"
        case .accessibilityDenied:
            return "Grant Accessibility permission in System Settings to inspect on-screen elements."
        case let .captureFailed(msg):
            return "Screen capture failed: \(msg)"
        }
    }
}

/// Background macOS control bridge powered by the user's existing local Cua Driver
/// (`/Applications/CuaDriver.app/Contents/MacOS/cua-driver`) without moving the physical mouse,
/// stealing focus unnecessarily, or modifying Cua Driver's config/patches.
///
/// 0.6.0 upgrades:
/// - Never falsely blocks on Glider's own `AXIsProcessTrusted()` when Cua Driver is available
/// - Supports recursive AX tree parsing (`elements`, `ax_tree`, `nodes`, `children`) and
///   method aliases (`type`/`type_text`, `key`/`key_press`/`press_key`, `focus_app`/`activate_app`)
/// - Calculator & macOS symbol synonyms (`*`/`times` -> `×`, `=`/`equals`, `/` -> `÷`, `-` -> `−`)
/// - Native `AXUIElementPerformAction(kAXPressAction)` fallback when authorized
/// - Full diagnostic logging to `~/Desktop/Glider/Logs/glider.log`
public actor CuaDriverBridge: AccessibilityBridgeProtocol {
    public static let defaultBinaryPath = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"

    private let binaryPath: String
    private var lastInspection: ScreenInspectionResult?
    private var cursorSuppressionHandler: (@Sendable (Bool) async -> Void)?
    private var executionMode: ExecutionMode = .background
    private var cuaDriverCursorActive = false

    public func setExecutionMode(_ mode: ExecutionMode) async {
        executionMode = mode
    }

    private static let buttonSynonyms: [String: [String]] = [
        "*": ["×", "multiply", "times", "x"],
        "×": ["*", "multiply", "times"],
        "times": ["×", "multiply", "*"],
        "multiply": ["×", "times", "*"],
        "/": ["÷", "divide"],
        "÷": ["/", "divide"],
        "divide": ["÷", "/"],
        "-": ["−", "minus", "subtract"],
        "−": ["-", "minus", "subtract"],
        "minus": ["−", "-", "subtract"],
        "subtract": ["−", "-", "minus"],
        "+": ["plus", "add"],
        "plus": ["+", "add"],
        "add": ["+", "plus"],
        "=": ["equals", "equal", "calculate"],
        "equals": ["=", "equal"],
        "clear": ["ac", "all clear", "c", "clear"],
        "ac": ["all clear", "clear", "c"]
    ]

    public init(binaryPath: String = CuaDriverBridge.defaultBinaryPath) {
        self.binaryPath = Self.resolve(binaryPath)
    }

    nonisolated static func resolve(_ preferred: String = defaultBinaryPath) -> String {
        [preferred, defaultBinaryPath, "/opt/homebrew/bin/cua-driver", "/usr/local/bin/cua-driver"]
            .first { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) } ?? defaultBinaryPath
    }

    nonisolated static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = NSHomeDirectory()
        let directory = URL(fileURLWithPath: resolve()).deletingLastPathComponent().path
        env["PATH"] = directory + ":/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin")
        return env
    }

    nonisolated public func isAccessibilityAuthorized() -> Bool {
        AXIsProcessTrusted()
    }

    public func setCursorSuppressionHandler(_ handler: (@Sendable (Bool) async -> Void)?) async {
        cursorSuppressionHandler = handler
    }

    // MARK: - Live Reachability Check

    public func checkDriverStatus() async -> CuaDriverStatus {
        guard FileManager.default.isExecutableFile(atPath: binaryPath) else {
            return .offline(reason: "CuaDriver.app not installed")
        }

        let versionProbe = await runCLI(["--version"], timeout: 2.5)
        let versionText = versionProbe.stdout
            .components(separatedBy: .newlines)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let probe = await runCLI(["status"], timeout: 3)
        if probe.exitCode == 0 && !probe.stdout.lowercased().contains("not running") {
            return .online(detail: versionText.isEmpty ? "CuaDriver ready" : versionText)
        }

        let isRunning = await MainActor.run {
            NSWorkspace.shared.runningApplications.contains {
                ($0.bundleIdentifier?.lowercased().contains("cua") ?? false)
                    || ($0.localizedName?.lowercased().contains("cua") ?? false)
            }
        }
        if !isRunning {
            return .offline(reason: "CuaDriver.app not running")
        }
        return .offline(reason: "Daemon unreachable")
    }

    // MARK: - AX-First Screen Inspection

    public func inspectWindow(appName: String?, maxElements: Int = 140) async throws -> ScreenInspectionResult {
        // 1. Prefer exact native macOS AXUIElement frames (guaranteed Quartz global top-left
        // logical points directly from WindowServer) whenever Glider has Accessibility permission.
        if AXIsProcessTrusted() {
            let native = await inspectNativeAX(appName: appName, maxElements: maxElements)
            if !native.elements.isEmpty {
                lastInspection = native
                return native
            }
        }

        // 2. Fallback to Cua Driver (works even if Glider itself does not have AX permission).
        if FileManager.default.isExecutableFile(atPath: binaryPath) {
            let targetPID = await Self.resolveLivePID(for: appName)
            guard let targetPID else {
                throw CuaDriverError.executionFailed("No matching window for screen inspection")
            }

            let target = await resolveWindowForPID(targetPID, at: nil, preferredTitle: nil)
            if let target {
                let params: [String: Any] = ["pid": Int(targetPID), "window_id": target.id,
                    "include_screenshot": false, "max_elements": maxElements, "tree_format": "elements", "session": "glider"]

                do {
                    let json = try await callDriver(method: "get_window_state", params: params, timeout: 6.0)
                    if let parsed = parseWindowState(json: json, requestedApp: appName), !parsed.elements.isEmpty {
                        lastInspection = parsed
                        return parsed
                    }
                    GliderLogger.shared.info("CuaDriver", "get_window_state returned 0 elements for \(appName ?? "frontmost") (wid=\(target.id))")
                } catch {
                    GliderLogger.shared.error("CuaDriver", "inspectWindow failed for \(appName ?? "frontmost") (wid=\(target.id)): \(error.localizedDescription)")
                }

                // Fallback: if initial window_id failed or returned empty, re-query list_windows for this pid and retry once with largest/active layer-0 window.
                if let fallbackWin = await queryListWindowsFallback(pid: targetPID), fallbackWin.id != target.id {
                    GliderLogger.shared.info("CuaDriver", "Retrying inspectWindow via list_windows fallback pid=\(targetPID) wid=\(fallbackWin.id)")
                    let retryParams: [String: Any] = ["pid": Int(targetPID), "window_id": fallbackWin.id,
                        "include_screenshot": false, "max_elements": maxElements, "tree_format": "elements", "session": "glider"]
                    if let json = try? await callDriver(method: "get_window_state", params: retryParams, timeout: 6.0),
                       let parsed = parseWindowState(json: json, requestedApp: appName), !parsed.elements.isEmpty {
                        lastInspection = parsed
                        return parsed
                    }
                }
            } else {
                throw CuaDriverError.executionFailed("No matching window for screen inspection (pid=\(targetPID), app=\(appName ?? "frontmost"))")
            }
        }

        throw CuaDriverError.daemonOffline("Neither native Accessibility nor Cua Driver returned AX elements")
    }

    public func findElements(matching query: String, appName: String?) async throws -> [AXElementSnapshot] {
        let inspection = try await inspectWindow(appName: appName, maxElements: 180)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return Array(inspection.elements.prefix(10)) }

        var expandedNeedles: [String] = [needle]
        if let syns = Self.buttonSynonyms[needle] {
            expandedNeedles.append(contentsOf: syns)
        }
        let tokens = needle.split(whereSeparator: { $0.isWhitespace }).map(String.init)

        struct Scored {
            let element: AXElementSnapshot
            let score: Int
            let area: CGFloat
        }

        var matches: [Scored] = []
        for el in inspection.elements {
            guard el.frame.width > 1, el.frame.height > 1 else { continue }
            let titleLower = (el.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let valueLower = (el.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let haystack = "\(titleLower) \(valueLower) \(el.role.lowercased())"

            var score = 0
            if expandedNeedles.contains(titleLower) || expandedNeedles.contains(valueLower) {
                score = 110
            } else if expandedNeedles.contains(where: { !titleLower.isEmpty && titleLower.contains($0) })
                        || expandedNeedles.contains(where: { !valueLower.isEmpty && valueLower.contains($0) }) {
                score = 82
            } else if !tokens.isEmpty && tokens.allSatisfy({ haystack.contains($0) }) {
                score = 60
            } else if tokens.count > 1 && tokens.filter({ haystack.contains($0) }).count >= max(1, tokens.count - 1) {
                score = 35
            }

            // Prefer clickable controls (buttons/menu items) when looking for interactive elements
            if score > 0 && (el.role == "AXButton" || el.role == "AXMenuItem" || el.role == "AXRadioButton") {
                score += 12
            }

            if el.role == "AXWindow" || el.role == "AXScrollArea" || el.role == "AXGroup" {
                score -= 25
            }

            if score > 0 {
                matches.append(Scored(element: el, score: score, area: el.frame.width * el.frame.height))
            }
        }

        matches.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.area < rhs.area
        }

        return Array(matches.prefix(8).map(\.element))
    }

    // MARK: - Background UI Actions (Cua Driver First + Native AX Fallback)

    public func backgroundFocusApp(_ appName: String) async throws -> String {
        let isAlreadyRunning = await MainActor.run { () -> Bool in
            NSWorkspace.shared.runningApplications.contains(where: {
                ($0.localizedName ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
            })
        }

        if executionMode == .background {
            if isAlreadyRunning {
                GliderLogger.shared.info("CuaDriver", "Background mode active: keeping \(appName) targeted without stealing focus.")
                return "Targeted \(appName) in background (focus preserved)"
            }
            let searchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities"]
            for dir in searchDirs {
                let url = URL(fileURLWithPath: dir).appendingPathComponent("\(appName).app")
                if FileManager.default.fileExists(atPath: url.path) {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = false
                    _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                    try? await Task.sleep(for: .milliseconds(350))
                    return "Opened \(appName) in background"
                }
            }
            throw CuaDriverError.executionFailed("Could not open \(appName) in background")
        }

        if FileManager.default.isExecutableFile(atPath: binaryPath) {
            await cursorSuppressionHandler?(true)
            for method in ["focus_app", "activate_app", "open_app"] {
                if let _ = try? await callDriver(method: method, params: ["app": appName, "app_name": appName, "session": "glider"], timeout: 4.5) {
                    return "Focused \(appName) via Cua Driver"
                }
            }
        }

        // Launch or activate cleanly via NSWorkspace (never touches physical cursor)
        let activated = await MainActor.run { () -> Bool in
            if let running = NSWorkspace.shared.runningApplications.first(where: {
                ($0.localizedName ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
            }) {
                return running.activate()
            }
            return false
        }
        if activated {
            return "Focused \(appName)"
        }

        let searchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities"]
        for dir in searchDirs {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(appName).app")
            if FileManager.default.fileExists(atPath: url.path) {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                try? await Task.sleep(for: .milliseconds(350))
                return "Opened \(appName)"
            }
        }

        throw CuaDriverError.executionFailed("Could not focus or open \(appName)")
    }

    public func backgroundClick(
        elementIndex: Int?,
        globalPoint: CGPoint?,
        doubleClick: Bool,
        appName: String?
    ) async throws -> String {
        do {
            try Task.checkCancellation()
            await cursorSuppressionHandler?(true)
            guard let point = globalPoint, point.x.isFinite, point.y.isFinite else {
                throw CuaDriverError.executionFailed("No resolved click point for element \(elementIndex ?? -1)")
            }
            let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let pid: pid_t? = (name.isEmpty || name.lowercased() == "frontmost") ? nil : await Self.resolveLivePID(for: name)
            if !name.isEmpty && name.lowercased() != "frontmost" && pid == nil {
                throw CuaDriverError.executionFailed("Target application unavailable: \(name)")
            }
            try Task.checkCancellation()
            // Prefer cua-driver for ALL clicks (including AX-resolved elements) so cua-driver's purple
            // cursor visibly glides to the target element's center and plays its click animation.
            // Fall back to silent native AXPress only if cua-driver is unavailable or fails.
            guard FileManager.default.isExecutableFile(atPath: binaryPath) else {
                if !doubleClick, AXIsProcessTrusted(), performNativeAXPress(at: point, pid: pid) {
                    return "Pressed via native AX"
                }
                throw CuaDriverError.binaryNotFound(binaryPath)
            }
            // Keep Glider's rendition cursor suppressed while cua-driver owns pointer control.
            await cursorSuppressionHandler?(true)
            let resolvedWindow: (pid: pid_t, id: Int, rect: CGRect)?
            if let hit = Self.window(at: point, pid: pid) {
                resolvedWindow = hit
            } else if let targetPID = pid, let fallback = await resolveWindowForPID(targetPID, at: point, preferredTitle: nil) {
                resolvedWindow = fallback
            } else if let fallbackPID = await Self.resolveLivePID(for: nil),
                      let fallback = await resolveWindowForPID(fallbackPID, at: point, preferredTitle: nil) {
                resolvedWindow = fallback
            } else {
                resolvedWindow = nil
            }
            guard let window = resolvedWindow, window.rect.width > 0, window.rect.height > 0 else {
                throw CuaDriverError.executionFailed("No matching visible window at \(point)")
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("window.png")
            var params: [String: Any] = ["pid": Int(window.pid), "window_id": window.id, "session": "glider"]
            var snapshot = params
            snapshot["include_accessibility_tree"] = false
            snapshot["screenshot_out_file"] = file.path
            snapshot["include_screenshot"] = true
            let state = try await callDriver(method: "get_window_state", params: snapshot, timeout: 6)

            // Verify the specific target window still exists (never re-hit-test with pid=nil, which
            // can falsely match transient tooltips, menus, or CuaDriver's own overlay cursor window).
            let effectiveRect: CGRect
            if let liveRect = Self.windowRect(forWindowID: window.id, pid: window.pid) {
                let maxShift = max(
                    abs(liveRect.minX - window.rect.minX),
                    abs(liveRect.minY - window.rect.minY),
                    abs(liveRect.width - window.rect.width),
                    abs(liveRect.height - window.rect.height)
                )
                if maxShift > 16 {
                    throw CuaDriverError.executionFailed("Target window moved significantly (\(Int(maxShift))pt). Inspect again.")
                }
                effectiveRect = liveRect
            } else {
                effectiveRect = window.rect
            }

            let stateRoot = (state["structuredContent"] as? [String: Any]) ?? (state["result"] as? [String: Any]) ?? state
            let w: Int
            let h: Int
            if let source = CGImageSourceCreateWithURL(file as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
               let pw = props[kCGImagePropertyPixelWidth as String] as? Int,
               let ph = props[kCGImagePropertyPixelHeight as String] as? Int,
               pw > 0, ph > 0 {
                w = pw
                h = ph
            } else if let sw = numberValue(stateRoot["image_width"] ?? stateRoot["screenshot_width"]),
                      let sh = numberValue(stateRoot["image_height"] ?? stateRoot["screenshot_height"]),
                      sw > 0, sh > 0 {
                w = Int(sw.rounded())
                h = Int(sh.rounded())
            } else {
                let scale = await MainActor.run { NSScreen.main?.backingScaleFactor ?? 2.0 }
                w = max(1, Int((effectiveRect.width * scale).rounded()))
                h = max(1, Int((effectiveRect.height * scale).rounded()))
                GliderLogger.shared.info("CoordMap", "window.png unavailable after get_window_state; using logical rect x \(scale)x = (\(w), \(h))")
            }

            let rect = effectiveRect
            let px = max(0, min(w - 1, Int(((point.x - rect.minX) * CGFloat(w) / rect.width).rounded())))
            let py = max(0, min(h - 1, Int(((point.y - rect.minY) * CGFloat(h) / rect.height).rounded())))
            GliderLogger.shared.info(
                "CoordMap",
                "backgroundClick input=(\(String(format: "%.1f", point.x)), \(String(format: "%.1f", point.y))) image=(\(w), \(h)) targetFrame=(\(Int(rect.minX)), \(Int(rect.minY)), \(Int(rect.width))x\(Int(rect.height))) finalWindowPx=(\(px), \(py))"
            )
            params["x"] = px
            params["y"] = py
            params["count"] = doubleClick ? 2 : 1
            params["delivery_mode"] = "background"
            if let capture = (stateRoot["capture_id"] as? String) ?? (state["capture_id"] as? String) {
                params["capture_id"] = capture
            }
            try Task.checkCancellation()

            let targetAppName = name.isEmpty ? nil : name
            var needsForegroundRetry = false
            var retryReason = ""

            do {
                let clickRes = try await callDriver(method: "click", params: params, timeout: 6)
                let clickRoot = (clickRes["structuredContent"] as? [String: Any])
                    ?? (clickRes["result"] as? [String: Any])
                    ?? clickRes
                let effect = (clickRoot["effect"] as? String)?.lowercased() ?? ""
                let route = (clickRoot["route"] as? String)?.lowercased() ?? ""
                let summary = (clickRoot["summary"] as? String)?.lowercased() ?? ""
                let isBrowserTarget = Self.isBrowserAppName(name) || Self.isBrowserPID(window.pid)
                let recommendsForeground = summary.contains("delivery_mode") && summary.contains("foreground")

                if effect == "unverifiable" && (isBrowserTarget || route == "synthetic_events" || recommendsForeground) {
                    needsForegroundRetry = true
                    retryReason = "effect=unverifiable (route=\(route), browser=\(isBrowserTarget))"
                }
            } catch {
                let errText = error.localizedDescription.lowercased()
                if errText.contains("window_not_key") {
                    needsForegroundRetry = true
                    retryReason = "refused with code=window_not_key"
                } else {
                    throw error
                }
            }

            if needsForegroundRetry {
                if executionMode == .foreground {
                    GliderLogger.shared.info(
                        "ClickCoord",
                        "Click \(retryReason); bringing window pid=\(window.pid) wid=\(window.id) to front and retrying with delivery_mode=foreground"
                    )
                    await bringWindowToFront(pid: window.pid, windowID: window.id, appName: targetAppName)
                    // Best-effort hide CuaDriver's overlay cursor during foreground cghidEventTap clicks
                    // so the real warped macOS pointer does not double-stack under Cua's overlay cursor.
                    _ = try? await callDriver(method: "hide_cursor", params: ["session": "glider"], timeout: 1.0)
                    var fgParams = params
                    fgParams["delivery_mode"] = "foreground"
                    fgParams.removeValue(forKey: "capture_id")
                    try Task.checkCancellation()
                    _ = try await callDriver(method: "click", params: fgParams, timeout: 6)
                    return doubleClick
                        ? "Double-clicked target (foreground fallback)"
                        : "Clicked target (foreground fallback)"
                } else {
                    GliderLogger.shared.info(
                        "ClickCoord",
                        "Click \(retryReason); Background mode active — skipping foreground window activation."
                    )
                    if retryReason.contains("window_not_key") {
                        throw CuaDriverError.executionFailed("Window ignored background click (\(retryReason)) while Background mode is active. Switch Execution Mode to Foreground in Settings or ask to run in the foreground.")
                    }
                    return doubleClick
                        ? "Double-clicked target in background (unverifiable; foreground fallback disabled in Background mode)"
                        : "Clicked target in background (unverifiable; foreground fallback disabled in Background mode)"
                }
            }

            return doubleClick ? "Double-clicked target in background" : "Clicked target in background"
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if case CuaDriverError.daemonOffline = error {
                cuaDriverCursorActive = false
            }
            // If cua-driver click failed, fall back to native AXPress for single clicks when trusted.
            if !doubleClick, let point = globalPoint, point.x.isFinite, point.y.isFinite, AXIsProcessTrusted() {
                let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let pid: pid_t? = (name.isEmpty || name.lowercased() == "frontmost") ? nil : await Self.resolveLivePID(for: name)
                if performNativeAXPress(at: point, pid: pid) {
                    GliderLogger.shared.info("AXPress", "Fell back to native AXPress after cua-driver click error: \(error.localizedDescription)")
                    // Never unsuppress Glider's own purple cursor if cua-driver's session cursor is already alive on screen.
                    if cuaDriverCursorActive {
                        return "Pressed via native AX (cua-driver active)"
                    }
                    return "Pressed via native AX"
                }
            }
            GliderLogger.shared.error("ClickCoord", "app=\(appName ?? "frontmost") point=\(String(describing: globalPoint)) failure=\(error)")
            throw error
        }
    }

    private func bringWindowToFront(pid: pid_t, windowID: Int, appName: String?) async {
        if FileManager.default.isExecutableFile(atPath: binaryPath) {
            await cursorSuppressionHandler?(true)
            let params: [String: Any] = [
                "pid": Int(pid),
                "window_id": windowID,
                "session": "glider"
            ]
            if (try? await callDriver(method: "bring_to_front", params: params, timeout: 4.0)) != nil {
                try? await Task.sleep(for: .milliseconds(160))
                return
            }
        }

        let activated = await MainActor.run { () -> Bool in
            if let running = NSRunningApplication(processIdentifier: pid) {
                running.unhide()
                return running.activate()
            }
            return false
        }
        if !activated, let appName, !appName.isEmpty {
            _ = try? await backgroundFocusApp(appName)
        }
        try? await Task.sleep(for: .milliseconds(180))
    }

    private static func isBrowserAppName(_ appName: String) -> Bool {
        let lower = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let browsers = ["safari", "chrome", "arc", "brave", "firefox", "edge", "opera", "vivaldi", "webkit"]
        return browsers.contains { lower.contains($0) }
    }

    private static func isBrowserPID(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return isBrowserAppName(app.localizedName ?? "") || isBrowserAppName(app.bundleIdentifier ?? "")
    }

    private static func normalizeKey(_ key: String) -> String {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch k {
        case "enter": return "return"
        case "esc": return "escape"
        case "backspace": return "delete"
        case "page_up": return "pageup"
        case "page_down": return "pagedown"
        default: return k
        }
    }

    private static func normalizeModifiers(_ modifiers: [String]) -> [String] {
        var out: [String] = []
        for raw in modifiers {
            let m = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let norm: String
            switch m {
            case "command", "cmd", "meta", "super": norm = "cmd"
            case "control", "ctrl": norm = "ctrl"
            case "option", "alt": norm = "alt"
            case "shift": norm = "shift"
            case "fn", "function": norm = "fn"
            default: continue
            }
            if !out.contains(norm) { out.append(norm) }
        }
        return out
    }

    /// Excludes Glider, CuaDriver (whose authorization/overlay helper refuses self-targeting), and
    /// system overlay processes from window hit-testing and frontmost PID resolution.
    private static func isExcludedOwner(pid: pid_t, ownerName: String? = nil) -> Bool {
        if pid == ProcessInfo.processInfo.processIdentifier {
            return true
        }
        if let name = ownerName?.lowercased() {
            if name.contains("cua") || name.contains("glider") || name == "window server" || name == "dock" || name == "control center" || name == "notification center" {
                return true
            }
        }
        if let app = NSRunningApplication(processIdentifier: pid) {
            let bundle = (app.bundleIdentifier ?? "").lowercased()
            let localized = (app.localizedName ?? "").lowercased()
            let exec = (app.executableURL?.lastPathComponent ?? "").lowercased()
            if bundle.contains("cua") || localized.contains("cua") || exec.contains("cua-driver") || exec.contains("cuadriver")
                || bundle.contains("glider") || localized == "glider" {
                return true
            }
        }
        return false
    }

    private static func windowRect(forWindowID windowID: Int, pid: pid_t) -> CGRect? {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for row in rows {
            guard let owner = row[kCGWindowOwnerPID as String] as? Int32,
                  owner == pid,
                  let id = row[kCGWindowNumber as String] as? Int,
                  id == windowID,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width > 0, rect.height > 0 else { continue }
            return rect
        }
        return nil
    }

    private static func resolveLivePID(for appName: String?) async -> pid_t? {
        let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return await MainActor.run { () -> pid_t? in
            if name.isEmpty || name.lowercased() == "frontmost" {
                if let front = NSWorkspace.shared.frontmostApplication,
                   !isExcludedOwner(pid: front.processIdentifier, ownerName: front.localizedName) {
                    return front.processIdentifier
                }
                // Frontmost app is Glider or CuaDriver; fall back to topmost non-excluded regular window.
                let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                for row in rows {
                    guard let owner = row[kCGWindowOwnerPID as String] as? Int32,
                          row[kCGWindowLayer as String] as? Int == 0,
                          (row[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.01,
                          let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                          let rect = CGRect(dictionaryRepresentation: bounds),
                          rect.width >= 50, rect.height >= 50 else { continue }
                    let ownerName = row[kCGWindowOwnerName as String] as? String
                    guard !isExcludedOwner(pid: owner, ownerName: ownerName) else { continue }
                    if NSRunningApplication(processIdentifier: owner)?.activationPolicy == .regular {
                        return owner
                    }
                }
                return nil
            }
            func matches(_ app: NSRunningApplication) -> Bool {
                app.localizedName?.caseInsensitiveCompare(name) == .orderedSame
                    || app.bundleIdentifier?.caseInsensitiveCompare(name) == .orderedSame
            }
            // 1. Prefer the live frontmost app if it matches appName.
            if let front = NSWorkspace.shared.frontmostApplication, matches(front) {
                return front.processIdentifier
            }
            let candidates = NSWorkspace.shared.runningApplications.filter { matches($0) && !$0.isTerminated }
            guard !candidates.isEmpty else { return nil }
            if candidates.count == 1 {
                return candidates[0].processIdentifier
            }
            // 2. Otherwise pick the matching running app that actually owns an on-screen layer-0 window (largest wins).
            let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            let candidatePIDs = Set(candidates.map(\.processIdentifier))
            var bestPID: pid_t?
            var bestArea: CGFloat = 0
            for row in rows {
                guard let owner = row[kCGWindowOwnerPID as String] as? Int32,
                      candidatePIDs.contains(owner),
                      row[kCGWindowLayer as String] as? Int == 0,
                      let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds),
                      rect.width >= 50, rect.height >= 50 else { continue }
                let area = rect.width * rect.height
                if area > bestArea {
                    bestArea = area
                    bestPID = owner
                }
            }
            if let bestPID {
                return bestPID
            }
            // 3. Avoid stale/windowless helper PIDs by preferring regular GUI apps.
            return candidates.first(where: { $0.activationPolicy == .regular })?.processIdentifier
                ?? candidates[0].processIdentifier
        }
    }

    private func resolveTargetWindow(appName: String?) async -> (pid: pid_t, id: Int, rect: CGRect)? {
        guard let pid = await Self.resolveLivePID(for: appName) else { return nil }
        return await resolveWindowForPID(pid, at: nil, preferredTitle: nil)
    }

    private func resolveWindowForPID(
        _ pid: pid_t,
        at point: CGPoint?,
        preferredTitle: String?
    ) async -> (pid: pid_t, id: Int, rect: CGRect)? {
        if let win = Self.window(at: point, pid: pid, preferredTitle: preferredTitle) {
            return win
        }
        // Fallback: re-query Cua Driver's list_windows for this pid and pick the active/largest layer-0 window.
        return await queryListWindowsFallback(pid: pid)
    }

    private func queryListWindowsFallback(pid: pid_t) async -> (pid: pid_t, id: Int, rect: CGRect)? {
        guard FileManager.default.isExecutableFile(atPath: binaryPath) else { return nil }
        let params: [String: Any] = ["pid": Int(pid), "session": "glider"]
        guard let json = try? await callDriver(method: "list_windows", params: params, timeout: 4.0) else {
            GliderLogger.shared.error("CuaDriver", "list_windows fallback failed for pid=\(pid)")
            return nil
        }
        let root = (json["structuredContent"] as? [String: Any]) ?? (json["result"] as? [String: Any]) ?? json
        let rows = (root["windows"] as? [[String: Any]])
            ?? (root["items"] as? [[String: Any]])
            ?? []
        var best: (pid: pid_t, id: Int, rect: CGRect, area: CGFloat, active: Bool)?
        for row in rows {
            let rowPID = (row["pid"] as? Int).map(pid_t.init) ?? pid
            guard rowPID == pid else { continue }
            let layer = (row["layer"] as? Int) ?? 0
            guard layer == 0 else { continue }
            guard let id = (row["window_id"] as? Int) ?? (row["id"] as? Int) else { continue }
            let rect = parseBounds(row["bounds"] ?? row["frame"] ?? row["rect"])
            let area = (rect.width > 0 && rect.height > 0) ? rect.width * rect.height : 0
            let active = (row["is_focused"] as? Bool == true) || (row["focused"] as? Bool == true) || (row["active"] as? Bool == true)
            if let cur = best {
                if (active && !cur.active) || (active == cur.active && area > cur.area) {
                    best = (rowPID, id, rect, area, active)
                }
            } else {
                best = (rowPID, id, rect, area, active)
            }
        }
        if let best {
            GliderLogger.shared.info(
                "CuaDriver",
                "list_windows fallback selected pid=\(best.pid) wid=\(best.id) active=\(best.active) frame=(\(Int(best.rect.minX)), \(Int(best.rect.minY)), \(Int(best.rect.width))x\(Int(best.rect.height)))"
            )
            return (best.pid, best.id, best.rect)
        }
        return nil
    }

    private static func window(
        at point: CGPoint?,
        pid: pid_t?,
        preferredTitle: String? = nil
    ) -> (pid: pid_t, id: Int, rect: CGRect)? {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var candidates: [(pid: pid_t, id: Int, rect: CGRect, title: String, area: CGFloat)] = []
        for row in rows {
            guard let owner = row[kCGWindowOwnerPID as String] as? Int32,
                  pid == nil || owner == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  (row[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.01,
                  let id = row[kCGWindowNumber as String] as? Int,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 50, rect.height >= 50,
                  point.map({ rect.contains($0) }) ?? true else { continue }
            let ownerName = row[kCGWindowOwnerName as String] as? String
            guard !isExcludedOwner(pid: owner, ownerName: ownerName) else { continue }
            let title = (row[kCGWindowName as String] as? String) ?? ""
            candidates.append((owner, id, rect, title, rect.width * rect.height))
        }
        if let preferredTitle, !preferredTitle.isEmpty,
           let exact = candidates.first(where: { $0.title.localizedCaseInsensitiveCompare(preferredTitle) == .orderedSame }) {
            return (exact.pid, exact.id, exact.rect)
        }
        if point != nil {
            // When targeting frontmost (pid == nil), prefer the frontmost non-excluded regular app
            // if it owns a window at point, before falling back to the topmost candidate.
            if pid == nil,
               let frontApp = NSWorkspace.shared.frontmostApplication,
               frontApp.activationPolicy == .regular,
               !isExcludedOwner(pid: frontApp.processIdentifier, ownerName: frontApp.localizedName),
               let frontHit = candidates.first(where: { $0.pid == frontApp.processIdentifier }) {
                return (frontHit.pid, frontHit.id, frontHit.rect)
            }
            if let first = candidates.first {
                return (first.pid, first.id, first.rect)
            }
        }
        guard let largest = candidates.max(by: { $0.area < $1.area }) else { return nil }
        return (largest.pid, largest.id, largest.rect)
    }

    public func backgroundType(text: String, appName: String?, pressEnter: Bool) async throws -> String {
        guard FileManager.default.isExecutableFile(atPath: binaryPath) else {
            throw CuaDriverError.binaryNotFound(binaryPath)
        }
        await cursorSuppressionHandler?(true)

        var params: [String: Any] = [
            "text": text,
            "delivery_mode": "background",
            "session": "glider"
        ]
        let resolvedTarget = await resolveTargetWindow(appName: appName)
        if let target = resolvedTarget {
            params["pid"] = Int(target.pid)
            params["window_id"] = target.id
        } else {
            params["scope"] = "desktop"
        }

        do {
            _ = try await callDriver(method: "type_text", params: params, timeout: 6.0)
            if pressEnter {
                _ = try await backgroundPressKey("return", modifiers: [], appName: appName)
            }
            return "Typed \"\(text)\" in \(appName ?? "frontmost app")"
        } catch {
            let errText = error.localizedDescription.lowercased()
            if executionMode == .foreground, errText.contains("window_not_key"), let target = resolvedTarget {
                GliderLogger.shared.info("CuaDriver", "type_text refused with window_not_key in Foreground mode; activating window pid=\(target.pid) wid=\(target.id) and retrying.")
                await bringWindowToFront(pid: target.pid, windowID: target.id, appName: appName)
                var fgParams = params
                fgParams["delivery_mode"] = "foreground"
                _ = try await callDriver(method: "type_text", params: fgParams, timeout: 6.0)
                if pressEnter {
                    _ = try await backgroundPressKey("return", modifiers: [], appName: appName)
                }
                return "Typed \"\(text)\" in \(appName ?? "frontmost app") (foreground fallback)"
            }
            GliderLogger.shared.error("CuaDriver", "backgroundType(type_text) failed for app=\(appName ?? "frontmost"): \(error.localizedDescription)")
            throw error
        }
    }

    public func backgroundPressKey(_ key: String, modifiers: [String], appName: String?) async throws -> String {
        guard FileManager.default.isExecutableFile(atPath: binaryPath) else {
            throw CuaDriverError.binaryNotFound(binaryPath)
        }
        await cursorSuppressionHandler?(true)

        let normalizedKey = Self.normalizeKey(key)
        let normalizedMods = Self.normalizeModifiers(modifiers)
        let comboDesc = normalizedMods.isEmpty
            ? normalizedKey
            : (normalizedMods.joined(separator: "+") + "+" + normalizedKey)

        let method: String
        var params: [String: Any] = ["session": "glider"]
        let resolvedTarget = await resolveTargetWindow(appName: appName)
        if let target = resolvedTarget {
            params["pid"] = Int(target.pid)
            params["window_id"] = target.id
        } else {
            params["scope"] = "desktop"
        }

        if normalizedMods.isEmpty {
            method = "press_key"
            params["key"] = normalizedKey
            params["delivery_mode"] = "background"
        } else {
            method = "hotkey"
            params["keys"] = normalizedMods + [normalizedKey]
        }

        do {
            _ = try await callDriver(method: method, params: params, timeout: 5.0)
            return "Pressed \(comboDesc) in \(appName ?? "frontmost app")"
        } catch {
            let errText = error.localizedDescription.lowercased()
            if executionMode == .foreground, errText.contains("window_not_key"), let target = resolvedTarget {
                GliderLogger.shared.info("CuaDriver", "\(method) refused with window_not_key in Foreground mode; activating window pid=\(target.pid) wid=\(target.id) and retrying.")
                await bringWindowToFront(pid: target.pid, windowID: target.id, appName: appName)
                var fgParams = params
                if method == "press_key" {
                    fgParams["delivery_mode"] = "foreground"
                }
                _ = try await callDriver(method: method, params: fgParams, timeout: 5.0)
                return "Pressed \(comboDesc) in \(appName ?? "frontmost app") (foreground fallback)"
            }
            GliderLogger.shared.error(
                "CuaDriver",
                "backgroundPressKey(\(method)) failed for \(comboDesc) app=\(appName ?? "frontmost"): \(error.localizedDescription)"
            )
            throw error
        }
    }

    private func postNativeKeyEvent(key: String, modifiers: [String]) -> Bool {
        let keyCodes: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
            "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36,
            "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, "tab": 48, "space": 49, "delete": 51,
            "backspace": 51, "escape": 53, "esc": 53, "left": 123, "right": 124, "down": 125, "up": 126
        ]
        guard let code = keyCodes[key.lowercased()],
              let source = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            return false
        }
        var flags: CGEventFlags = []
        for mod in modifiers.map({ $0.lowercased() }) {
            if mod.contains("command") || mod == "cmd" || mod == "meta" { flags.insert(.maskCommand) }
            if mod.contains("shift") { flags.insert(.maskShift) }
            if mod.contains("option") || mod == "alt" { flags.insert(.maskAlternate) }
            if mod.contains("control") || mod == "ctrl" { flags.insert(.maskControl) }
        }
        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    // MARK: - Native AXPress Fallback (Zero Physical Mouse Movement)

    private func performNativeAXPress(at point: CGPoint, pid: pid_t?) -> Bool {
        let root = pid.map { AXUIElementCreateApplication($0) } ?? AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit)
        GliderLogger.shared.info("AXPress", "hitTest AXError=\(result.rawValue) point=\(point)")
        guard result == .success, var element = hit else { return false }
        for depth in 0..<7 {
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner != getpid(),
                  pid == nil || owner == pid else { return false }
            let role = axString(element, kAXRoleAttribute) ?? "unknown"
            if ["AXWindow", "AXApplication", "AXScrollArea", "AXWebArea"].contains(role) { break }
            let code = AXUIElementPerformAction(element, kAXPressAction as CFString)
            GliderLogger.shared.info("AXPress", "pid=\(owner) depth=\(depth) role=\(role) AXError=\(code.rawValue)")
            if code == .success { return true }
            var parent: CFTypeRef?
            let rc = AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent)
            guard rc == .success, let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                GliderLogger.shared.error("AXPress", "parent AXError=\(rc.rawValue)")
                break
            }
            element = parent as! AXUIElement
        }
        return false
    }

    // MARK: - Downscaled Vision Fallback (<= 1280px JPEG)

    public func captureDownscaledScreen(maxDimension: Int = 1280) async throws -> DownscaledScreenshot {
        let clampedMax = max(640, min(1440, maxDimension))
        let screenMetrics = await MainActor.run { () -> (CGRect, Int, CGFloat) in
            let mouse = NSEvent.mouseLocation
            let active = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
            let primaryHeight = NSScreen.screens.first?.frame.height ?? (active?.frame.height ?? 900)
            let frame = active?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let scale = active?.backingScaleFactor ?? 2.0
            let globalTopLeft = CGRect(
                x: frame.minX,
                y: primaryHeight - frame.maxY,
                width: frame.width,
                height: frame.height
            )
            let displayIndex = (NSScreen.screens.firstIndex(where: { $0 == active }) ?? 0) + 1
            return (globalTopLeft, displayIndex, scale)
        }

        let tmpDir = FileManager.default.temporaryDirectory
        let rawPNG = tmpDir.appendingPathComponent("glider_cap_\(UUID().uuidString).png")
        let scaledJPG = tmpDir.appendingPathComponent("glider_cap_\(UUID().uuidString).jpg")

        defer {
            try? FileManager.default.removeItem(at: rawPNG)
            try? FileManager.default.removeItem(at: scaledJPG)
        }

        let cap = await runProcess(
            executable: "/usr/sbin/screencapture",
            arguments: ["-x", "-D", "\(screenMetrics.1)", rawPNG.path],
            timeout: 5.0
        )
        guard cap.exitCode == 0, FileManager.default.fileExists(atPath: rawPNG.path) else {
            throw CuaDriverError.captureFailed("Check Screen Recording permission in System Settings.")
        }

        let resize = await runProcess(
            executable: "/usr/bin/sips",
            arguments: [
                "-Z", "\(clampedMax)",
                "-s", "format", "jpeg",
                "-s", "formatOptions", "70",
                rawPNG.path,
                "--out", scaledJPG.path
            ],
            timeout: 5.0
        )
        guard resize.exitCode == 0,
              let jpegData = try? Data(contentsOf: scaledJPG),
              let rep = NSBitmapImageRep(data: jpegData) else {
            throw CuaDriverError.captureFailed("Could not downscale screenshot.")
        }

        let b = screenMetrics.0
        GliderLogger.shared.info(
            "VisionCap",
            "Captured display #\(screenMetrics.1) | jpeg=\(rep.pixelsWide)x\(rep.pixelsHigh) scale=\(screenMetrics.2)x globalBounds=(\(Int(b.minX)), \(Int(b.minY)), \(Int(b.width))x\(Int(b.height)))"
        )

        return DownscaledScreenshot(
            jpegBase64: jpegData.base64EncodedString(),
            imageWidth: rep.pixelsWide,
            imageHeight: rep.pixelsHigh,
            globalBounds: b,
            backingScaleFactor: screenMetrics.2
        )
    }

    // MARK: - Coordinate Conversion Helpers (Retina & Nonzero Window Origin Safe)

    public func convertGlobalPointToWindowPixels(
        _ globalPoint: CGPoint,
        inspection: ScreenInspectionResult?
    ) -> CGPoint {
        guard let win = inspection?.windowBounds, win.width > 0, win.height > 0 else {
            return globalPoint
        }
        guard let imgSize = inspection?.screenshotSize, imgSize.width > 0, imgSize.height > 0 else {
            return CGPoint(x: globalPoint.x - win.minX, y: globalPoint.y - win.minY)
        }
        let scaleX = imgSize.width / win.width
        let scaleY = imgSize.height / win.height
        return CGPoint(
            x: (globalPoint.x - win.minX) * scaleX,
            y: (globalPoint.y - win.minY) * scaleY
        )
    }

    // MARK: - Cua Driver CLI Wire Layer

    private func callDriver(
        method: String,
        params: [String: Any],
        timeout: TimeInterval
    ) async throws -> [String: Any] {
        var effectiveParams = params
        if effectiveParams["session"] == nil {
            effectiveParams["session"] = "glider"
        }
        let jsonData = try JSONSerialization.data(withJSONObject: effectiveParams)
        let jsonStr = String(decoding: jsonData, as: UTF8.self)

        var args = ["call", method, jsonStr]
        let env = ProcessInfo.processInfo.environment
        let socket = env["CUA_DRIVER_SOCKET"] ?? NSHomeDirectory() + "/Library/Caches/cua-driver/cua-driver.sock"
        if socket.hasPrefix("/") && FileManager.default.fileExists(atPath: socket) {
            args.insert(contentsOf: ["--socket", socket], at: 1)
        }

        let res = await runCLI(args, timeout: timeout)
        let parsed = parseJSONDictionary(res.stdout)
        let effectStr = (parsed?["effect"] as? String)?.lowercased()
        let refused = parsed?["isError"] as? Bool == true
            || parsed?["is_error"] as? Bool == true
            || parsed?["error"].map { !($0 is NSNull) } == true
            || parsed?["refusal"].map { !($0 is NSNull) } == true
            || parsed?["success"] as? Bool == false
            || effectStr == "refused"

        if method == "click" || method == "type_text" || method == "press_key" || method == "hotkey" || params["screenshot_out_file"] != nil {
            let data = try JSONSerialization.data(withJSONObject: [binaryPath] + args)
            GliderLogger.shared.info(
                "ClickProcess",
                "argv=\(String(decoding: data, as: UTF8.self)) socket=\(args.contains("--socket") ? socket : "CLI default") exit=\(res.exitCode) stdout=\(res.stdout) stderr=\(res.stderr)"
            )
        }

        if refused {
            let fullErr = res.stdout.isEmpty ? res.stderr : res.stdout
            throw CuaDriverError.executionFailed(fullErr)
        }

        if res.exitCode == 0 {
            if let parsed {
                if let err = parsed["error"] as? String, !err.isEmpty {
                    throw CuaDriverError.executionFailed(err)
                }
                if let errDict = parsed["error"] as? [String: Any],
                   let msg = errDict["message"] as? String {
                    throw CuaDriverError.executionFailed(msg)
                }
                if params["session"] != nil {
                    cuaDriverCursorActive = true
                }
                return parsed
            }
            if params["session"] != nil {
                cuaDriverCursorActive = true
            }
            return ["raw": res.stdout]
        }

        let lastError = res.stderr.isEmpty ? res.stdout : res.stderr
        let lower = lastError.lowercased()
        if lower.contains("connection refused") || lower.contains("not running") || lower.contains("socket") {
            cuaDriverCursorActive = false
            throw CuaDriverError.daemonOffline(lastError)
        }
        throw CuaDriverError.executionFailed(lastError)
    }

    private func runCLI(_ arguments: [String], timeout: TimeInterval) async -> (exitCode: Int32, stdout: String, stderr: String) {
        await runProcess(executable: binaryPath, arguments: arguments, timeout: timeout)
    }

    private final class ProcessGate: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let continuation: CheckedContinuation<(exitCode: Int32, stdout: String, stderr: String), Never>
        private var timeoutTask: Task<Void, Never>?

        init(continuation: CheckedContinuation<(exitCode: Int32, stdout: String, stderr: String), Never>) {
            self.continuation = continuation
        }

        func setTimeoutTask(_ task: Task<Void, Never>) {
            lock.lock()
            timeoutTask = task
            lock.unlock()
        }

        func finish(code: Int32, out: String, err: String) {
            lock.lock()
            guard !resumed else {
                lock.unlock()
                return
            }
            resumed = true
            let timer = timeoutTask
            timeoutTask = nil
            lock.unlock()

            timer?.cancel()
            continuation.resume(returning: (code, out, err))
        }
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.environment = Self.environment()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = ProcessGate(continuation: continuation)

                let timer = Task.detached(priority: .utility) {
                    try? await Task.sleep(for: .milliseconds(Int(timeout * 1000)))
                    if !Task.isCancelled {
                        if proc.isRunning { proc.terminate() }
                        gate.finish(code: -1, out: "", err: "Timed out")
                    }
                }
                gate.setTimeoutTask(timer)

                let output = Task.detached { outPipe.fileHandleForReading.readDataToEndOfFile() }
                let errors = Task.detached { errPipe.fileHandleForReading.readDataToEndOfFile() }
                proc.terminationHandler = { ended in
                    Task {
                    let outData = await output.value
                    let errData = await errors.value
                    gate.finish(
                        code: ended.terminationStatus,
                        out: String(decoding: outData, as: UTF8.self),
                        err: String(decoding: errData, as: UTF8.self)
                    )
                    }
                }

                do {
                    try proc.run()
                } catch {
                    outPipe.fileHandleForWriting.closeFile()
                    errPipe.fileHandleForWriting.closeFile()
                    gate.finish(code: -1, out: "", err: error.localizedDescription)
                }
            }
        } onCancel: {
            if proc.isRunning { proc.terminate() }
        }
    }

    // MARK: - JSON & Recursive AX Tree Parsing

    private func parseJSONDictionary(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return nil }
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dict
        }
        if let braceIdx = trimmed.firstIndex(of: "{"),
           let sliceData = String(trimmed[braceIdx...]).data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: sliceData) as? [String: Any] {
            return dict
        }
        return nil
    }

    private func parseWindowState(json: [String: Any], requestedApp: String?) -> ScreenInspectionResult? {
        let root = (json["structuredContent"] as? [String: Any]) ?? (json["result"] as? [String: Any]) ?? json
        var parsedElements: [AXElementSnapshot] = []
        var windowBounds: CGRect?
        var autoIdx = 0

        if let explicitWin = root["window_bounds"] ?? root["window_frame"] {
            let rect = parseBounds(explicitWin)
            if rect.width > 0, rect.height > 0 {
                windowBounds = rect
            }
        }

        func collectNode(_ item: [String: Any]) {
            let role = (item["role"] as? String) ?? "AXUnknown"
            let title = (item["title"] as? String)
                ?? (item["label"] as? String)
                ?? (item["name"] as? String)
                ?? (item["description"] as? String)
            let value = (item["value"] as? String) ?? (item["text"] as? String)
            var frame = parseBounds(item["bounds"] ?? item["frame"] ?? item["rect"] ?? item["bbox"] ?? item["bounding_box"])
            let elementIndex = (item["index"] as? Int) ?? (item["id"] as? Int) ?? autoIdx
            autoIdx += 1

            if role == "AXWindow", windowBounds == nil, frame.width > 0, frame.height > 0 {
                windowBounds = frame
            }

            // Normalize window-relative coordinates into global screen space if needed.
            if role != "AXWindow", let win = windowBounds, (win.minX > 20 || win.minY > 40),
               frame.minX >= 0, frame.minY >= 0, frame.maxX <= win.width + 4, frame.maxY <= win.height + 4,
               (frame.minX < win.minX - 4 || frame.minY < win.minY - 4) {
                frame = frame.offsetBy(dx: win.minX, dy: win.minY)
            }

            if frame.width > 1 && frame.height > 1 {
                parsedElements.append(
                    AXElementSnapshot(
                        id: "cua-\(elementIndex)",
                        index: elementIndex,
                        role: role,
                        title: title,
                        value: value,
                        frame: frame,
                        windowOrigin: windowBounds?.origin
                    )
                )
            }

            if let children = item["children"] as? [[String: Any]] {
                for child in children {
                    collectNode(child)
                }
            }
        }

        if let rawElements = (root["elements"] as? [[String: Any]])
            ?? (root["ax_elements"] as? [[String: Any]])
            ?? (root["nodes"] as? [[String: Any]]) {
            for item in rawElements {
                collectNode(item)
            }
        } else if let tree = (root["ax_tree"] as? [String: Any]) ?? (root["tree"] as? [String: Any]) {
            collectNode(tree)
        }

        var screenshotSize: CGSize?
        if let w = numberValue(root["image_width"]), let h = numberValue(root["image_height"]), w > 0, h > 0 {
            screenshotSize = CGSize(width: w, height: h)
        }

        let appName = (root["app"] as? String)
            ?? (root["app_name"] as? String)
            ?? requestedApp
            ?? "Frontmost App"
        let windowTitle = root["window_title"] as? String

        return ScreenInspectionResult(
            appName: appName,
            windowTitle: windowTitle,
            windowBounds: windowBounds,
            screenshotSize: screenshotSize,
            elements: parsedElements,
            source: "Cua Driver"
        )
    }

    private func parseBounds(_ raw: Any?) -> CGRect {
        if let arr = raw as? [Any], arr.count >= 4,
           let x = numberValue(arr[0]),
           let y = numberValue(arr[1]),
           let w = numberValue(arr[2]),
           let h = numberValue(arr[3]) {
            return CGRect(x: x, y: y, width: w, height: h)
        }
        if let dict = raw as? [String: Any],
           let x = numberValue(dict["x"] ?? dict["left"]),
           let y = numberValue(dict["y"] ?? dict["top"]) {
            if let w = numberValue(dict["width"] ?? dict["w"]),
               let h = numberValue(dict["height"] ?? dict["h"]) {
                return CGRect(x: x, y: y, width: w, height: h)
            }
            if let right = numberValue(dict["right"]),
               let bottom = numberValue(dict["bottom"]),
               right > x, bottom > y {
                return CGRect(x: x, y: y, width: right - x, height: bottom - y)
            }
        }
        return .zero
    }

    private func numberValue(_ any: Any?) -> CGFloat? {
        if let d = any as? Double { return CGFloat(d) }
        if let i = any as? Int { return CGFloat(i) }
        if let n = any as? NSNumber { return CGFloat(n.doubleValue) }
        return nil
    }

    // MARK: - Fast Native macOS AXUIElement Read-Only Fallback

    private func inspectNativeAX(appName: String?, maxElements: Int) async -> ScreenInspectionResult {
        let resolvedPID = await Self.resolveLivePID(for: appName)
        let targetApp: NSRunningApplication? = await MainActor.run {
            if let resolvedPID, let app = NSRunningApplication(processIdentifier: resolvedPID) {
                return app
            }
            return NSWorkspace.shared.frontmostApplication
        }

        guard let targetApp else {
            return ScreenInspectionResult(appName: appName ?? "Unknown", elements: [], source: "Native AX")
        }

        let appElement = AXUIElementCreateApplication(targetApp.processIdentifier)
        var focusedWindowRef: CFTypeRef?
        let rootElement: AXUIElement
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowRef) == .success,
           let focusedWindowRef {
            rootElement = focusedWindowRef as! AXUIElement
        } else {
            rootElement = appElement
        }

        var collected: [AXElementSnapshot] = []
        var windowBounds: CGRect?
        var queue: [(AXUIElement, Int)] = [(rootElement, 0)]
        var cursor = 0

        while cursor < queue.count && collected.count < maxElements {
            let (node, depth) = queue[cursor]
            cursor += 1
            if depth > 12 { continue }

            let role = axString(node, kAXRoleAttribute) ?? "AXUnknown"
            let title = axString(node, kAXTitleAttribute) ?? axString(node, kAXDescriptionAttribute)
            let value = axString(node, kAXValueAttribute)
            let frame = axFrame(node)

            if role == "AXWindow", windowBounds == nil, frame.width > 0, frame.height > 0 {
                windowBounds = frame
            }

            let hasUsefulText = !(title ?? "").isEmpty || !(value ?? "").isEmpty
            let isInteractive = ["AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXMenuItem", "AXLink", "AXTab", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXStaticText"].contains(role)

            if frame.width > 2 && frame.height > 2 && (hasUsefulText || isInteractive) {
                collected.append(
                    AXElementSnapshot(
                        id: "ax-\(collected.count)",
                        index: collected.count,
                        role: role,
                        title: title,
                        value: value.map { String($0.prefix(120)) },
                        frame: frame,
                        windowOrigin: windowBounds?.origin
                    )
                )
            }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children.prefix(64) {
                    queue.append((child, depth + 1))
                }
            }
        }

        return ScreenInspectionResult(
            appName: targetApp.localizedName ?? (appName ?? "Frontmost App"),
            windowTitle: axString(rootElement, kAXTitleAttribute),
            windowBounds: windowBounds,
            screenshotSize: nil,
            elements: collected,
            source: "Native AX"
        )
    }

    private func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let str = value as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func axFrame(_ element: AXUIElement) -> CGRect {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return .zero
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }
}
