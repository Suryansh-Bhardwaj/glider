import CoreGraphics
import Foundation

/// Controls whether Glider keeps automation strictly in the background or allows foreground activation.
public enum ExecutionMode: String, CaseIterable, Identifiable, Equatable, Sendable {
    case background = "background"
    case foreground = "foreground"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .background: return "Background"
        case .foreground: return "Foreground"
        }
    }

    public var summaryDescription: String {
        switch self {
        case .background:
            return "Non-intrusive AX & Cua Driver targeting. Never steals window focus or hijacks your physical mouse and keyboard."
        case .foreground:
            return "Allows activating target windows and using foreground event fallback when apps ignore background synthetic events."
        }
    }
}

/// Live connectivity status of the local Cua Driver daemon / CLI.
public enum CuaDriverStatus: Equatable, Sendable {
    case unknown
    case checking
    case online(detail: String)
    case offline(reason: String)

    public var shortLabel: String {
        switch self {
        case .unknown: return "Not checked"
        case .checking: return "Checking Cua Driver…"
        case let .online(detail): return "Online · \(detail)"
        case let .offline(reason): return "Offline (\(reason))"
        }
    }

    public var isOnline: Bool {
        if case .online = self { return true }
        return false
    }
}

/// Lightweight snapshot of a macOS Accessibility (`AXUIElement`) or Cua Driver node.
/// `frame` is always in macOS global top-left logical points.
public struct AXElementSnapshot: Equatable, Sendable, Identifiable {
    public let id: String
    public let index: Int?
    public let role: String
    public let title: String?
    public let value: String?
    public let frame: CGRect
    public let windowOrigin: CGPoint?
    public let supportedActions: [String]

    public init(
        id: String,
        index: Int? = nil,
        role: String,
        title: String?,
        value: String? = nil,
        frame: CGRect,
        windowOrigin: CGPoint? = nil,
        supportedActions: [String] = []
    ) {
        self.id = id
        self.index = index
        self.role = role
        self.title = title
        self.value = value
        self.frame = frame
        self.windowOrigin = windowOrigin
        self.supportedActions = supportedActions
    }

    public var displayText: String {
        [title, value]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
    }
}

/// Snapshot of a window's AX tree and geometry returned by Cua Driver (or native AX fallback).
public struct ScreenInspectionResult: Equatable, Sendable {
    public let appName: String
    public let windowTitle: String?
    /// Window frame in macOS global top-left logical points.
    public let windowBounds: CGRect?
    /// Pixel dimensions of Cua Driver's window screenshot (for Retina coordinate mapping).
    public let screenshotSize: CGSize?
    public let elements: [AXElementSnapshot]
    public let source: String

    public init(
        appName: String,
        windowTitle: String? = nil,
        windowBounds: CGRect? = nil,
        screenshotSize: CGSize? = nil,
        elements: [AXElementSnapshot],
        source: String
    ) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
        self.screenshotSize = screenshotSize
        self.elements = elements
        self.source = source
    }
}

/// Compact downscaled screenshot payload for vision fallback when AX misses elements.
public struct DownscaledScreenshot: Equatable, Sendable {
    public let jpegBase64: String
    public let imageWidth: Int
    public let imageHeight: Int
    /// Global top-left logical frame of the captured screen region (Quartz/AX coordinate space).
    public let globalBounds: CGRect
    /// Display backing scale factor (e.g. 2.0 on Retina MacBook Pro).
    public let backingScaleFactor: CGFloat

    public init(
        jpegBase64: String,
        imageWidth: Int,
        imageHeight: Int,
        globalBounds: CGRect,
        backingScaleFactor: CGFloat = 2.0
    ) {
        self.jpegBase64 = jpegBase64
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.globalBounds = globalBounds
        self.backingScaleFactor = backingScaleFactor
    }

