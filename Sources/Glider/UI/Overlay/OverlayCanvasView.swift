import SwiftUI

/// Click-through SwiftUI canvas drawing:
/// - Animated HeyClicky/Skydive-style preset annotations (circles, underlines, arrows, reticles)
/// - Freeform multi-stroke "Draw Anything" sketches (polylines, cubic/quadratic Bézier, SVG `d` paths,
///   fills, custom colors, and inline text labels) traced live stroke-by-stroke at 60 fps
/// - Glider's bubbly, colorful, alive virtual cursor
struct OverlayCanvasView: View {
    @Bindable var coordinator: AppCoordinator
    @State private var traced: [UUID: CGPoint] = [:]
    private var displayedCursor: VirtualCursorState {
        var cursor = coordinator.virtualCursor
        if let id = coordinator.traceID, let position = traced[id] {
            cursor.position = position
            cursor.isVisible = true
            cursor.label = nil
            cursor.mode = .drawing
        } else if let position = traced.values.first {
            cursor.position = position
            cursor.isVisible = true
            cursor.label = nil
            cursor.mode = .drawing
        }
        return cursor
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear

            ZStack(alignment: .topLeading) {
                ForEach(coordinator.highlights) { highlight in
                    HighlightAnnotationView(highlight: highlight, tracing: coordinator.traceID == highlight.id)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

                ForEach(coordinator.freeformDrawings) { drawing in
                    FreeformDrawingView(
                        drawing: drawing,
                        camera: coordinator.canvasCamera
                    )
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .offset(coordinator.canvasCamera.offset)
            .scaleEffect(coordinator.canvasCamera.scale, anchor: .center)
            .animation(.spring(response: 0.36, dampingFraction: 0.84), value: coordinator.canvasCamera)

            if displayedCursor.isVisible && !coordinator.isAgentCursorSuppressed {
                CuaDriverCursorView(cursor: displayedCursor)
                    .transaction { if displayedCursor.mode == .drawing { $0.animation = nil } }
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onPreferenceChange(TracePosition.self) { traced = $0 }
        .ignoresSafeArea(.all)
        .allowsHitTesting(false)
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: coordinator.highlights)
        .animation(.easeOut(duration: 0.25), value: coordinator.freeformDrawings)
        .animation(.spring(response: 0.44, dampingFraction: 0.80), value: coordinator.virtualCursor.position)
        .animation(.easeOut(duration: 0.24), value: coordinator.virtualCursor.isVisible)
    }
}

// MARK: - Freeform "Draw Anything" Live Multi-Stroke View (60 fps)

private struct TracePosition: PreferenceKey {
    static let defaultValue: [UUID: CGPoint] = [:]
    static func reduce(value: inout [UUID: CGPoint], nextValue: () -> [UUID: CGPoint]) {
        value.merge(nextValue(), uniquingKeysWith: { _, last in last })
    }
}

private struct CompiledStroke {
    let id: UUID
    let path: Path
    let sampledPoints: [CGPoint]
    let totalLength: CGFloat
    let color: Color
    let fillColor: Color?
    let lineWidth: CGFloat
    let startDate: Date
    let drawDuration: TimeInterval

    var endDate: Date { startDate.addingTimeInterval(drawDuration) }
}

private struct CompiledPart {
    let part: DrawingPart
    let strokes: [CompiledStroke]
    let baseCenter: CGPoint
    let startDate: Date
    let entryGlideEndDate: Date
    let endDate: Date
}

private struct FreeformDrawingView: View {
    let drawing: FreeformDrawing
    let camera: CanvasCameraState

    private var compiledParts: [CompiledPart] {
        var result: [CompiledPart] = []
        let liftPause = DrawingPart.strokeLiftPause

        for part in drawing.parts {
            var partStrokes: [CompiledStroke] = []
            var rawRect = CGRect.null
            let partStart = part.animationStartDate
            let entryGlideEnd = part.entryPoint != nil
                ? partStart.addingTimeInterval(DrawingPart.entryGlideDuration)
                : partStart
            var cursorDate = entryGlideEnd

            for stroke in part.strokes {
                let (path, samples) = FreeformPathCompiler.compile(stroke: stroke)
                guard samples.count >= 2 else { continue }
                let sb = stroke.computedBounds
                if !sb.isEmpty && sb != .zero {
                    rawRect = rawRect.union(sb)
                }
                let length = FreeformPathCompiler.polylineLength(samples)
                // Adaptive duration so short strokes (eyes/ticks) are snappy and long outlines flow smoothly
                let duration = min(0.85, max(0.20, Double(length) / 540.0))
                let color = OverlayColorParser.parse(stroke.colorSpec) ?? Color(red: 0.24, green: 0.88, blue: 1.0)
                let fill = stroke.fillColorSpec.flatMap { OverlayColorParser.parse($0) }

                let compiledStroke = CompiledStroke(
                    id: stroke.id,
                    path: path,
                    sampledPoints: samples,
                    totalLength: max(1, length),
                    color: color,
                    fillColor: fill,
                    lineWidth: max(1.5, min(14.0, stroke.lineWidth)),
                    startDate: cursorDate,
                    drawDuration: duration
                )
                partStrokes.append(compiledStroke)
                cursorDate = cursorDate.addingTimeInterval(duration + liftPause)
            }

            let partEnd: Date
            if let lastStroke = partStrokes.last {
                partEnd = lastStroke.endDate
            } else {
                partEnd = entryGlideEnd
            }

            let center = rawRect.isNull ? CGPoint(x: drawing.bounds.midX, y: drawing.bounds.midY) : CGPoint(x: rawRect.midX, y: rawRect.midY)
            result.append(CompiledPart(
                part: part,
                strokes: partStrokes,
                baseCenter: center,
                startDate: partStart,
                entryGlideEndDate: entryGlideEnd,
                endDate: partEnd
            ))
        }

        return result
    }

    private func effectiveOpacity(for part: DrawingPart) -> Double {
        var alpha = part.opacity
        if camera.dimNonFocusedParts, let focusedID = camera.focusedPartID, focusedID != part.id {
            alpha *= 0.22
        }
        return max(0.05, min(1.0, alpha))
    }

    private func isFocused(_ part: DrawingPart) -> Bool {
        camera.focusedPartID == part.id
    }

    var body: some View {
        let parts = compiledParts
        let firstPartStart = parts.first?.startDate ?? .now

        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            let now = timeline.date

            ZStack(alignment: .topLeading) {
                ForEach(parts, id: \.part.id) { item in
                    let focused = isFocused(item.part)
                    let partAlpha = effectiveOpacity(for: item.part)
                    let partScale = item.part.scale
                    let partOffset = item.part.offset
                    let c = item.baseCenter
                    let partDuration = max(0.25, item.endDate.timeIntervalSince(item.startDate))
                    let partElapsed = now.timeIntervalSince(item.startDate)
                    let labelAlpha = min(1.0, max(0.0, (partElapsed - partDuration * 0.65) / 0.35))

                    ZStack(alignment: .topLeading) {
                        ForEach(item.strokes, id: \.id) { stroke in
                            let rawT = min(1.0, max(0.0, now.timeIntervalSince(stroke.startDate) / stroke.drawDuration))
                            let easedT = CGFloat(1.0 - pow(1.0 - rawT, 2.4))

                            if easedT > 0.001 {
                                if let fill = stroke.fillColor {
                                    stroke.path
                                        .fill(fill.opacity((focused ? 0.36 : 0.28) * Double(easedT)))
                                }

                                stroke.path
                                    .trim(from: 0, to: easedT)
                                    .stroke(
                                        stroke.color,
                                        style: StrokeStyle(
                                            lineWidth: stroke.lineWidth * (focused ? 1.12 : 1.0),
                                            lineCap: .round,
                                            lineJoin: .round
                                        )
                                    )
                                    .shadow(color: stroke.color.opacity(focused ? 0.85 : 0.62), radius: focused ? 12 : 8)
                            }
                        }

                        if labelAlpha > 0.01 {
                            ForEach(item.part.labels) { lbl in
                                let col = OverlayColorParser.parse(lbl.colorSpec) ?? .white
                                Text(lbl.text)
                                    .font(.system(size: max(11, min(32, lbl.fontSize)), weight: .semibold, design: .rounded))
                                    .foregroundStyle(col)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.black.opacity(0.45), in: Capsule())
                                    .overlay {
                                        Capsule().strokeBorder(col.opacity(focused ? 0.85 : 0.5), lineWidth: focused ? 1.2 : 0.8)
                                    }
                                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                                    .position(lbl.position)
                                    .opacity(labelAlpha)
                            }
                        }
                    }
                    .transformEffect(
                        CGAffineTransform.identity
                            .translatedBy(x: c.x + partOffset.width, y: c.y + partOffset.height)
                            .scaledBy(x: partScale, y: partScale)
                            .translatedBy(x: -c.x, y: -c.y)
                    )
                    .opacity(partAlpha)
                    .animation(.spring(response: 0.34, dampingFraction: 0.84), value: partAlpha)
                    .animation(.spring(response: 0.34, dampingFraction: 0.84), value: partScale)
                    .animation(.spring(response: 0.34, dampingFraction: 0.84), value: partOffset)
                }

                // Optional floating title pill above the drawing
                if let title = drawing.title, !title.isEmpty {
                    let titleAlpha = min(1.0, max(0.0, now.timeIntervalSince(firstPartStart) / 0.35)) * (camera.dimNonFocusedParts ? 0.45 : 1.0)
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .glassEffect(.regular, in: .capsule)
                        .overlay {
                            Capsule().strokeBorder(.cyan.opacity(0.45), lineWidth: 0.9)
                        }
                        .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
                        .position(
                            x: drawing.bounds.midX,
                            y: max(54, drawing.bounds.minY - 26)
                        )
                        .opacity(titleAlpha)
                }

                if drawing.animateCursorAlongPath, let (point, _) = livePenPoint(parts: parts, now: now) {
                    Color.clear.preference(key: TracePosition.self, value: [drawing.id: point])
                }
            }
        }
    }

    private func livePenPoint(parts: [CompiledPart], now: Date) -> (CGPoint, Bool)? {
        for item in parts {
            guard !item.strokes.isEmpty else { continue }
            guard now >= item.startDate && now <= item.endDate else { continue }

            // Smooth entry glide from previous batch's end point to this part's first stroke start
            if let entryPt = item.part.entryPoint, now < item.entryGlideEndDate {
                let dur = max(0.001, item.entryGlideEndDate.timeIntervalSince(item.startDate))
                let gapT = CGFloat(min(1.0, max(0.0, now.timeIntervalSince(item.startDate) / dur)))
                let smooth = gapT * gapT * (3 - 2 * gapT)
                let target = item.strokes.first?.sampledPoints.first ?? entryPt
                let pt = CGPoint(
                    x: entryPt.x + (target.x - entryPt.x) * smooth,
                    y: entryPt.y + (target.y - entryPt.y) * smooth
                )
                return (pt, true)
            }

            for (idx, stroke) in item.strokes.enumerated() {
                if now <= stroke.endDate {
                    let rawT = min(1.0, max(0.0, now.timeIntervalSince(stroke.startDate) / stroke.drawDuration))
                    let easedT = CGFloat(1.0 - pow(1.0 - rawT, 2.4))
                    let pt = FreeformPathCompiler.samplePoint(along: stroke.sampledPoints, progress: easedT)
                    return (pt, false)
                }
                if idx + 1 < item.strokes.count {
                    let next = item.strokes[idx + 1]
                    if now < next.startDate {
                        // Smooth lifted glide between disconnected strokes
                        let gapDur = max(0.001, next.startDate.timeIntervalSince(stroke.endDate))
                        let gapT = CGFloat(min(1.0, max(0.0, now.timeIntervalSince(stroke.endDate) / gapDur)))
                        let smooth = gapT * gapT * (3 - 2 * gapT)
                        let from = stroke.sampledPoints.last ?? .zero
                        let to = next.sampledPoints.first ?? from
                        let pt = CGPoint(
                            x: from.x + (to.x - from.x) * smooth,
                            y: from.y + (to.y - from.y) * smooth
                        )
                        return (pt, true)
                    }
                }
            }
        }
        return nil
    }
}

// MARK: - Freeform SVG `d` & Polyline Compiler

private enum FreeformPathCompiler {
    static func compile(stroke: FreeformStroke) -> (Path, [CGPoint]) {
        if let svg = stroke.svgPath, !svg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return parseSVGPath(svg)
        }

