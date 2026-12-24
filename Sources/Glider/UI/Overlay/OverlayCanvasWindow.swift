import AppKit
import SwiftUI

/// Transparent, full-screen, strictly click-through NSWindow for rendering
/// on-screen highlights, animated drawings (circles, underlines, arrows),
/// AX bounding boxes, and Glider's animated virtual cursor over any app.
@MainActor
final class OverlayCanvasWindow: NSWindow {
    private weak var coordinator: AppCoordinator?
    private var currentScreen: NSScreen?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        let screen = Self.screenContainingCursor() ?? NSScreen.main
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        self.currentScreen = screen

        super.init(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none

        // Sits above normal/full-screen windows, just below the floating assistant pill.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 1)
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]

        let hostingView = NSHostingView(rootView: OverlayCanvasView(coordinator: coordinator))
        hostingView.safeAreaRegions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = hostingView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Temporarily hides Glider's rendition cursor right before a fallback `cua-driver` pointer action
    /// so only the real `cua-driver` cursor appears on screen (zero double-cursor overlap).
    func setAgentCursorSuppressed(_ suppressed: Bool) {
        coordinator?.setAgentCursorSuppressed(suppressed)
    }

    /// Aligns the transparent overlay canvas to whichever display currently holds the mouse cursor.
    func alignToActiveScreen() -> CGRect {
        let screen = Self.screenContainingCursor() ?? NSScreen.main
        currentScreen = screen
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        setFrame(frame, display: true)
        return CGRect(origin: .zero, size: frame.size)
    }

    /// Aligns the overlay canvas to the display containing a macOS global top-left logical point
    /// (AX / Cua Driver / CGWindow coordinate space) and returns the converted local SwiftUI point.
    func convertGlobalTopLeftPointToCanvas(_ globalPoint: CGPoint) -> CGPoint {
        let screen = Self.screenContainingGlobalTopLeftPoint(globalPoint) ?? currentScreen ?? NSScreen.main
        if let screen, screen != currentScreen {
            currentScreen = screen
            setFrame(screen.frame, display: true)
        }
        let targetScreen = screen ?? NSScreen.main
        let primaryHeight = NSScreen.screens.first?.frame.height ?? (targetScreen?.frame.height ?? 900)
        let screenFrame = targetScreen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let screenTopLeftX = screenFrame.minX
        let screenTopLeftY = primaryHeight - screenFrame.maxY
        let localPoint = CGPoint(
            x: globalPoint.x - screenTopLeftX,
            y: globalPoint.y - screenTopLeftY
        )
        GliderLogger.shared.info(
            "CoordMap",
            "overlay global=(\(String(format: "%.1f", globalPoint.x)), \(String(format: "%.1f", globalPoint.y))) screenFrame=(\(Int(screenFrame.minX)), \(Int(screenFrame.minY)), \(Int(screenFrame.width))x\(Int(screenFrame.height))) topLeft=(\(Int(screenTopLeftX)), \(Int(screenTopLeftY))) finalCanvas=(\(String(format: "%.1f", localPoint.x)), \(String(format: "%.1f", localPoint.y)))"
        )
        return localPoint
    }

    /// Aligns the overlay canvas to the display containing a macOS global top-left logical rect
    /// and returns the converted local SwiftUI rect.
    func convertGlobalTopLeftRectToCanvas(_ globalRect: CGRect) -> CGRect {
        let center = CGPoint(x: globalRect.midX, y: globalRect.midY)
        let localCenter = convertGlobalTopLeftPointToCanvas(center)
        return CGRect(
            x: localCenter.x - globalRect.width / 2,
            y: localCenter.y - globalRect.height / 2,
            width: globalRect.width,
            height: globalRect.height
        )
    }

    /// Returns the mouse cursor in top-left SwiftUI coordinates relative to the active overlay screen.
    func cursorLocationInCanvas() -> CGPoint? {
        guard let screen = currentScreen ?? Self.screenContainingCursor() ?? NSScreen.main else {
            return nil
        }
        let mouse = NSEvent.mouseLocation
        let localX = mouse.x - screen.frame.minX
        let localY = screen.frame.maxY - mouse.y
        return CGPoint(x: localX, y: localY)
    }

    func updateVisibility(hasContent: Bool) {
        if hasContent {
            _ = alignToActiveScreen()
            orderFrontRegardless()
            contentView?.needsDisplay = true
        } else {
            orderOut(nil)
        }
    }

    private static func screenContainingCursor() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }

    private static func screenContainingGlobalTopLeftPoint(_ globalPoint: CGPoint) -> NSScreen? {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
        let cocoaPoint = CGPoint(x: globalPoint.x, y: primaryHeight - globalPoint.y)
        return NSScreen.screens.first { NSMouseInRect(cocoaPoint, $0.frame, false) }
    }
}
