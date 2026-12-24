import CoreGraphics
import Foundation

/// Visual style for an on-screen click-through overlay annotation.
public enum HighlightStyle: String, Equatable, Sendable {
    /// Standard target reticle (e.g. AX element focus).
    case target
    /// Fast reversible reflex action highlight.
    case fastAction
    /// Dry-run / confirmation preview region.
    case preview
    /// Subtle informational callout.
    case info
}

/// Visual drawing shape rendered on the HeyClicky / Skydive-style click-through overlay.
public enum AnnotationShape: String, Equatable, Sendable {
    /// Crisp corner-bracket bounding box.
    case reticle
    /// Smooth animated hand-drawn-style circle / ellipse around a target.
    case circle
    /// Smooth animated glowing underline beneath text or a control.
    case underline
    /// Animated pointer arrow curving toward the target.
    case arrow
}

/// Output mode controlling TTS vs. text cards and barge-in behavior.
public enum SpeechOutputMode: String, CaseIterable, Identifiable, Equatable, Sendable {
    case auto = "Auto (Voice + Smart Cards)"
    case voiceOnly = "Voice-Only (Minimal Cards)"
    case textOnly = "Text-Only (No TTS, Instant Barge-In)"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .auto: return "Auto"
        case .voiceOnly: return "Voice-Only"
        case .textOnly: return "Text-Only"
        }
    }

    public var speaksReplies: Bool {
        self != .textOnly
    }
}

/// A single freeform stroke rendered on the click-through overlay canvas.
/// Supports explicit polyline/curve points, SVG path `d` strings, custom colors, widths, and fills.
public struct FreeformStroke: Equatable, Sendable, Identifiable {
    public let id: UUID
    /// Explicit points in overlay-local coordinates (used when `svgPath` is nil).
    public let points: [CGPoint]
    /// Optional SVG path `d` string in overlay-local coordinates (supports M/L/H/V/C/Q/A/Z).
    public let svgPath: String?
    /// Named color ("cyan", "pink", "yellow", "mint", "white", etc.) or hex ("#FF6B9D").
    public let colorSpec: String?
    public let lineWidth: CGFloat
    /// Optional fill color name or hex (fades in smoothly when the stroke finishes).
    public let fillColorSpec: String?
    public let closed: Bool

    public init(
        id: UUID = UUID(),
        points: [CGPoint] = [],
        svgPath: String? = nil,
        colorSpec: String? = nil,
        lineWidth: CGFloat = 3.5,
        fillColorSpec: String? = nil,
        closed: Bool = false
    ) {
        self.id = id
        self.points = points
        self.svgPath = svgPath
        self.colorSpec = colorSpec
        self.lineWidth = lineWidth
        self.fillColorSpec = fillColorSpec
        self.closed = closed
    }

