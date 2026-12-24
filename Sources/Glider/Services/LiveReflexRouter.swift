import AppKit
import Foundation

/// Deterministic mid-sentence reflex router.
/// Splits streaming partial transcripts on connectors ("and", "then", "also", commas),
/// fires safe reversible actions immediately (apps, websites, media, volume, and
/// zero-model interactive canvas controls including exact named-part zoom/focus),
/// and cleanly returns ONLY the unhandled clauses for model handoff.
public actor LiveReflexRouter: ReflexRouterProtocol {
    private var firedKeys: Set<String> = []
    private var handledClauseIndices: Set<Int> = []
    private var lastReferencedApp: (bundleID: String?, name: String)?

    /// Known quick-open websites.
    private static let knownWebsites: [(aliases: [String], title: String, url: String)] = [
        (["youtube", "you tube"], "YouTube", "https://www.youtube.com"),
        (["github", "git hub"], "GitHub", "https://github.com"),
        (["google"], "Google", "https://www.google.com"),
        (["gmail", "google mail"], "Gmail", "https://mail.google.com"),
        (["google calendar"], "Google Calendar", "https://calendar.google.com"),
        (["google drive", "drive"], "Google Drive", "https://drive.google.com"),
        (["reddit"], "Reddit", "https://www.reddit.com"),
        (["wikipedia", "wiki"], "Wikipedia", "https://www.wikipedia.org"),
        (["chatgpt", "chat gpt"], "ChatGPT", "https://chatgpt.com"),
        (["claude"], "Claude", "https://claude.ai"),
        (["twitter", "x.com"], "X", "https://x.com"),
        (["localhost", "splash"], "Local Splash", "http://127.0.0.1:8000")
    ]

    /// Known macOS applications with canonical bundle identifiers.
    private static let knownApps: [(aliases: [String], name: String, bundleID: String)] = [
        (["terminal"], "Terminal", "com.apple.Terminal"),
        (["finder"], "Finder", "com.apple.finder"),
        (["safari"], "Safari", "com.apple.Safari"),
        (["chrome", "google chrome"], "Google Chrome", "com.google.Chrome"),
        (["notes", "apple notes"], "Notes", "com.apple.Notes"),
        (["messages", "imessage"], "Messages", "com.apple.MobileSMS"),
        (["mail", "apple mail"], "Mail", "com.apple.mail"),
        (["music", "apple music"], "Music", "com.apple.Music"),
        (["spotify"], "Spotify", "com.spotify.client"),
        (["discord"], "Discord", "com.hnc.Discord"),
        (["slack"], "Slack", "com.tinyspeck.slackmacgap"),
        (["calendar"], "Calendar", "com.apple.iCal"),
        (["settings", "system settings", "preferences"], "System Settings", "com.apple.systempreferences"),
        (["activity monitor"], "Activity Monitor", "com.apple.ActivityMonitor"),
        (["calculator"], "Calculator", "com.apple.calculator"),
        (["preview"], "Preview", "com.apple.Preview"),
        (["photos"], "Photos", "com.apple.Photos"),
        (["vscode", "vs code", "visual studio code"], "Visual Studio Code", "com.microsoft.VSCode"),
        (["xcode"], "Xcode", "com.apple.dt.Xcode")
    ]

    /// Recognized top-level domains for spoken domain names ("open notion.so", "open docs.swift.org").
    private static let recognizedTLDs: Set<String> = [
        "com", "org", "net", "io", "so", "ai", "dev", "app", "co", "edu",
        "gov", "me", "tv", "gg", "xyz", "sh", "cc", "us", "uk", "ca", "de", "jp"
    ]

    public init() {}

    public func resetSession() async {
        firedKeys.removeAll()
        handledClauseIndices.removeAll()
    }

    private struct ClauseSegment {
        let text: String
        let trailingSeparator: String
    }

    /// Standalone conversational filler / correction lead-in clauses that should be dropped when they only
    /// preceded a stripped instant reflex (e.g. "All right, can you clear the canvas and instead draw a basketball?",
    /// "Nope, you didn't clear yet. Cleared the drawing from my screen.").
    private static let fillerLeadIns: Set<String> = [
        "all right", "alright", "okay", "ok", "hey", "hey glider", "glider",
        "so", "well", "um", "uh", "now", "please", "actually", "wait",
        "nope", "no", "nah"
    ]

    private func isStandaloneFiller(_ raw: String) -> Bool {
        let norm = raw
            .lowercased()
            .replacingOccurrences(of: "'", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted)
            .joined()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.fillerLeadIns.contains(norm) {
            return true
        }
        if norm.range(
            of: #"^(?:you\s+)?didnt\s+(?:clear|open|launch|bring|focus|show)(?:\s+(?:it|that|yet|the\s+canvas|the\s+drawing|the\s+screen))?(?:\s+(?:up|yet|to\s+the\s+front|to\s+the\s+foreground))?$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        return norm.range(
            of: #"^(?:(?:it|that|this)s?\s+(?:is\s+)?not\s+(?:open|opened|showing|visible|up|in\s+(?:the\s+|my\s+)?(?:front|foreground)|on\s+(?:the\s+|my\s+)?(?:front|foreground|screen))(?:\s+yet)?|(?:it|that|this)s?\s+still\s+(?:in\s+the\s+background|closed|hidden|minimized))$"#,
            options: .regularExpression
        ) != nil
    }

    /// Tracks the most recently mentioned known macOS app across turns so follow-up pronoun
    /// commands like "bring it to the front" or "open it" can resolve "it" deterministically.
    private func recordAppMentions(in transcript: String) {
        let lower = transcript.lowercased()
        var latestMatch: (location: Int, bundleID: String, name: String)?
        for app in Self.knownApps {
            for alias in app.aliases {
                let escaped = NSRegularExpression.escapedPattern(for: alias)
                guard let regex = try? NSRegularExpression(pattern: "\\b\(escaped)\\b", options: [.caseInsensitive]) else {
                    continue
                }
                let matches = regex.matches(in: lower, range: NSRange(location: 0, length: (lower as NSString).length))
                if let last = matches.last {
                    if latestMatch == nil || last.range.location > latestMatch!.location {
                        latestMatch = (last.range.location, app.bundleID, app.name)
                    }
                }
            }
        }
        if let latestMatch {
            lastReferencedApp = (latestMatch.bundleID, latestMatch.name)
        }
    }

    public func evaluate(
        in transcript: String,
        includeTrailingClause: Bool,
        visiblePartNames: [String] = [],
        hasCanvasContent: Bool = false
    ) async -> ReflexEvaluation {
        let trimmedOriginal = transcript
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        recordAppMentions(in: trimmedOriginal)
        let clauses = splitClauses(from: trimmedOriginal)
        guard !clauses.isEmpty else {
            return ReflexEvaluation(matchedActions: [], unhandledRemainder: "")
        }

        let eligibleCount = includeTrailingClause ? clauses.count : max(0, clauses.count - 1)
        var newlyMatched: [ReflexAction] = []

        if eligibleCount > 0 {
            for index in 0..<eligibleCount {
                let clause = clauses[index].text
                guard !clause.isEmpty else { continue }
                if let action = parseClause(
                    clause,
                    clauseIndex: index,
                    visiblePartNames: visiblePartNames,
                    hasCanvasContent: hasCanvasContent
                ) {
                    handledClauseIndices.insert(index)
                    if !firedKeys.contains(action.dedupeKey) {
                        firedKeys.insert(action.dedupeKey)
                        newlyMatched.append(action)
                    }
                }
            }
        }

        let remainder: String
        if !includeTrailingClause {
            remainder = ""
        } else if handledClauseIndices.isEmpty {
            // Zero reflexes fired: preserve the user's exact utterance verbatim without mangling punctuation or grammar.
            remainder = trimmedOriginal
        } else {
            // Strip ONLY handled clauses and stranded filler lead-ins that preceded a handled clause.
            let firstHandledIndex = handledClauseIndices.min() ?? Int.max
            var kept: [ClauseSegment] = []
            for index in 0..<clauses.count {
                let seg = clauses[index]
                guard !seg.text.isEmpty, !handledClauseIndices.contains(index) else { continue }
                if index < firstHandledIndex, isStandaloneFiller(seg.text) {
                    continue
                }
                kept.append(seg)
            }

            var rebuilt = ""
            for (i, seg) in kept.enumerated() {
                if i > 0 {
                    let prevSep = kept[i - 1].trailingSeparator
                    rebuilt += prevSep.isEmpty ? " " : prevSep
                }
                rebuilt += seg.text
            }
            if let lastSep = kept.last?.trailingSeparator.trimmingCharacters(in: .whitespacesAndNewlines),
               lastSep == "?" || lastSep == "!" {
                rebuilt += lastSep
            }
            remainder = rebuilt
                .replacingOccurrences(of: #"^(?:and\s+then|and|then|also|,)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return ReflexEvaluation(
            matchedActions: newlyMatched,
            unhandledRemainder: remainder
        )
    }

    public func execute(_ action: ReflexAction) async throws {
        switch action.commandKind {
        case let .openURL(url):
            _ = await MainActor.run {
                NSWorkspace.shared.open(url)
            }

        case let .launchApp(bundleID, appName):
            try await launchOrActivateApp(bundleIdentifier: bundleID, appName: appName)

        case let .closeApp(bundleID, appName):
            try await terminateApp(bundleIdentifier: bundleID, appName: appName)

        case let .setMuted(muted):
            let script = muted ? "set volume with output muted" : "set volume without output muted"
            try runAppleScript(script)

        case let .adjustVolume(delta):
            let script = """
            set curVol to output volume of (get volume settings)
            set nextVol to curVol + (\(delta))
            if nextVol > 100 then set nextVol to 100
            if nextVol < 0 then set nextVol to 0
            set volume without output muted
            set volume output volume nextVol
            """
            try runAppleScript(script)

        case let .setVolume(percent):
            let clamped = max(0, min(100, percent))
            try runAppleScript("set volume without output muted\nset volume output volume \(clamped)")

        case .mediaPlayPause:
            let script = """
            if application "Spotify" is running then
                tell application "Spotify" to playpause
            else if application "Music" is running then
                tell application "Music" to playpause
            else
                tell application "Music" to playpause
            end if
            """
            try runAppleScript(script)

        case .mediaNextTrack:
            let script = """
            if application "Spotify" is running then
                tell application "Spotify" to next track
            else if application "Music" is running then
                tell application "Music" to next track
            end if
            """
            try runAppleScript(script)

        case .mediaPreviousTrack:
            let script = """
            if application "Spotify" is running then
                tell application "Spotify" to previous track
            else if application "Music" is running then
                tell application "Music" to previous track
            end if
            """
            try runAppleScript(script)

        case .canvasClear, .canvasZoomIn, .canvasZoomOut, .canvasResetZoom,
             .canvasCenter, .canvasUndo, .canvasDimRest, .canvasUndim, .canvasFocusPart, .canvasRemovePart, .custom:
            // Canvas commands are executed synchronously on @MainActor by AppCoordinator.
            break
        }
    }

    // MARK: - Clause Splitting & Parsing

    private func splitClauses(from raw: String) -> [ClauseSegment] {
        let normalized = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }

        // Split on natural multi-action connectors without breaking domain dots (e.g. notion.so).
        let pattern = #"(?i)\s*(?:,\s*(?:and\s+then|then|and|also)?\s*|;\s*|[!?]+\s*|\.\s+|\b(?:and\s+then|then|and|also)\b\s*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [ClauseSegment(text: normalized, trailingSeparator: "")]
        }

        let ns = normalized as NSString
        let range = NSRange(location: 0, length: ns.length)
        let matches = regex.matches(in: normalized, range: range)

        var parts: [ClauseSegment] = []
        var cursor = 0
        for match in matches {
            let sep = ns.substring(with: match.range)
            if match.range.location > cursor {
                let piece = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty {
                    parts.append(ClauseSegment(text: piece, trailingSeparator: sep))
                }
            }
            cursor = match.range.location + match.range.length
        }

        if cursor < ns.length {
            let tail = ns.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                parts.append(ClauseSegment(text: tail, trailingSeparator: ""))
            }
        } else if !matches.isEmpty {
            // Transcript currently ends with a connector (e.g. "open youtube and "),
            // append an empty trailing slot so the preceding clause fires immediately!
            parts.append(ClauseSegment(text: "", trailingSeparator: ""))
        }

        return parts
    }

    private func parseClause(
        _ rawClause: String,
        clauseIndex: Int,
        visiblePartNames: [String],
        hasCanvasContent: Bool
    ) -> ReflexAction? {
        let cleaned = rawClause
            .lowercased()
            .replacingOccurrences(of: #"^(?:hey\s+glider|glider|okay|ok|alright|all\s+right|nope|no|nah|please|can\s+you|could\s+you|go\s+ahead\s+and)\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+please$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,;!?")))

        guard !cleaned.isEmpty else { return nil }

        // 0. Instant zero-model teaching canvas controls (checked first so compound commands like
        //    "clear the drawing and open Discord" or "zoom in on the nucleus and open Notes" fire instantly!)
        if let canvasAction = parseCanvasClause(
            cleaned,
            clauseIndex: clauseIndex,
            visiblePartNames: visiblePartNames,
            hasCanvasContent: hasCanvasContent
        ) {
            return canvasAction
        }

        // 1. Volume controls
        if cleaned == "mute" || cleaned == "mute volume" || cleaned == "mute audio" || cleaned == "mute sound" {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):mute",
                title: "Muted",
                detail: "System output muted",
                commandKind: .setMuted(true)
            )
        }

        if cleaned == "unmute" || cleaned == "unmute volume" || cleaned == "unmute audio" || cleaned == "unmute sound" {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):unmute",
                title: "Unmuted",
                detail: "System output restored",
                commandKind: .setMuted(false)
            )
        }

        if cleaned == "volume up" || cleaned == "turn volume up" || cleaned == "turn up volume" || cleaned == "turn up the volume" || cleaned == "louder" {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):vol_up",
                title: "Volume Up",
                detail: "+15% output volume",
                commandKind: .adjustVolume(deltaPercent: 15)
            )
        }

        if cleaned == "volume down" || cleaned == "turn volume down" || cleaned == "turn down volume" || cleaned == "turn down the volume" || cleaned == "quieter" {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):vol_down",
                title: "Volume Down",
                detail: "-15% output volume",
                commandKind: .adjustVolume(deltaPercent: -15)
            )
        }

        if let volMatch = firstCapture(
            in: cleaned,
            pattern: #"^(?:set\s+)?volume\s+(?:to\s+)?(\d{1,3})\s*%?$"#
        ), let value = Int(volMatch) {
            let clamped = max(0, min(100, value))
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):vol_set_\(clamped)",
                title: "Volume \(clamped)%",
                detail: "Set system output volume",
                commandKind: .setVolume(percent: clamped)
            )
        }

        // 2. Media playback controls
        if ["play music", "pause music", "play pause", "pause", "resume music", "toggle music", "play"].contains(cleaned) {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):media_playpause",
                title: "Play / Pause",
                detail: "Toggled media playback",
                commandKind: .mediaPlayPause
            )
        }

        if ["next track", "next song", "skip song", "skip track"].contains(cleaned) {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):media_next",
                title: "Next Track",
                detail: "Skipped to next track",
                commandKind: .mediaNextTrack
            )
        }

        if ["previous track", "previous song", "last song"].contains(cleaned) {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):media_prev",
                title: "Previous Track",
                detail: "Returned to previous track",
                commandKind: .mediaPreviousTrack
            )
        }

        // 3. Direct search reflexes ("search youtube for ...", "search google for ...")
        if let query = firstCapture(in: cleaned, pattern: #"^search\s+youtube\s+for\s+(.+)$"#),
           let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "https://www.youtube.com/results?search_query=\(encoded)") {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):yt_search:\(query)",
                title: "YouTube Search",
                detail: query,
                commandKind: .openURL(url)
            )
        }

        if let query = firstCapture(in: cleaned, pattern: #"^(?:search\s+google\s+for|google)\s+(.+)$"#),
           let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "https://www.google.com/search?q=\(encoded)") {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):google_search:\(query)",
                title: "Google Search",
                detail: query,
                commandKind: .openURL(url)
            )
        }

        // 4. Open / launch / focus / bring to front website, spoken domain name, or app
        let bringFocusTarget: String? =
            firstCapture(
                in: cleaned,
                pattern: #"^bring\s+(?:the\s+)?(.+?)\s+(?:to\s+(?:the\s+|my\s+)?(?:front|foreground)|into\s+(?:the\s+)?(?:front|foreground|focus)|up)$"#
            )
            ?? firstCapture(
                in: cleaned,
                pattern: #"^(?:bring\s+up|focus(?:\s+on)?|activate)\s+(?:the\s+)?(.+)$"#
            )

        let openLaunchTarget: String? = bringFocusTarget == nil
            ? firstCapture(
                in: cleaned,
                pattern: #"^(?:open(?:\s+up)?|launch|start|show|pull\s+up|switch\s+to|go\s+to)\s+(?:the\s+)?(.+)$"#
            )
            : nil

        if let rawTarget = bringFocusTarget ?? openLaunchTarget {
            let isAppOnlyVerb = (bringFocusTarget != nil)
            let strippedTarget = rawTarget
                .replacingOccurrences(of: #"\s+(?:up|to\s+(?:the\s+|my\s+)?(?:front|foreground)|in\s+front)$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            let target = strippedTarget.isEmpty
                ? rawTarget.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
                : strippedTarget

            if !isAppOnlyVerb {
                // 4a. Known websites
                for site in Self.knownWebsites {
                    if site.aliases.contains(target), let url = URL(string: site.url) {
                        return ReflexAction(
                            dedupeKey: "clause\(clauseIndex):url:\(site.url)",
                            title: site.title,
                            detail: site.url,
                            commandKind: .openURL(url)
                        )
                    }
                }

                // 4b. Spoken domain names (e.g. "notion.so", "x.com", "docs.swift.org", "notion dot so")
                if let (domain, url) = parseSpokenDomain(target) {
                    return ReflexAction(
                        dedupeKey: "clause\(clauseIndex):domain:\(domain)",
                        title: domain,
                        detail: url.absoluteString,
                        commandKind: .openURL(url)
                    )
                }
            }

            // 4c. Pronoun resolution ("bring it to the front", "open it", "focus it")
            if target == "it" || target == "that app" || target == "the app" {
                if let last = lastReferencedApp {
                    return ReflexAction(
                        dedupeKey: "clause\(clauseIndex):app:\(last.bundleID ?? last.name.lowercased())",
                        title: last.name,
                        detail: "Brought to front",
                        commandKind: .launchApp(bundleIdentifier: last.bundleID, appName: last.name)
                    )
                }
                // Unknown pronoun target -> fall through to the model.
                return nil
            }

            // 4d. Known apps
            for app in Self.knownApps {
                if app.aliases.contains(target) {
                    lastReferencedApp = (app.bundleID, app.name)
                    return ReflexAction(
                        dedupeKey: "clause\(clauseIndex):app:\(app.bundleID)",
                        title: app.name,
                        detail: isAppOnlyVerb ? "Brought to front" : "Switched via NSWorkspace",
                        commandKind: .launchApp(bundleIdentifier: app.bundleID, appName: app.name)
                    )
                }
            }

            // 4e. Generic installed app check (safe & reversible)
            if let appURL = findInstalledApp(named: target) {
                let displayName = appURL.deletingPathExtension().lastPathComponent
                lastReferencedApp = (nil, displayName)
                return ReflexAction(
                    dedupeKey: "clause\(clauseIndex):apppath:\(displayName.lowercased())",
                    title: displayName,
                    detail: isAppOnlyVerb ? "Brought to front" : "Launched via NSWorkspace",
                    commandKind: .launchApp(bundleIdentifier: nil, appName: displayName)
                )
            }
        }

        // 5. Instant close / quit macOS application (e.g. "close Safari and open Chrome")
        if let rawCloseTarget = firstCapture(
            in: cleaned,
            pattern: #"^(?:close|quit|exit|shut\s+down)\s+(?:the\s+)?(.+)$"#
        ) {
            let target = rawCloseTarget.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            let nonAppWords: Set<String> = [
                "tab", "this tab", "current tab", "the tab", "window", "this window", "current window",
                "drawing", "canvas", "overlay", "diagram", "sketch", "it", "this", "that", "everything", "all"
            ]
            if !target.isEmpty, !nonAppWords.contains(target), !target.hasSuffix(" tab"), !target.hasSuffix(" window") {
                for app in Self.knownApps {
                    if app.aliases.contains(target) {
                        return ReflexAction(
                            dedupeKey: "clause\(clauseIndex):close_app:\(app.bundleID)",
                            title: "Closed \(app.name)",
                            detail: "Quit via NSRunningApplication",
                            commandKind: .closeApp(bundleIdentifier: app.bundleID, appName: app.name)
                        )
                    }
                }
                if let appURL = findInstalledApp(named: target) {
                    let displayName = appURL.deletingPathExtension().lastPathComponent
                    return ReflexAction(
                        dedupeKey: "clause\(clauseIndex):close_app:\(displayName.lowercased())",
                        title: "Closed \(displayName)",
                        detail: "Quit via NSRunningApplication",
                        commandKind: .closeApp(bundleIdentifier: nil, appName: displayName)
                    )
                }
            }
        }

        return nil
    }

    // MARK: - Zero-Model Canvas Controls & Direct Named-Part Focus

    private func parseCanvasClause(
        _ cleaned: String,
        clauseIndex: Int,
        visiblePartNames: [String],
        hasCanvasContent: Bool
    ) -> ReflexAction? {
        // 1. Named-part removal/hiding ("remove [part]", "delete [part]", "hide [part]", "get rid of [part]")
        //    Checked BEFORE generic clear for annotation nouns so if a diagram literally has a part named "Circle",
        //    only that part is removed. Vague references pass through to the model.
        let normalizedForPart = cleaned
            .replacingOccurrences(of: #"\s+(?:from|off)\s+(?:the\s+|my\s+|this\s+)?screen$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawRemoveTarget = firstCapture(
            in: normalizedForPart,
            pattern: #"^(?:remove|removed|delete|deleted|hide|get\s+rid\s+of|erase|erased|take\s+off)\s+(?:the\s+)?(.+)$"#
        ) {
            let trimmedTarget = rawRemoveTarget.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            let vagueWords: Set<String> = [
                "it", "this", "that", "that piece", "that part", "that one", "that one piece", "that one part",
                "the piece", "the part", "something", "anything", "one"
            ]
            if !trimmedTarget.isEmpty, !vagueWords.contains(trimmedTarget),
               let matchedName = Self.matchVisiblePart(target: trimmedTarget, visiblePartNames: visiblePartNames) {
                return ReflexAction(
                    dedupeKey: "clause\(clauseIndex):canvas_remove:\(matchedName.lowercased())",
                    title: "Removed: \(matchedName)",
                    detail: "Removed part (Undo restores)",
                    commandKind: .canvasRemovePart(partName: matchedName)
                )
            }
        }

        // 1b. Clear / erase drawing or overlay (always instant, even with STT past-tense "cleared" or "from my screen")
        if cleaned.range(
            of: #"^(?:clear(?:ed)?|erased?|wiped?|removed?|deleted?|hide)\s+(?:the\s+|my\s+|this\s+|all\s+)?(?:drawings?|sketch(?:es)?|diagram|canvas|overlay|annotations?|circles?|highlights?|arrows?|reticles?|screen)(?:\s+(?:from|off)\s+(?:the\s+|my\s+|this\s+)?screen)?$"#,
            options: .regularExpression
        ) != nil || cleaned == "clear it" || cleaned == "cleared it" || cleaned == "erase it" || cleaned == "clear screen" || cleaned == "clear the screen" {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):canvas_clear",
                title: "Canvas Cleared",
                detail: "Cleared overlay",
                commandKind: .canvasClear
            )
        }

        // 2. Named part focus/zoom ("zoom in on the nucleus", "enlarge the mitochondria", "make the heart bigger")
        //    Only fires as an instant reflex if the target directly matches a visible part name!
        //    Fuzzy or conceptual requests (e.g. "zoom in on the powerhouse") return nil so they pass to the model.
        let partTarget: String? =
            firstCapture(
                in: cleaned,
                pattern: #"^(?:zoom\s+in\s+on|zoom\s+into|zoom\s+on|zoom\s+to|focus\s+on|focus\s+in\s+on|enlarge|close\s*up\s+(?:on|of)|highlight)\s+(?:the\s+)?(.+)$"#
            )
            ?? firstCapture(
                in: cleaned,
                pattern: #"^make\s+(?:the\s+)?(.+?)\s+(?:bigger|larger)$"#
            )

        if let rawPartTarget = partTarget {
            let trimmedTarget = rawPartTarget.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            let genericCanvasWords: Set<String> = ["it", "this", "that", "drawing", "sketch", "diagram", "canvas", "picture", "screen"]
            if !genericCanvasWords.contains(trimmedTarget) {
                if let matchedName = Self.matchVisiblePart(target: trimmedTarget, visiblePartNames: visiblePartNames) {
                    return ReflexAction(
                        dedupeKey: "clause\(clauseIndex):canvas_focus:\(matchedName.lowercased())",
                        title: "Focused: \(matchedName)",
                        detail: "Zoomed & dimmed rest",
                        commandKind: .canvasFocusPart(partName: matchedName)
                    )
                }
                // Not a direct visible part match -> pass through to the model!
                return nil
            }
        }

        // 3. Whole-canvas zoom in
        if cleaned.range(
            of: #"^(?:zoom\s+in(?:\s+(?:a\s+bit|a\s+little|slightly|more))?|make\s+(?:it|the\s+drawing|the\s+diagram|the\s+canvas|this)\s+(?:bigger|larger)|enlarge\s+(?:it|the\s+drawing|the\s+diagram|the\s+canvas)|scale\s+up|closer)$"#,
            options: .regularExpression
        ) != nil {
            let isSmallStep = cleaned.contains("a bit") || cleaned.contains("a little") || cleaned.contains("slightly")
            let factor = isSmallStep ? 1.2 : 1.35
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):canvas_zoom_in",
                title: "Zoomed In",
                detail: isSmallStep ? "+20% canvas zoom" : "+35% canvas zoom",
                commandKind: .canvasZoomIn(factor: factor)
            )
        }

        // 4. Whole-canvas zoom out
        if cleaned.range(
            of: #"^(?:zoom\s+out(?:\s+(?:a\s+bit|a\s+little|slightly|more))?|make\s+(?:it|the\s+drawing|the\s+diagram|the\s+canvas|this)\s+smaller|shrink\s+(?:it|the\s+drawing|the\s+diagram|the\s+canvas)|scale\s+down|further\s+out)$"#,
            options: .regularExpression
        ) != nil {
            let isSmallStep = cleaned.contains("a bit") || cleaned.contains("a little") || cleaned.contains("slightly")
            let factor = isSmallStep ? 1.2 : 1.35
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):canvas_zoom_out",
                title: "Zoomed Out",
                detail: isSmallStep ? "-20% canvas zoom" : "-35% canvas zoom",
                commandKind: .canvasZoomOut(factor: factor)
            )
        }

        // 5. Reset zoom / view
        if cleaned.range(
            of: #"^(?:reset\s+(?:the\s+)?(?:zoom|view|camera|canvas)|zoom\s+to\s+fit|fit\s+to\s+screen|original\s+size|unzoom|zoom\s+100%?)$"#,
            options: .regularExpression
        ) != nil {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):canvas_reset_zoom",
                title: "Zoom Reset",
                detail: "100% canvas view",
                commandKind: .canvasResetZoom
            )
        }

        // 6. Center canvas
        if cleaned.range(
            of: #"^(?:re?center(?:\s+(?:it|the\s+drawing|the\s+diagram|the\s+canvas|this))?|center\s+(?:it|the\s+drawing|the\s+diagram|the\s+canvas|this))$"#,
            options: .regularExpression
        ) != nil {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):canvas_center",
                title: "Centered",
                detail: "Centered drawing",
                commandKind: .canvasCenter
            )
        }

        // 7. Undo last drawing change
        let explicitDrawingUndo = cleaned.range(
            of: #"^undo\s+(?:the\s+)?(?:last\s+)?(?:drawing(?:\s+change)?|sketch|stroke|canvas(?:\s+change)?)$"#,
            options: .regularExpression
        ) != nil
        let genericUndo = ["undo", "undo that", "undo last", "undo last change", "undo the last change", "step back"].contains(cleaned)
        if explicitDrawingUndo || (genericUndo && hasCanvasContent) {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):canvas_undo",
                title: "Undid Change",
                detail: "Restored previous canvas state",
                commandKind: .canvasUndo
            )
        }

        // 8. Dim the rest / undim
        if cleaned.range(
            of: #"^(?:dim|fade)\s+(?:the\s+)?(?:rest|everything\s+else|other\s+parts|others|background)$"#,
            options: .regularExpression
        ) != nil {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):canvas_dim_rest",
                title: "Dimmed Rest",
                detail: "Dimmed non-focused parts",
                commandKind: .canvasDimRest
            )
        }

        if cleaned.range(
            of: #"^(?:un-?dim(?:\s+(?:everything|all|the\s+rest))?|unfade(?:\s+all)?|show\s+all\s+parts|restore\s+brightness)$"#,
            options: .regularExpression
        ) != nil {
            return ReflexAction(
                dedupeKey: "clause\(clauseIndex):canvas_undim",
                title: "Restored All",
                detail: "Cleared part dimming",
                commandKind: .canvasUndim
            )
        }

        return nil
    }

    /// Directly matches a spoken target against visible named parts on screen.
    /// Returns nil for fuzzy, conceptual, or ambiguous requests so the model can resolve them.
    public static func matchVisiblePart(target: String, visiblePartNames: [String]) -> String? {
        guard !visiblePartNames.isEmpty else { return nil }

        func normalize(_ s: String) -> String {
            s.lowercased()
                .replacingOccurrences(of: #"^(?:the|a|an|my|this|that)\s+"#, with: "", options: .regularExpression)
                .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted)
                .joined(separator: " ")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let normTarget = normalize(target)
        guard !normTarget.isEmpty else { return nil }

        let indexed = visiblePartNames.map { (raw: $0, norm: normalize($0)) }

        // 1. Exact normalized match
        if let exact = indexed.first(where: { $0.norm == normTarget }) {
            return exact.raw
        }

        // 2. Simple plural/singular exact match (e.g. "lung" <-> "lungs")
        let singularTarget = normTarget.hasSuffix("s") && normTarget.count > 3 ? String(normTarget.dropLast()) : normTarget
        if let pluralMatch = indexed.first(where: { item in
            let s = item.norm.hasSuffix("s") && item.norm.count > 3 ? String(item.norm.dropLast()) : item.norm
            return s == singularTarget
        }) {
            return pluralMatch.raw
        }

        // 3. Unambiguous whole-word token containment (e.g. "atrium" -> "Left Atrium" if only one part contains it)
        let targetWords = Set(normTarget.split(separator: " ").map(String.init))
        let wordMatches = indexed.filter { item in
            let partWords = Set(item.norm.split(separator: " ").map(String.init))
            return !targetWords.isEmpty && targetWords.isSubset(of: partWords)
        }
        if wordMatches.count == 1 {
            return wordMatches[0].raw
        }

        return nil
    }

    /// Recognizes explicit domains ("notion.so", "docs.swift.org") or spoken "dot" forms ("notion dot so").
    private func parseSpokenDomain(_ raw: String) -> (String, URL)? {
        var candidate = raw
            .replacingOccurrences(of: #"^https?://"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+dot\s+"#, with: ".", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !candidate.contains(" "), candidate.contains(".") else { return nil }

        if candidate.hasSuffix("/") {
            candidate.removeLast()
        }

        let hostPart = candidate.split(separator: "/").first.map(String.init) ?? candidate
        let labels = hostPart.split(separator: ".").map(String.init)
        guard labels.count >= 2, let tld = labels.last?.lowercased(), Self.recognizedTLDs.contains(tld) else {
            return nil
        }

        let validHostRegex = #"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+$"#
        guard hostPart.range(of: validHostRegex, options: .regularExpression) != nil,
              let url = URL(string: "https://\(candidate)") else {
            return nil
        }

        return (hostPart, url)
    }

    // MARK: - Execution Helpers

    private func launchOrActivateApp(bundleIdentifier: String?, appName: String) async throws {
        let runningMatch: NSRunningApplication? = await MainActor.run { () -> NSRunningApplication? in
            let match = NSWorkspace.shared.runningApplications.first { app in
                if let bundleIdentifier, app.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame {
                    return true
                }
                if let localized = app.localizedName, localized.caseInsensitiveCompare(appName) == .orderedSame {
                    return true
                }
                return false
            }
            if let match {
                match.unhide()
                match.activate(options: [.activateAllWindows])
            }
            return match
        }

        let appURL: URL? = await MainActor.run {
            if let bundleIdentifier,
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
                return url
            }
            return nil
        } ?? findInstalledApp(named: appName)

        guard runningMatch != nil || appURL != nil else {
            throw NSError(
                domain: "LiveReflexRouter",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Could not find \(appName) on this Mac."]
            )
        }

        var openError: Error?
        if let targetURL = appURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do {
                _ = try await NSWorkspace.shared.openApplication(at: targetURL, configuration: config)
            } catch {
                openError = error
            }
        }

        // Verify activation; if the app is still not frontmost (e.g., minimized or on another Space),
        // issue an AppleScript activate so its window reliably comes to the foreground.
        try? await Task.sleep(for: .milliseconds(120))
        let isFrontmost: Bool = await MainActor.run {
            guard let front = NSWorkspace.shared.frontmostApplication else { return false }
            if let bundleIdentifier, front.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame {
                return true
            }
            if let localized = front.localizedName, localized.caseInsensitiveCompare(appName) == .orderedSame {
                return true
            }
            return false
        }

        if !isFrontmost {
            let escaped = appName.replacingOccurrences(of: "\"", with: "\\\"")
            try? runAppleScript("tell application \"\(escaped)\" to activate")
            try? await Task.sleep(for: .milliseconds(120))
        }

        let isRunningNow: Bool = await MainActor.run {
            NSWorkspace.shared.runningApplications.contains { app in
                if let bundleIdentifier, app.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame {
                    return true
                }
                if let localized = app.localizedName, localized.caseInsensitiveCompare(appName) == .orderedSame {
                    return true
                }
                return false
            }
        }

        if !isRunningNow {
            let detail = openError?.localizedDescription ?? "Application did not launch."
            throw NSError(
                domain: "LiveReflexRouter",
                code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Failed to open \(appName): \(detail)"]
            )
        }
    }

    private func terminateApp(bundleIdentifier: String?, appName: String) async throws {
        await MainActor.run {
            let running = NSWorkspace.shared.runningApplications.filter { app in
                if let bundleIdentifier, app.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame {
                    return true
                }
                if let localized = app.localizedName, localized.caseInsensitiveCompare(appName) == .orderedSame {
                    return true
                }
                return false
            }
            for app in running {
                app.terminate()
            }
        }
    }

    private func findInstalledApp(named query: String) -> URL? {
        let cleaned = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 40 else { return nil }

        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            NSHomeDirectory() + "/Applications"
        ]

        let fm = FileManager.default
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let base = String(item.dropLast(4)).lowercased()
                if base == cleaned {
                    return URL(fileURLWithPath: dir).appendingPathComponent(item)
                }
            }
        }
        return nil
    }

    private func runAppleScript(_ source: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }

    private func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1 else {
            return nil
        }
        let captureRange = match.range(at: 1)
        guard captureRange.location != NSNotFound else { return nil }
        return ns.substring(with: captureRange).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