        let pts = stroke.points
        guard pts.count >= 2 else { return (Path(), pts) }

        var path = Path()
        path.move(to: pts[0])
        for pt in pts.dropFirst() {
            path.addLine(to: pt)
        }
        var samples = pts
        if stroke.closed {
            path.closeSubpath()
            if let first = pts.first {
                samples.append(first)
            }
        }
        return (path, samples)
    }

    static func polylineLength(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count >= 2 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<pts.count {
            total += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        return total
    }

    static func samplePoint(along pts: [CGPoint], progress: CGFloat) -> CGPoint {
        guard let first = pts.first else { return .zero }
        guard pts.count >= 2 else { return first }
        let clamped = min(1.0, max(0.0, progress))
        let total = polylineLength(pts)
        guard total > 0.001 else { return first }
        let targetDist = total * clamped
        var walked: CGFloat = 0
        for i in 1..<pts.count {
            let a = pts[i - 1]
            let b = pts[i]
            let seg = hypot(b.x - a.x, b.y - a.y)
            if walked + seg >= targetDist {
                let frac = seg > 0.0001 ? (targetDist - walked) / seg : 0
                return CGPoint(x: a.x + (b.x - a.x) * frac, y: a.y + (b.y - a.y) * frac)
            }
            walked += seg
        }
        return pts.last ?? first
    }

    /// Lightweight SVG path `d` parser supporting M/m, L/l, H/h, V/v, C/c, Q/q, A/a, Z/z.
    private static func parseSVGPath(_ d: String) -> (Path, [CGPoint]) {
        let tokens = tokenizeSVG(d)
        var path = Path()
        var samples: [CGPoint] = []
        var idx = 0
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var command: Character = "M"

        func nextNum() -> CGFloat? {
            guard idx < tokens.count, let val = Double(tokens[idx]) else { return nil }
            idx += 1
            return CGFloat(val)
        }

        while idx < tokens.count {
            let tok = tokens[idx]
            if tok.count == 1, let ch = tok.first, ch.isLetter {
                command = ch
                idx += 1
            }

            switch command {
            case "M", "m":
                guard let x = nextNum(), let y = nextNum() else { break }
                let pt = (command == "m") ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.move(to: pt)
                current = pt
                subpathStart = pt
                samples.append(pt)
                command = (command == "m") ? "l" : "L"

            case "L", "l":
                guard let x = nextNum(), let y = nextNum() else { break }
                let pt = (command == "l") ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: pt)
                current = pt
                samples.append(pt)

            case "H", "h":
                guard let x = nextNum() else { break }
                let pt = CGPoint(x: (command == "h") ? current.x + x : x, y: current.y)
                path.addLine(to: pt)
                current = pt
                samples.append(pt)

            case "V", "v":
                guard let y = nextNum() else { break }
                let pt = CGPoint(x: current.x, y: (command == "v") ? current.y + y : y)
                path.addLine(to: pt)
                current = pt
                samples.append(pt)

            case "C", "c":
                guard let x1 = nextNum(), let y1 = nextNum(),
                      let x2 = nextNum(), let y2 = nextNum(),
                      let x = nextNum(), let y = nextNum() else { break }
                let isRel = (command == "c")
                let c1 = isRel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let c2 = isRel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: end, control1: c1, control2: c2)
                for step in 1...10 {
                    let t = CGFloat(step) / 10.0
                    let mt = 1 - t
                    let px = mt*mt*mt*current.x + 3*mt*mt*t*c1.x + 3*mt*t*t*c2.x + t*t*t*end.x
                    let py = mt*mt*mt*current.y + 3*mt*mt*t*c1.y + 3*mt*t*t*c2.y + t*t*t*end.y
                    samples.append(CGPoint(x: px, y: py))
                }
                current = end

            case "Q", "q":
                guard let x1 = nextNum(), let y1 = nextNum(),
                      let x = nextNum(), let y = nextNum() else { break }
                let isRel = (command == "q")
                let c = isRel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: end, control: c)
                for step in 1...8 {
                    let t = CGFloat(step) / 8.0
                    let mt = 1 - t
                    let px = mt*mt*current.x + 2*mt*t*c.x + t*t*end.x
                    let py = mt*mt*current.y + 2*mt*t*c.y + t*t*end.y
                    samples.append(CGPoint(x: px, y: py))
                }
                current = end

            case "A", "a":
                guard let rx = nextNum(), let ry = nextNum(),
                      let _ = nextNum(), let largeArc = nextNum(), let sweep = nextNum(),
                      let x = nextNum(), let y = nextNum() else { break }
                let end = (command == "a") ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                let mid = CGPoint(x: (current.x + end.x) / 2, y: (current.y + end.y) / 2)
                let dx = end.x - current.x
                let dy = end.y - current.y
                let dist = max(1, hypot(dx, dy))
                let bulge = max(abs(rx), abs(ry)) * (largeArc > 0.5 ? 0.65 : 0.35) * (sweep > 0.5 ? 1 : -1)
                let ctrl = CGPoint(x: mid.x - (dy / dist) * bulge, y: mid.y + (dx / dist) * bulge)
                path.addQuadCurve(to: end, control: ctrl)
                for step in 1...8 {
                    let t = CGFloat(step) / 8.0
                    let mt = 1 - t
                    samples.append(CGPoint(
                        x: mt*mt*current.x + 2*mt*t*ctrl.x + t*t*end.x,
                        y: mt*mt*current.y + 2*mt*t*ctrl.y + t*t*end.y
                    ))
                }
                current = end

            case "Z", "z":
                path.closeSubpath()
                current = subpathStart
                samples.append(subpathStart)
                // Prevent infinite loop if Z is the last token
                if idx < tokens.count, tokens[idx].first?.isLetter == false {
                    idx += 1
                }

            default:
                idx += 1
            }
        }

        return (path, samples)
    }

    private static func tokenizeSVG(_ d: String) -> [String] {
        let pattern = #"[A-Za-z]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = d as NSString
        return regex.matches(in: d, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }
}