    /// Computes a best-effort bounding box for this stroke in its current coordinate space.
    public var computedBounds: CGRect {
        if !points.isEmpty {
            var minX = points[0].x
            var maxX = points[0].x
            var minY = points[0].y
            var maxY = points[0].y
            for p in points.dropFirst() {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
        }
        if let svg = svgPath, !svg.isEmpty {
            return Self.estimateSVGBounds(svg)
        }
        return .zero
    }

    private static func estimateSVGBounds(_ d: String) -> CGRect {
        let pattern = #"[A-Za-z]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return .zero }
        let ns = d as NSString
        let tokens = regex.matches(in: d, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }

        var pts: [CGPoint] = []
        var idx = 0
        var cmd: Character = "M"
        var cur = CGPoint.zero

        func num() -> CGFloat? {
            guard idx < tokens.count, let v = Double(tokens[idx]) else { return nil }
            idx += 1
            return CGFloat(v)
        }

        while idx < tokens.count {
            let tok = tokens[idx]
            if tok.count == 1, let ch = tok.first, ch.isLetter {
                cmd = ch
                idx += 1
                if ch == "Z" || ch == "z" { continue }
            }
            switch cmd {
            case "M", "L", "T":
                if let x = num(), let y = num() { cur = CGPoint(x: x, y: y); pts.append(cur) } else { idx += 1 }
            case "m", "l", "t":
                if let dx = num(), let dy = num() { cur = CGPoint(x: cur.x + dx, y: cur.y + dy); pts.append(cur) } else { idx += 1 }
            case "H":
                if let x = num() { cur.x = x; pts.append(cur) } else { idx += 1 }
            case "h":
                if let dx = num() { cur.x += dx; pts.append(cur) } else { idx += 1 }
            case "V":
                if let y = num() { cur.y = y; pts.append(cur) } else { idx += 1 }
            case "v":
                if let dy = num() { cur.y += dy; pts.append(cur) } else { idx += 1 }
            case "Q", "S":
                if let x1 = num(), let y1 = num(), let x = num(), let y = num() {
                    pts.append(CGPoint(x: x1, y: y1)); cur = CGPoint(x: x, y: y); pts.append(cur)
                } else { idx += 1 }
            case "q", "s":
                if let x1 = num(), let y1 = num(), let x = num(), let y = num() {
                    pts.append(CGPoint(x: cur.x + x1, y: cur.y + y1)); cur = CGPoint(x: cur.x + x, y: cur.y + y); pts.append(cur)
                } else { idx += 1 }
            case "C":
                if let x1 = num(), let y1 = num(), let x2 = num(), let y2 = num(), let x = num(), let y = num() {
                    pts.append(CGPoint(x: x1, y: y1)); pts.append(CGPoint(x: x2, y: y2)); cur = CGPoint(x: x, y: y); pts.append(cur)
                } else { idx += 1 }
            case "c":
                if let x1 = num(), let y1 = num(), let x2 = num(), let y2 = num(), let x = num(), let y = num() {
                    pts.append(CGPoint(x: cur.x + x1, y: cur.y + y1)); pts.append(CGPoint(x: cur.x + x2, y: cur.y + y2)); cur = CGPoint(x: cur.x + x, y: cur.y + y); pts.append(cur)
                } else { idx += 1 }
            case "A", "a":
                if let _ = num(), let _ = num(), let _ = num(), let _ = num(), let _ = num(), let x = num(), let y = num() {
                    cur = (cmd == "a") ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                    pts.append(cur)
                } else { idx += 1 }
            default:
                idx += 1
            }
        }

        guard let first = pts.first else { return .zero }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in pts.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
    }

    /// Estimates draw duration (matching `FreeformDrawingView` pacing) and start/end points
    /// so multi-batch drawing queues can chain animation start times and cursor entry glides seamlessly.
    public func estimateTiming() -> (duration: TimeInterval, startPoint: CGPoint?, endPoint: CGPoint?) {
        let pts: [CGPoint]
        if !points.isEmpty {
            pts = points
        } else if let svg = svgPath, !svg.isEmpty {
            pts = Self.extractSVGVertices(svg)
        } else {
            pts = []
        }

        guard let first = pts.first else {
            return (duration: 0.20, startPoint: nil, endPoint: nil)
        }
        var length: CGFloat = 0
        for i in 1..<pts.count {
            length += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        if closed, let last = pts.last, pts.count > 1 {
            length += hypot(first.x - last.x, first.y - last.y)
        }
        let duration = min(0.85, max(0.20, Double(length) / 540.0))
        let endPt = closed ? first : (pts.last ?? first)
        return (duration: duration, startPoint: first, endPoint: endPt)
    }

    private static func extractSVGVertices(_ d: String) -> [CGPoint] {
        let pattern = #"[A-Za-z]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = d as NSString
        let tokens = regex.matches(in: d, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }

        var pts: [CGPoint] = []
        var idx = 0
        var cmd: Character = "M"
        var cur = CGPoint.zero
        var subpathStart = CGPoint.zero

        func num() -> CGFloat? {
            guard idx < tokens.count, let v = Double(tokens[idx]) else { return nil }
            idx += 1
            return CGFloat(v)
        }

        while idx < tokens.count {
            let tok = tokens[idx]
            if tok.count == 1, let ch = tok.first, ch.isLetter {
                cmd = ch
                idx += 1
                if ch == "Z" || ch == "z" {
                    cur = subpathStart
                    pts.append(cur)
                    continue
                }
            }
            switch cmd {
            case "M":
                if let x = num(), let y = num() {
                    cur = CGPoint(x: x, y: y); subpathStart = cur; pts.append(cur); cmd = "L"
                } else { idx += 1 }
            case "m":
                if let dx = num(), let dy = num() {
                    cur = CGPoint(x: cur.x + dx, y: cur.y + dy); subpathStart = cur; pts.append(cur); cmd = "l"
                } else { idx += 1 }
            case "L", "T":
                if let x = num(), let y = num() { cur = CGPoint(x: x, y: y); pts.append(cur) } else { idx += 1 }
            case "l", "t":
                if let dx = num(), let dy = num() { cur = CGPoint(x: cur.x + dx, y: cur.y + dy); pts.append(cur) } else { idx += 1 }
            case "H":
                if let x = num() { cur.x = x; pts.append(cur) } else { idx += 1 }
            case "h":
                if let dx = num() { cur.x += dx; pts.append(cur) } else { idx += 1 }
            case "V":
                if let y = num() { cur.y = y; pts.append(cur) } else { idx += 1 }
            case "v":
                if let dy = num() { cur.y += dy; pts.append(cur) } else { idx += 1 }
            case "Q", "S":
                if let x1 = num(), let y1 = num(), let x = num(), let y = num() {
                    pts.append(CGPoint(x: (cur.x + x1 + x) / 3, y: (cur.y + y1 + y) / 3))
                    cur = CGPoint(x: x, y: y); pts.append(cur)
                } else { idx += 1 }
            case "q", "s":
                if let x1 = num(), let y1 = num(), let x = num(), let y = num() {
                    let abs1 = CGPoint(x: cur.x + x1, y: cur.y + y1)
                    let absEnd = CGPoint(x: cur.x + x, y: cur.y + y)
                    pts.append(CGPoint(x: (cur.x + abs1.x + absEnd.x) / 3, y: (cur.y + abs1.y + absEnd.y) / 3))
                    cur = absEnd; pts.append(cur)
                } else { idx += 1 }
            case "C":
                if let x1 = num(), let y1 = num(), let x2 = num(), let y2 = num(), let x = num(), let y = num() {
                    pts.append(CGPoint(x: (cur.x + x1 + x2 + x) / 4, y: (cur.y + y1 + y2 + y) / 4))
                    cur = CGPoint(x: x, y: y); pts.append(cur)
                } else { idx += 1 }
            case "c":
                if let x1 = num(), let y1 = num(), let x2 = num(), let y2 = num(), let x = num(), let y = num() {
                    let absEnd = CGPoint(x: cur.x + x, y: cur.y + y)
                    pts.append(CGPoint(x: (cur.x * 3 + x1 + x2 + absEnd.x) / 4, y: (cur.y * 3 + y1 + y2 + absEnd.y) / 4))
                    cur = absEnd; pts.append(cur)
                } else { idx += 1 }
            case "A", "a":
                if let _ = num(), let _ = num(), let _ = num(), let _ = num(), let _ = num(), let x = num(), let y = num() {
                    cur = (cmd == "a") ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                    pts.append(cur)
                } else { idx += 1 }
            default:
                idx += 1
            }
        }
        return pts
    }
}

/// An inline text annotation rendered alongside freeform strokes on the overlay canvas.
public struct FreeformTextLabel: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let text: String
    /// Position in overlay-local coordinates.
    public let position: CGPoint
    public let colorSpec: String?
    public let fontSize: CGFloat

    public init(
        id: UUID = UUID(),
        text: String,
        position: CGPoint,
        colorSpec: String? = nil,
        fontSize: CGFloat = 14
    ) {
        self.id = id
        self.text = text
        self.position = position
        self.colorSpec = colorSpec
        self.fontSize = fontSize
    }
}

/// A named, independently editable part of an interactive teaching diagram.
/// Supports smooth per-part zooming, dimming, resizing, recoloring, and repositioning
/// without redrawing the rest of the diagram.
public struct DrawingPart: Equatable, Sendable, Identifiable {
    public static let entryGlideDuration: TimeInterval = 0.22
    public static let strokeLiftPause: TimeInterval = 0.14

