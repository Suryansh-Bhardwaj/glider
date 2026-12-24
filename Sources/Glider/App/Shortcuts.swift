import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// Primary global shortcut to toggle the floating Glider assistant pill.
    static let toggleAssistant = Self(
        "toggleAssistant",
        default: .init(.space, modifiers: [.option])
    )

    /// Push-to-interrupt shortcut: immediately stops current speech, cancels any in-flight
    /// model turn, and starts listening for the next command.
    static let pushToInterrupt = Self(
        "pushToInterrupt",
        default: .init(.space, modifiers: [.option, .shift])
    )

    /// Quick trigger to test the transparent click-through screen highlight overlay.
    static let demoHighlight = Self(
        "demoHighlight",
        default: .init(.h, modifiers: [.option, .shift])
    )

    /// Carbon-backed global kill switch fallback (works even before Accessibility permission is granted).
    static let emergencyKillSwitch = Self(
        "emergencyKillSwitch",
        default: .init(.escape, modifiers: [.option, .shift])
    )
}