private enum OverlayColorParser {
    static func parse(_ spec: String?) -> Color? {
        guard let raw = spec?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "cyan", "aqua": return .cyan
        case "mint", "teal": return .mint
        case "pink", "magenta": return Color(red: 1.0, green: 0.42, blue: 0.74)
        case "purple", "violet", "indigo": return Color(red: 0.62, green: 0.46, blue: 1.0)
        case "yellow", "gold": return Color(red: 1.0, green: 0.86, blue: 0.24)
        case "orange", "amber": return .orange
        case "red", "coral": return Color(red: 1.0, green: 0.34, blue: 0.38)
        case "green", "lime": return Color(red: 0.28, green: 0.90, blue: 0.48)
        case "blue": return Color(red: 0.28, green: 0.62, blue: 1.0)
        case "white": return .white
        case "black": return .black
        default:
            let hex = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
            guard hex.count == 6, let val = UInt64(hex, radix: 16) else { return nil }
            let r = Double((val >> 16) & 0xFF) / 255.0
            let g = Double((val >> 8) & 0xFF) / 255.0
            let b = Double(val & 0xFF) / 255.0
            return Color(red: r, green: g, blue: b)
        }
    }
}

// MARK: - Unified Rounded Purple Cua-Style Pointer (Hotspot Anchored at Top-Left 0,0)