    public let id: String
    public var name: String
    public var strokes: [FreeformStroke]
    public var labels: [FreeformTextLabel]
    public var scale: CGFloat
    public var offset: CGSize
    public var opacity: Double
    /// Wall-clock start time for this part's live stroke animation (chained across batches).
    public var animationStartDate: Date
    /// Optional previous batch end point so the cursor glides smoothly into this part's first stroke.
    public var entryPoint: CGPoint?

    public init(
        id: String = UUID().uuidString,
        name: String,
        strokes: [FreeformStroke],
        labels: [FreeformTextLabel] = [],
        scale: CGFloat = 1.0,
        offset: CGSize = .zero,
        opacity: Double = 1.0,
        animationStartDate: Date = Date(),
        entryPoint: CGPoint? = nil
    ) {
        self.id = id
        self.name = name
        self.strokes = strokes
        self.labels = labels
        self.scale = scale
        self.offset = offset
        self.opacity = opacity
        self.animationStartDate = animationStartDate
        self.entryPoint = entryPoint
    }

    /// Bounding box of this part's geometry (including its per-part offset and scale).
    public var computedBounds: CGRect {
        var rect = CGRect.null
        for stroke in strokes {
            let b = stroke.computedBounds
            if !b.isEmpty && b != .zero {
                rect = rect.union(b)
            }
        }
        for label in labels {
            let lb = CGRect(x: label.position.x - 24, y: label.position.y - 12, width: 48, height: 24)
            rect = rect.union(lb)
        }
        guard !rect.isNull else { return .zero }
        let cx = rect.midX + offset.width
        let cy = rect.midY + offset.height
        let w = max(24, rect.width * scale)
        let h = max(24, rect.height * scale)
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    /// Normalized slug helper for matching part IDs and spoken part names.
    public static func slug(from name: String) -> String {
        let lower = name.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        return lower.isEmpty ? UUID().uuidString : lower
    }
}

/// Interactive camera state for the click-through teaching canvas.
/// Offset is applied BEFORE scale around canvas center so centering any point `P`
/// is simply `offset = screenCenter - P` regardless of zoom level.
public struct CanvasCameraState: Equatable, Sendable {
    public var scale: CGFloat
    public var offset: CGSize
    public var focusedPartID: String?
    public var dimNonFocusedParts: Bool

