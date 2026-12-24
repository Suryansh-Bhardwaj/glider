import AppKit
import ApplicationServices
import Foundation

/// Monitors double-Esc both globally (when Accessibility/Input Monitoring is granted)
/// and locally inside Glider, firing an immediate abort callback.
@MainActor
final class GlobalKillSwitch {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var lastEscapeTime: TimeInterval = 0
    private let doubleTapWindow: TimeInterval
    private let onTrigger: @MainActor () -> Void

    init(doubleTapWindow: TimeInterval = 0.45, onTrigger: @escaping @MainActor () -> Void) {
        self.doubleTapWindow = doubleTapWindow
        self.onTrigger = onTrigger
    }

    /// Returns whether macOS Accessibility trust is currently granted for global key monitoring.
    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Opens System Settings directly to Privacy & Security -> Accessibility.
    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func start() {
        stop()

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat else { return }
            let timestamp = event.timestamp
            Task { @MainActor [weak self] in
                self?.registerEscapeTap(at: timestamp)
            }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat else { return event }
            let timestamp = event.timestamp
            Task { @MainActor [weak self] in
                self?.registerEscapeTap(at: timestamp)
            }
            return event
        }
    }

    func stop() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        lastEscapeTime = 0
    }

    private func registerEscapeTap(at timestamp: TimeInterval) {
        let delta = timestamp - lastEscapeTime
        if lastEscapeTime > 0, delta > 0, delta <= doubleTapWindow {
            lastEscapeTime = 0
            onTrigger()
        } else {
            lastEscapeTime = timestamp
        }
    }
}

/// Monitors Double-Tap ⌘ (Left or Right Command) both globally and locally:
/// - Tap ⌘ once quickly, then press and hold ⌘ again within `doubleTapWindow` -> fires `onActivate()` immediately.
/// - Release ⌘ -> fires `onRelease(holdDuration)` immediately with zero silence-timeout wait.
/// Ignores normal Command+key shortcuts (e.g. Cmd+C, Cmd+Tab) and multi-modifier chords.
@MainActor
final class CommandDoubleTapMonitor {
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    private var commandDownAt: TimeInterval?
    private var lastCleanTapUpAt: TimeInterval = 0
    private var chordPolluted = false
    private var isHoldingActive = false
    private var activeStartedAt: TimeInterval = 0

    private let maxFirstTapDuration: TimeInterval
    private let doubleTapWindow: TimeInterval
    private let onActivate: @MainActor () -> Void
    private let onRelease: @MainActor (_ holdDuration: TimeInterval) -> Void

    init(
        maxFirstTapDuration: TimeInterval = 0.36,
        doubleTapWindow: TimeInterval = 0.42,
        onActivate: @escaping @MainActor () -> Void,
        onRelease: @escaping @MainActor (_ holdDuration: TimeInterval) -> Void
    ) {
        self.maxFirstTapDuration = maxFirstTapDuration
        self.doubleTapWindow = doubleTapWindow
        self.onActivate = onActivate
        self.onRelease = onRelease
    }

    func start() {
        stop()

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let ts = event.timestamp
            Task { @MainActor [weak self] in
                self?.handleFlagsChanged(keyCode: keyCode, flags: flags, timestamp: ts)
            }
        }

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let ts = event.timestamp
            MainActor.assumeIsolated {
                self?.handleFlagsChanged(keyCode: keyCode, flags: flags, timestamp: ts)
            }
            return event
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.markKeyChordPressed()
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                self?.markKeyChordPressed()
            }
            // Never swallow keyDown events (so ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z always reach the responder chain).
            return event
        }
    }

    func stop() {
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        commandDownAt = nil
        lastCleanTapUpAt = 0
        chordPolluted = false
        isHoldingActive = false
        activeStartedAt = 0
    }

    private func markKeyChordPressed() {
        if commandDownAt != nil {
            chordPolluted = true
        }
        if !isHoldingActive {
            lastCleanTapUpAt = 0
        }
    }

    private func handleFlagsChanged(keyCode: UInt16, flags: NSEvent.ModifierFlags, timestamp: TimeInterval) {
        let isCommandKey = (keyCode == 55 || keyCode == 54)
        let hasCommand = flags.contains(.command)
        let otherModifiers: NSEvent.ModifierFlags = [.shift, .option, .control]
        let hasOtherModifiers = !flags.intersection(otherModifiers).isEmpty

        if isHoldingActive {
            if !hasCommand {
                let held = max(0, timestamp - activeStartedAt)
                isHoldingActive = false
                activeStartedAt = 0
                commandDownAt = nil
                lastCleanTapUpAt = 0
                chordPolluted = false
                onRelease(held)
            }
            return
        }

        if hasOtherModifiers {
            chordPolluted = true
            commandDownAt = nil
            lastCleanTapUpAt = 0
            return
        }

        guard isCommandKey else { return }

        if hasCommand {
            if commandDownAt == nil {
                let delta = timestamp - lastCleanTapUpAt
                if lastCleanTapUpAt > 0, delta > 0, delta <= doubleTapWindow {
                    isHoldingActive = true
                    activeStartedAt = timestamp
                    commandDownAt = nil
                    lastCleanTapUpAt = 0
                    chordPolluted = false
                    onActivate()
                } else {
                    commandDownAt = timestamp
                    chordPolluted = false
                }
            }
        } else {
            if let downAt = commandDownAt {
                let tapDuration = timestamp - downAt
                if !chordPolluted && tapDuration >= 0 && tapDuration <= maxFirstTapDuration {
                    lastCleanTapUpAt = timestamp
                } else {
                    lastCleanTapUpAt = 0
                }
            }
            commandDownAt = nil
            chordPolluted = false
        }
    }
}