private struct CuaDriverCursorView: View {
    let cursor: VirtualCursorState
    @State private var rippleScale: CGFloat = 0.25
    @State private var rippleOpacity: Double = 0
    @State private var clickScale: CGFloat = 1.0
    @State private var swayOrigin: Date = .now

    private var shouldSway: Bool {
        cursor.mode == .idle || cursor.mode == .pointing
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    Circle()
                        .stroke(Color(red: 0.78, green: 0.62, blue: 1.0).opacity(0.92), lineWidth: 2.2)
                        .frame(width: 36, height: 36)
                        .scaleEffect(rippleScale)
                        .opacity(rippleOpacity)
                        .offset(x: -18, y: -18)

                    if shouldSway {
                        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                            let t = timeline.date.timeIntervalSince(swayOrigin)
                            let bobY = CGFloat(sin(t * 2.9)) * 3.0 + CGFloat(sin(t * 5.8)) * 0.4
                            let swayDeg = sin(t * 1.95) * 5.5
                            let breathScale = 1.0 + CGFloat(sin(t * 2.9 + 0.6)) * 0.024
                            CuaDriverPointerGlyph()
                                .scaleEffect(breathScale * clickScale, anchor: .topLeading)
                                .rotationEffect(.degrees(swayDeg), anchor: .topLeading)
                                .offset(y: bobY)
                        }
                    } else {
                        CuaDriverPointerGlyph()
                            .scaleEffect(clickScale, anchor: .topLeading)
                    }