    public init(
        scale: CGFloat = 1.0,
        offset: CGSize = .zero,
        focusedPartID: String? = nil,
        dimNonFocusedParts: Bool = false
    ) {
        self.scale = scale
        self.offset = offset
        self.focusedPartID = focusedPartID
        self.dimNonFocusedParts = dimNonFocusedParts
    }

    public static let identity = CanvasCameraState()
}

/// Snapshot used by the canvas undo stack to restore prior drawing & camera state instantaneously.
public struct CanvasSnapshot: Equatable, Sendable {
    public let drawings: [FreeformDrawing]
    public let highlights: [OverlayHighlight]
    public let camera: CanvasCameraState

    public init(
        drawings: [FreeformDrawing],
        highlights: [OverlayHighlight],
        camera: CanvasCameraState
    ) {
        self.drawings = drawings
        self.highlights = highlights
        self.camera = camera
    }
}

/// A complete multi-part freeform sketch, diagram, or visual annotation rendered live
/// stroke-by-stroke with Glider's bubbly cursor tracing every path at 60 fps.
public struct FreeformDrawing: Equatable, Sendable, Identifiable {
    public let id: UUID
    public var title: String?
    public var bounds: CGRect
    public var parts: [DrawingPart]
    public let animateCursorAlongPath: Bool

    public init(
        id: UUID = UUID(),
        title: String? = nil,
        bounds: CGRect,
        parts: [DrawingPart],
        animateCursorAlongPath: Bool = true
    ) {
        self.id = id
        self.title = title
        self.bounds = bounds
        self.parts = parts
        self.animateCursorAlongPath = animateCursorAlongPath
    }

    /// Backward-compatible initializer for flat strokes/labels (wraps into one named part).
    public init(
        id: UUID = UUID(),
        title: String? = nil,
        bounds: CGRect,
        strokes: [FreeformStroke],
        labels: [FreeformTextLabel] = [],
        animateCursorAlongPath: Bool = true
    ) {
        let partName = (title?.isEmpty == false ? title! : "Drawing")
        let part = DrawingPart(
            id: DrawingPart.slug(from: partName) + "_" + String(id.uuidString.prefix(6)),
            name: partName,
            strokes: strokes,
            labels: labels
        )
        self.id = id
        self.title = title
        self.bounds = bounds
        self.parts = [part]
        self.animateCursorAlongPath = animateCursorAlongPath
    }

    public var strokes: [FreeformStroke] {
        parts.flatMap(\.strokes)
    }

    public var labels: [FreeformTextLabel] {
        parts.flatMap(\.labels)
    }

    public var effectiveBounds: CGRect {
        var rect = CGRect.null
        for part in parts {
            let pb = part.computedBounds
            if !pb.isEmpty && pb != .zero {
                rect = rect.union(pb)
            }
        }
        return rect.isNull ? bounds : rect
    }
}

/// A single visual annotation rendered on the transparent click-through overlay canvas.
/// Coordinates are in the active overlay screen's local SwiftUI coordinate space (origin top-left).
public struct OverlayHighlight: Equatable, Sendable, Identifiable {
    public let id: UUID
    /// Frame in the target screen's local SwiftUI coordinate space (origin top-left).
    public let rect: CGRect
    public let label: String
    public let subtitle: String?
    public let stepBadge: Int?
    public let style: HighlightStyle
    public let shape: AnnotationShape
    public let cornerRadius: CGFloat
    /// When true, Glider's bubbly cursor traces the stroke path in real time as it draws.
    public let animateCursorAlongPath: Bool