    /// Maps a point in resized JPEG pixel space (`0...imageWidth`, `0...imageHeight`, top-left origin)
    /// to exact macOS global top-left logical screen points (Quartz/AX space), accounting for
    /// `backingScaleFactor`, downscale ratio, and nonzero display origin.
    public func mapVisionPixelToGlobal(_ pixelPoint: CGPoint) -> CGPoint {
        guard imageWidth > 0, imageHeight > 0 else { return pixelPoint }
        let rawPhysicalWidth = globalBounds.width * backingScaleFactor
        let rawPhysicalHeight = globalBounds.height * backingScaleFactor
        let physicalX = pixelPoint.x * (rawPhysicalWidth / CGFloat(imageWidth))
        let physicalY = pixelPoint.y * (rawPhysicalHeight / CGFloat(imageHeight))
        return CGPoint(
            x: globalBounds.minX + (physicalX / backingScaleFactor),
            y: globalBounds.minY + (physicalY / backingScaleFactor)
        )
    }

    /// Maps a rectangle in resized JPEG pixel space to exact macOS global top-left logical points.
    public func mapVisionRectToGlobal(_ pixelRect: CGRect) -> CGRect {
        let topLeft = mapVisionPixelToGlobal(pixelRect.origin)
        let bottomRight = mapVisionPixelToGlobal(CGPoint(x: pixelRect.maxX, y: pixelRect.maxY))
        return CGRect(
            x: topLeft.x,
            y: topLeft.y,
            width: max(1, bottomRight.x - topLeft.x),
            height: max(1, bottomRight.y - topLeft.y)
        )
    }
}

/// Seam for Milestone 4: Cua Driver-backed background macOS control + Accessibility queries,
/// bounding boxes, coordinate mapping, and downscaled vision fallback.
public protocol AccessibilityBridgeProtocol: Sendable {
    func isAccessibilityAuthorized() -> Bool
    func checkDriverStatus() async -> CuaDriverStatus
    func setExecutionMode(_ mode: ExecutionMode) async
    func setCursorSuppressionHandler(_ handler: (@Sendable (Bool) async -> Void)?) async
    func inspectWindow(appName: String?, maxElements: Int) async throws -> ScreenInspectionResult
    func findElements(matching query: String, appName: String?) async throws -> [AXElementSnapshot]
    func backgroundFocusApp(_ appName: String) async throws -> String
    func backgroundClick(elementIndex: Int?, globalPoint: CGPoint?, doubleClick: Bool, appName: String?) async throws -> String
    func backgroundType(text: String, appName: String?, pressEnter: Bool) async throws -> String
    func backgroundPressKey(_ key: String, modifiers: [String], appName: String?) async throws -> String
    func captureDownscaledScreen(maxDimension: Int) async throws -> DownscaledScreenshot
}

/// Lightweight offline stub for tests.
public struct StubAccessibilityBridge: AccessibilityBridgeProtocol {
    public init() {}

    public func isAccessibilityAuthorized() -> Bool { false }
    public func checkDriverStatus() async -> CuaDriverStatus { .offline(reason: "Stub") }
    public func setExecutionMode(_ mode: ExecutionMode) async {}
    public func setCursorSuppressionHandler(_ handler: (@Sendable (Bool) async -> Void)?) async {}

    public func inspectWindow(appName: String?, maxElements: Int) async throws -> ScreenInspectionResult {
        ScreenInspectionResult(appName: appName ?? "Unknown", elements: [], source: "Stub")
    }

    public func findElements(matching query: String, appName: String?) async throws -> [AXElementSnapshot] { [] }
    public func backgroundFocusApp(_ appName: String) async throws -> String { "Stub focus \(appName)" }
    public func backgroundClick(elementIndex: Int?, globalPoint: CGPoint?, doubleClick: Bool, appName: String?) async throws -> String { "Stub click" }
    public func backgroundType(text: String, appName: String?, pressEnter: Bool) async throws -> String { "Stub type" }
    public func backgroundPressKey(_ key: String, modifiers: [String], appName: String?) async throws -> String { "Stub key" }

    public func captureDownscaledScreen(maxDimension: Int) async throws -> DownscaledScreenshot {
        DownscaledScreenshot(jpegBase64: "", imageWidth: 0, imageHeight: 0, globalBounds: .zero)
    }
}