                    if let label = cursor.label, !label.isEmpty {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color(red: 0.66, green: 0.44, blue: 1.0))
                                .frame(width: 6, height: 6)
                            Text(label)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .glassEffect(.regular, in: .capsule)
                        .overlay {
                            Capsule()
                                .strokeBorder(Color(red: 0.76, green: 0.60, blue: 1.0).opacity(0.45), lineWidth: 0.9)
                        }
                        .shadow(color: .black.opacity(0.22), radius: 7, y: 2.5)
                        .offset(x: 22, y: 22)
                    }
                }
            }
            .position(x: cursor.position.x, y: cursor.position.y)
            .onAppear {
                swayOrigin = .now
            }
            .onChange(of: cursor.clickPulseID) { _, _ in
                rippleScale = 0.22
                rippleOpacity = 0.92
                withAnimation(.easeOut(duration: 0.42)) {
                    rippleScale = 1.55
                    rippleOpacity = 0
                }
                // Matching cua.default click squish: 0.90 press -> 1.04 rebound -> 1.0 settle
                withAnimation(.easeOut(duration: 0.07)) {
                    clickScale = 0.90
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(75))
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.52)) {
                        clickScale = 1.0
                    }
                }
            }
    }
}

/// Smooth rounded purple pointer matching `cua.default` (thicker rounded triangle with curved bottom
/// indent / rounded legs, crisp white outline, and larger cursor-shaped purple glow halo), hotspot at (0, 0).
struct CuaDriverPointerGlyph: View {
    var width: CGFloat = 24
    var height: CGFloat = 25
    var outlineWidth: CGFloat = 2.0

