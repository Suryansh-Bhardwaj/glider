import AppKit
import SwiftUI

/// Non-activating floating NSPanel that spawns top-center below the menu bar/notch,
/// remembers wherever the user drags it, keeps pill width changes evenly centered,
/// and provides vertical room below the pill for compact attached dry-run / response cards.
@MainActor
final class FloatingPillPanel: NSPanel {
    private let panelSize = CGSize(width: 560, height: 376)
    private static let savedOriginXKey = "glider.pillOriginX"
    private static let savedOriginYKey = "glider.pillOriginY"
    private var moveObserver: NSObjectProtocol?
    private var isRestoringPosition = false

    init(coordinator: AppCoordinator) {
        let initialFrame = Self.initialFrame(size: panelSize)
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        animationBehavior = .none

        // Sit cleanly above normal windows and the click-through overlay canvas.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 2)
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]

        let hostingView = NSHostingView(rootView: FloatingPillView(coordinator: coordinator))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = hostingView

        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.persistCurrentOrigin()
            }
        }
    }

    isolated deinit {
        if let moveObserver {
            NotificationCenter.default.removeObserver(moveObserver)
        }
    }

    /// Allows clicking into the pill's text input bar when needed without activating the whole app
    /// or breaking full-screen Spaces (paired with `.nonactivatingPanel` + `becomesKeyOnlyIfNeeded`).
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Because `.nonactivatingPanel` can be key while `NSApp.isActive == false`, macOS does not
    /// always route standard Edit menu key equivalents through `NSApp.mainMenu`. Forward them
    /// explicitly through the first-responder chain so ⌘C/⌘V/⌘X/⌘A/⌘Z/⇧⌘Z always work in pill inputs.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

            if modifiers == .command {
                switch key {
                case "c":
                    if dispatchEditingAction(#selector(NSText.copy(_:))) { return true }
                case "v":
                    if dispatchEditingAction(#selector(NSText.paste(_:))) { return true }
                case "x":
                    if dispatchEditingAction(#selector(NSText.cut(_:))) { return true }
                case "a":
                    if dispatchEditingAction(#selector(NSText.selectAll(_:))) { return true }
                case "z":
                    if dispatchEditingAction(Selector(("undo:"))) { return true }
                    if let undoManager = firstResponder?.undoManager, undoManager.canUndo {
                        undoManager.undo()
                        return true
                    }
                default:
                    break
                }
            } else if modifiers == [.command, .shift], key == "z" {
                if dispatchEditingAction(Selector(("redo:"))) { return true }
                if let undoManager = firstResponder?.undoManager, undoManager.canRedo {
                    undoManager.redo()
                    return true
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func dispatchEditingAction(_ action: Selector) -> Bool {
        if let responder = firstResponder, responder.tryToPerform(action, with: self) {
            return true
        }
        return NSApp.sendAction(action, to: nil, from: self)
    }

    func showAnimated() {
        if !isVisible {
            repositionIfOffscreen()
            alphaValue = 0
            orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.20
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().alphaValue = 1
            }
        } else {
            orderFrontRegardless()
        }
    }

    func hideAnimated() {
        guard isVisible else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                self?.orderOut(nil)
                self?.alphaValue = 1
            }
        }
    }

    /// Clears saved drag position and snaps back to top-center below the menu bar/notch.
    func resetToDefaultPosition() {
        UserDefaults.standard.removeObject(forKey: Self.savedOriginXKey)
        UserDefaults.standard.removeObject(forKey: Self.savedOriginYKey)
        let screen = Self.screenContainingCursor() ?? NSScreen.main
        isRestoringPosition = true
        setFrame(Self.defaultTopCenterFrame(for: screen, size: panelSize), display: true, animate: true)
        isRestoringPosition = false
    }

    private func persistCurrentOrigin() {
        guard !isRestoringPosition, isVisible else { return }
        UserDefaults.standard.set(Double(frame.origin.x), forKey: Self.savedOriginXKey)
        UserDefaults.standard.set(Double(frame.origin.y), forKey: Self.savedOriginYKey)
    }

    private func repositionIfOffscreen() {
        let isOnAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
        if !isOnAnyScreen {
            resetToDefaultPosition()
        }
    }

    private static func initialFrame(size: CGSize) -> CGRect {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: savedOriginXKey) != nil,
           defaults.object(forKey: savedOriginYKey) != nil {
            let savedOrigin = CGPoint(
                x: defaults.double(forKey: savedOriginXKey),
                y: defaults.double(forKey: savedOriginYKey)
            )
            let candidate = CGRect(origin: savedOrigin, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(candidate) }) {
                return candidate
            }
        }
        return defaultTopCenterFrame(for: screenContainingCursor() ?? NSScreen.main, size: size)
    }

    private static func screenContainingCursor() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }

    /// Spawns top-center comfortably below the menu bar and MacBook Pro notch.
    /// Since the pill is top-aligned inside the panel, `maxY - size.height - 14` places the pill
    /// right below the notch while leaving room downward for attached dry-run / response cards.
    private static func defaultTopCenterFrame(for screen: NSScreen?, size: CGSize) -> CGRect {
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let originX = round(visible.midX - size.width / 2)
        let originY = round(visible.maxY - size.height - 14)
        return CGRect(x: originX, y: originY, width: size.width, height: size.height)
    }
}