    public init(
        id: UUID = UUID(),
        rect: CGRect,
        label: String,
        subtitle: String? = nil,
        stepBadge: Int? = nil,
        style: HighlightStyle = .target,
        shape: AnnotationShape = .reticle,
        cornerRadius: CGFloat = 14,
        animateCursorAlongPath: Bool = true
    ) {
        self.id = id
        self.rect = rect
        self.label = label
        self.subtitle = subtitle
        self.stepBadge = stepBadge
        self.style = style
        self.shape = shape
        self.cornerRadius = cornerRadius
        self.animateCursorAlongPath = animateCursorAlongPath
    }
}

/// Behavioral state of Glider's animated bubbly virtual cursor on the click-through overlay.
public enum VirtualCursorMode: String, Equatable, Sendable {
    case idle
    case gliding
    case clicking
    case pointing
    case drawing
    case typing
}

/// State of Glider's own animated bubbly virtual cursor (rendered without moving the physical mouse).
public struct VirtualCursorState: Equatable, Sendable {
    public var isVisible: Bool
    /// Position in the active overlay screen's local SwiftUI coordinate space (origin top-left).
    public var position: CGPoint
    public var mode: VirtualCursorMode
    public var label: String?
    /// Changes whenever a click ripple animation should fire.
    public var clickPulseID: UUID

    public init(
        isVisible: Bool = false,
        position: CGPoint = .zero,
        mode: VirtualCursorMode = .idle,
        label: String? = nil,
        clickPulseID: UUID = UUID()
    ) {
        self.isVisible = isVisible
        self.position = position
        self.mode = mode
        self.label = label
        self.clickPulseID = clickPulseID
    }
}

/// In-place mutation or camera command emitted by `update_canvas` so the model can adjust
/// existing diagrams without redrawing everything from scratch.
public enum CanvasUpdateAction: Sendable {
    case focusPart(query: String, zoomScale: CGFloat?, dimRest: Bool)
    case updatePart(
        query: String,
        scale: CGFloat?,
        dx: CGFloat?,
        dy: CGFloat?,
        colorSpec: String?,
        fillColorSpec: String?,
        opacity: Double?,
        newName: String?,
        addedStrokes: [FreeformStroke],
        addedLabels: [FreeformTextLabel],
        replaceStrokes: Bool
    )
    case addPart(DrawingPart)
    case removePart(query: String)
    case zoomIn(factor: CGFloat)
    case zoomOut(factor: CGFloat)
    case resetZoom
    case center
    case dimRest
    case undim
    case undo
}

/// Synchronous verified result returned by the canvas/overlay host when applying an `OverlayCommand`.
/// Prevents silent-success lies when geometry is empty, off-screen, missing a target part, or a no-op.
public struct OverlayCommandResult: Equatable, Sendable {
    public let success: Bool
    public let message: String

    public init(success: Bool, message: String) {
        self.success = success
        self.message = message
    }

    public static func ok(_ message: String = "OK") -> OverlayCommandResult {
        OverlayCommandResult(success: true, message: message)
    }

    public static func failure(_ message: String) -> OverlayCommandResult {
        OverlayCommandResult(success: false, message: message)
    }
}

/// Commands emitted from background tools to animate Glider's virtual cursor and overlay annotations.
/// All coordinates passed here are in macOS global top-left logical points (AX / CGWindow space).
public enum OverlayCommand: Sendable {
    case glideCursor(globalPoint: CGPoint, mode: VirtualCursorMode, label: String?)
    case clickPulse(globalPoint: CGPoint, label: String?)
    case hideCursor
    case setCursorSuppressed(Bool)
    case showAnnotation(globalRect: CGRect, shape: AnnotationShape, label: String, subtitle: String?, style: HighlightStyle, autoClearSeconds: Double)
    case showFreeformDrawing(drawing: FreeformDrawing, autoClearSeconds: Double)
    case updateCanvas(CanvasUpdateAction)
    case threeD(ThreeDCommand)
    case clearAll
}