    private let purpleGradient = LinearGradient(
        colors: [
            Color(red: 0.80, green: 0.62, blue: 1.0),
            Color(red: 0.64, green: 0.41, blue: 0.99),
            Color(red: 0.48, green: 0.26, blue: 0.94)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Larger cursor-shaped halo glow in the same session purple (matches cua.default)
            CuaPointerArrowShape()
                .fill(Color(red: 0.66, green: 0.42, blue: 1.0).opacity(0.54))
                .frame(width: width, height: height)
                .scaleEffect(1.28, anchor: .center)
                .blur(radius: 6.0)

            CuaPointerArrowShape()
                .fill(purpleGradient)
                .frame(width: width, height: height)
                .shadow(color: Color(red: 0.58, green: 0.34, blue: 0.98).opacity(0.55), radius: 5, x: 0, y: 2)
                .shadow(color: .black.opacity(0.28), radius: 2.2, x: 0.5, y: 1.5)

            CuaPointerArrowShape()
                .stroke(.white.opacity(0.95), style: StrokeStyle(lineWidth: outlineWidth, lineCap: .round, lineJoin: .round))
                .frame(width: width, height: height)
        }
    }
}

/// Thicker, softly rounded triangle with a smooth concave bottom indent creating two rounded "legs",
/// closely matching `cua.default` while keeping the logical hotspot anchored cleanly at (0, 0).
struct CuaPointerArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let tip = CGPoint(x: 1.1, y: 1.1)
        let rightLeg = CGPoint(x: w * 0.94, y: h * 0.56)
        let indent = CGPoint(x: w * 0.52, y: h * 0.68)
        let leftLeg = CGPoint(x: w * 0.18, y: h * 0.92)

        var p = Path()
        // Start just past the softly rounded tip along the top-right slope
        p.move(to: CGPoint(x: tip.x + 3.4, y: tip.y + 1.6))
        // Broad right flank down to rounded right leg
        p.addLine(to: CGPoint(x: rightLeg.x - 2.8, y: rightLeg.y - 2.4))
        p.addQuadCurve(
            to: CGPoint(x: rightLeg.x - 3.6, y: rightLeg.y + 2.4),
            control: rightLeg
        )
        // Smooth concave bottom indent arching gently between the two rounded legs
        p.addQuadCurve(
            to: CGPoint(x: leftLeg.x + 3.4, y: leftLeg.y - 2.0),
            control: indent
        )
        // Rounded bottom-left leg
        p.addQuadCurve(
            to: CGPoint(x: leftLeg.x - 2.4, y: leftLeg.y - 3.4),
            control: leftLeg
        )
        // Broad left flank back up to the softly rounded tip at (0, 0)
        p.addLine(to: CGPoint(x: tip.x - 0.1, y: tip.y + 3.6))
        p.addQuadCurve(
            to: CGPoint(x: tip.x + 3.4, y: tip.y + 1.6),
            control: tip
        )
        p.closeSubpath()
        return p
    }
}

// MARK: - HeyClicky / Skydive Live Stroke-by-Stroke Preset Annotations

private struct HighlightAnnotationView: View {
    let highlight: OverlayHighlight
    let tracing: Bool
    @State private var glowPulse = false
    @State private var startDate: Date = .now

    private let drawDuration: TimeInterval = 0.85

    private var strokeGradient: LinearGradient {
        switch highlight.style {
        case .target:
            return LinearGradient(
                colors: [Color(red: 0.22, green: 0.88, blue: 1.0), Color(red: 0.58, green: 0.48, blue: 1.0), Color(red: 0.98, green: 0.48, blue: 0.82)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .fastAction:
            return LinearGradient(
                colors: [.mint, .cyan, .white.opacity(0.9)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .preview:
            return LinearGradient(
                colors: [.indigo, .purple, .cyan],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .info:
            return LinearGradient(
                colors: [.blue, .cyan],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var accent: Color {
        switch highlight.style {
        case .target: return .cyan
        case .fastAction: return .mint
        case .preview: return .indigo
        case .info: return .blue
        }
    }

    var body: some View {
        let rect = highlight.rect

        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            let elapsed = timeline.date.timeIntervalSince(startDate)
            let rawT = min(1.0, max(0.0, elapsed / drawDuration))
            let progress = CGFloat(1.0 - pow(1.0 - rawT, 3.0))
            let isActivelyDrawing = rawT < 0.995 && highlight.animateCursorAlongPath

            ZStack(alignment: .topLeading) {
                switch highlight.shape {
                case .reticle:
                    reticleView(rect: rect, progress: progress)
                case .circle:
                    circleDrawView(rect: rect, progress: progress)
                case .underline:
                    underlineDrawView(rect: rect, progress: progress)
                case .arrow:
                    arrowDrawView(rect: rect, progress: progress)
                }

                if tracing, isActivelyDrawing {
                    let point = penPosition(for: highlight.shape, rect: rect, progress: progress)
                    Color.clear.preference(key: TracePosition.self, value: [highlight.id: point])
                }

                calloutTag
                    .opacity(min(1.0, Double(progress) * 1.4))
                    .position(
                        x: rect.midX,
                        y: rect.minY > 74 ? rect.minY - 30 : rect.maxY + 30
                    )
            }
        }
        .onAppear {
            startDate = .now
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                glowPulse = true
            }
        }
    }

    private func penPosition(for shape: AnnotationShape, rect: CGRect, progress: CGFloat) -> CGPoint {
        switch shape {
        case .circle:
            let padX = max(14, rect.width * 0.14)
            let padY = max(10, rect.height * 0.24)
            let rx = (rect.width + padX * 2) / 2
            let ry = (rect.height + padY * 2) / 2
            let angle = progress * .pi * 2.0
            return CGPoint(
                x: rect.midX + cos(angle) * rx,
                y: rect.midY + sin(angle) * ry
            )

        case .underline:
            let w = max(36, rect.width + 12)
            let startX = rect.midX - w / 2
            let endX = rect.midX + w / 2
            let baseY = rect.maxY + 6
            let x = startX + (endX - startX) * progress
            let arch = -sin(progress * .pi) * 3.5
            return CGPoint(x: x, y: baseY + arch)

        case .arrow:
            let target = CGPoint(x: rect.minX - 6, y: rect.midY)
            let start = CGPoint(x: max(24, target.x - 84), y: max(24, target.y - 52))
            let control = CGPoint(x: (start.x + target.x) / 2 + 12, y: start.y - 10)
            let t = progress
            let oneMinusT = 1.0 - t
            let x = oneMinusT * oneMinusT * start.x + 2 * oneMinusT * t * control.x + t * t * target.x
            let y = oneMinusT * oneMinusT * start.y + 2 * oneMinusT * t * control.y + t * t * target.y
            return CGPoint(x: x, y: y)

        case .reticle:
            let p = progress * 4.0
            let seg = min(3, Int(p))
            let f = p - CGFloat(seg)
            switch seg {
            case 0: return CGPoint(x: rect.minX + rect.width * f, y: rect.minY)
            case 1: return CGPoint(x: rect.maxX, y: rect.minY + rect.height * f)
            case 2: return CGPoint(x: rect.maxX - rect.width * f, y: rect.maxY)
            default: return CGPoint(x: rect.minX, y: rect.maxY - rect.height * f)
            }
        }
    }

    private func reticleView(rect: CGRect, progress: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: highlight.cornerRadius, style: .continuous)
                .fill(accent.opacity((glowPulse ? 0.10 : 0.05) * Double(progress)))

            RoundedRectangle(cornerRadius: highlight.cornerRadius, style: .continuous)
                .trim(from: 0, to: progress)
                .stroke(strokeGradient, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                .shadow(color: accent.opacity(glowPulse ? 0.72 : 0.38), radius: glowPulse ? 14 : 8)

            CornerReticlesShape(cornerRadius: highlight.cornerRadius, armLength: 16)
                .stroke(accent.opacity(Double(progress)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .padding(-3)
        }
        .frame(width: rect.width, height: rect.height)
        .position(x: rect.midX, y: rect.midY)
    }

    private func circleDrawView(rect: CGRect, progress: CGFloat) -> some View {
        let padX = max(14, rect.width * 0.14)
        let padY = max(10, rect.height * 0.24)
        let w = rect.width + padX * 2
        let h = rect.height + padY * 2

        return ZStack {
            Ellipse()
                .fill(accent.opacity((glowPulse ? 0.09 : 0.04) * Double(progress)))

            Ellipse()
                .trim(from: 0, to: progress)
                .stroke(
                    strokeGradient,
                    style: StrokeStyle(lineWidth: 3.8, lineCap: .round, lineJoin: .round)
                )
                .shadow(color: accent.opacity(glowPulse ? 0.8 : 0.45), radius: glowPulse ? 14 : 7)
        }
        .frame(width: w, height: h)
        .position(x: rect.midX, y: rect.midY)
    }

    private func underlineDrawView(rect: CGRect, progress: CGFloat) -> some View {
        let w = max(36, rect.width + 12)
        return UnderlineWaveShape()
            .trim(from: 0, to: progress)
            .stroke(
                strokeGradient,
                style: StrokeStyle(lineWidth: 4.0, lineCap: .round)
            )
            .shadow(color: accent.opacity(glowPulse ? 0.85 : 0.5), radius: 10)
            .frame(width: w, height: 10)
            .position(x: rect.midX, y: rect.maxY + 6)
    }

    private func arrowDrawView(rect: CGRect, progress: CGFloat) -> some View {
        let targetX = rect.minX - 6
        let targetY = rect.midY
        let startX = max(24, targetX - 84)
        let startY = max(24, targetY - 52)

        return ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(strokeGradient.opacity(0.85 * Double(progress)), lineWidth: 2.2)
                .frame(width: rect.width + 8, height: rect.height + 8)
                .position(x: rect.midX, y: rect.midY)

            CurvedPointerArrowShape(
                from: CGPoint(x: startX, y: startY),
                to: CGPoint(x: targetX, y: targetY)
            )
            .trim(from: 0, to: progress)
            .stroke(strokeGradient, style: StrokeStyle(lineWidth: 3.8, lineCap: .round, lineJoin: .round))
            .shadow(color: accent.opacity(0.75), radius: 10)
        }
    }

    private var calloutTag: some View {
        HStack(spacing: 8) {
            if let step = highlight.stepBadge {
                Text("\(step)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(accent.gradient, in: Circle())
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(highlight.label)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)

                if let subtitle = highlight.subtitle {
                    Text(subtitle)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .overlay {
            Capsule()
                .strokeBorder(accent.opacity(0.5), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
    }
}

private struct UnderlineWaveShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY + 1.5))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.midY),
            control: CGPoint(x: rect.midX, y: rect.minY)
        )
        return path
    }
}

private struct CurvedPointerArrowShape: Shape {
    let from: CGPoint
    let to: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let control = CGPoint(x: (from.x + to.x) / 2 + 12, y: from.y - 10)
        path.move(to: from)
        path.addQuadCurve(to: to, control: control)

        let angle = atan2(to.y - control.y, to.x - control.x)
        let headLen: CGFloat = 13
        let spread: CGFloat = .pi / 6
        let left = CGPoint(
            x: to.x - headLen * cos(angle - spread),
            y: to.y - headLen * sin(angle - spread)
        )
        let right = CGPoint(
            x: to.x - headLen * cos(angle + spread),
            y: to.y - headLen * sin(angle + spread)
        )
        path.move(to: left)
        path.addLine(to: to)
        path.addLine(to: right)
        return path
    }
}

private struct CornerReticlesShape: Shape {
    let cornerRadius: CGFloat
    let armLength: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(cornerRadius, min(rect.width, rect.height) / 4)
        let a = armLength

        path.move(to: CGPoint(x: rect.minX, y: rect.minY + r + a))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + r + a, y: rect.minY))

        path.move(to: CGPoint(x: rect.maxX - r - a, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + r + a))

        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - r - a))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - r - a, y: rect.maxY))

        path.move(to: CGPoint(x: rect.minX + r + a, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r - a))

        return path
    }
}
