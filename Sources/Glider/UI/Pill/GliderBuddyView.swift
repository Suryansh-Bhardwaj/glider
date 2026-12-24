import SwiftUI

/// Detailed, expressive native SwiftUI companion ("Glider Buddy") perched neatly on top of
/// the floating input pill. Features layered shading, specular highlights, subtle wing-ears,
/// natural breathing & blinking, and reactive expressions for idle, listening, thinking,
/// speaking, and screen-acting states.
struct GliderBuddyView: View {
    let state: AssistantState
    let audioLevel: Double
    let reflexActive: Bool
    var isSpeaking: Bool = false
    var isActing: Bool = false

    @State private var isBlinking = false
    @State private var thinkPhase = false
    @State private var speakPulse = false
    @State private var floatOrigin: Date = .now

    private var isListening: Bool {
        if case .listening = state { return true }
        return false
    }

    private var isThinking: Bool {
        if case .thinking = state { return true }
        return false
    }

    private var isHappy: Bool {
        if reflexActive { return true }
        switch state {
        case .fastAction, .response:
            return !isSpeaking && !isActing
        default:
            return false
        }
    }

    private var isWarning: Bool {
        switch state {
        case .confirmation:
            return true
        case let .statusBanner(_, isWarn):
            return isWarn
        default:
            return false
        }
    }

    private var accentAura: Color {
        if isActing {
            return Color(red: 0.68, green: 0.42, blue: 1.0)
        }
        if reflexActive {
            return .mint
        }
        if isSpeaking {
            return Color(red: 0.45, green: 0.88, blue: 0.78)
        }
        switch state {
        case .idle:
            return Color(red: 0.62, green: 0.50, blue: 1.0)
        case .listening:
            return Color(red: 0.34, green: 0.84, blue: 1.0)
        case .fastAction, .response:
            return .mint
        case .thinking:
            return Color(red: 0.58, green: 0.44, blue: 1.0)
        case .confirmation:
            return .orange
        case let .statusBanner(_, isWarn):
            return isWarn ? .orange : .mint
        }
    }

    private var bodyGradient: LinearGradient {
        if isActing {
            return LinearGradient(
                colors: [
                    Color(red: 0.82, green: 0.68, blue: 1.0),
                    Color(red: 0.62, green: 0.40, blue: 0.98),
                    Color(red: 0.46, green: 0.25, blue: 0.90)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        return LinearGradient(
            colors: [
                Color(red: 0.97, green: 0.96, blue: 1.0),
                Color(red: 0.88, green: 0.85, blue: 0.98),
                Color(red: 0.76, green: 0.72, blue: 0.95)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var eyeColor: Color {
        if isActing {
            return .white
        }
        if isWarning {
            return Color(red: 0.85, green: 0.40, blue: 0.08)
        }
        return Color(red: 0.14, green: 0.12, blue: 0.24)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSince(floatOrigin)
            let breathY = CGFloat(sin(t * 2.1)) * (isListening ? 1.6 : 1.1)
            let tiltDeg = isThinking
                ? sin(t * 2.6) * 4.2
                : (isListening ? sin(t * 3.2) * 2.4 : sin(t * 1.4) * 1.6)
            let breathScale = 1.0 + CGFloat(sin(t * 2.1 + 0.5)) * 0.018

            ZStack {
                // Soft reactive ambient halo behind the buddy
                Capsule()
                    .fill(accentAura.opacity(isListening || isThinking || isSpeaking || isActing ? 0.42 : 0.20))
                    .frame(width: 40, height: 24)
                    .blur(radius: 6.5)
                    .offset(y: 3)

                // Subtle aerodynamic glider ear-fins on left and right
                BuddyWingShape(flipped: false)
                    .fill(bodyGradient)
                    .overlay(
                        BuddyWingShape(flipped: false)
                            .stroke(.white.opacity(0.65), lineWidth: 0.75)
                    )
                    .frame(width: 11, height: 10)
                    .offset(x: -16, y: -2)
                    .rotationEffect(.degrees(isListening ? -8 : 0))

                BuddyWingShape(flipped: true)
                    .fill(bodyGradient)
                    .overlay(
                        BuddyWingShape(flipped: true)
                            .stroke(.white.opacity(0.65), lineWidth: 0.75)
                    )
                    .frame(width: 11, height: 10)
                    .offset(x: 16, y: -2)
                    .rotationEffect(.degrees(isListening ? 8 : 0))

                // Main sculpted body silhouette (plush rounded dome/squircle)
                RoundedRectangle(cornerRadius: 13.5, style: .continuous)
                    .fill(bodyGradient)
                    .frame(width: 36, height: 27)
                    .overlay {
                        // Top glossy specular highlight
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [.white.opacity(0.82), .white.opacity(0.0)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: 24, height: 8)
                            .offset(y: -7.5)
                    }
                    .overlay {
                        // Crisp rim border
                        RoundedRectangle(cornerRadius: 13.5, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        .white.opacity(0.92),
                                        accentAura.opacity(0.55)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1.1
                            )
                    }
                    .shadow(color: accentAura.opacity(0.32), radius: 5, y: 2.5)
                    .shadow(color: .black.opacity(0.22), radius: 3, y: 2)

                // Rosy / glowing cheeks
                HStack(spacing: 15) {
                    Ellipse()
                        .fill((isActing ? Color.white : Color(red: 1.0, green: 0.56, blue: 0.74)).opacity(0.36))
                        .frame(width: 5.5, height: 3.0)
                    Ellipse()
                        .fill((isActing ? Color.white : Color(red: 1.0, green: 0.56, blue: 0.74)).opacity(0.36))
                        .frame(width: 5.5, height: 3.0)
                }
                .offset(y: 4.0)

                // Expressive face (eyes + mouth)
                faceView
                    .offset(
                        x: isThinking ? (thinkPhase ? 2.4 : -2.4) : 0,
                        y: 0.5
                    )
                    .animation(
                        isThinking
                            ? .easeInOut(duration: 0.72).repeatForever(autoreverses: true)
                            : .easeOut(duration: 0.2),
                        value: thinkPhase
                    )
            }
            .scaleEffect(breathScale)
            .rotationEffect(.degrees(tiltDeg))
            .offset(y: breathY)
        }
        .frame(width: 48, height: 32)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Double.random(in: 2.8...5.4)))
                guard !Task.isCancelled else { break }
                if !isHappy && !isActing {
                    withAnimation(.easeInOut(duration: 0.075)) { isBlinking = true }
                    try? await Task.sleep(for: .milliseconds(110))
                    withAnimation(.easeInOut(duration: 0.095)) { isBlinking = false }
                }
            }
        }
        .task(id: isSpeaking) {
            guard isSpeaking else {
                speakPulse = false
                return
            }
            while !Task.isCancelled && isSpeaking {
                withAnimation(.easeInOut(duration: 0.14)) {
                    speakPulse.toggle()
                }
                try? await Task.sleep(for: .milliseconds(145))
            }
        }
        .onAppear {
            floatOrigin = .now
            thinkPhase = isThinking
        }
        .onChange(of: isThinking) { _, thinking in
            thinkPhase = thinking
        }
    }

    @ViewBuilder
    private var faceView: some View {
        VStack(spacing: 2.4) {
            if isHappy {
                HStack(spacing: 6) {
                    HappyEyeArc()
                        .stroke(eyeColor, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                        .frame(width: 6.5, height: 3.8)
                    HappyEyeArc()
                        .stroke(eyeColor, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                        .frame(width: 6.5, height: 3.8)
                }
            } else {
                HStack(spacing: 6.5) {
                    expressiveEye(heightScale: leftEyeScale)
                    expressiveEye(heightScale: rightEyeScale)
                }
            }

            // Reactive mouth
            if isListening {
                Capsule()
                    .fill(eyeColor.opacity(0.75))
                    .frame(
                        width: 5.5 + CGFloat(audioLevel) * 4.5,
                        height: 1.8 + CGFloat(audioLevel) * 2.2
                    )
                    .animation(.easeOut(duration: 0.07), value: audioLevel)
            } else if isSpeaking {
                Capsule()
                    .fill(eyeColor.opacity(0.82))
                    .frame(
                        width: speakPulse ? 7.5 : 4.8,
                        height: speakPulse ? 3.2 : 1.7
                    )
            } else if isActing {
                Capsule()
                    .fill(eyeColor.opacity(0.85))
                    .frame(width: 5.5, height: 1.6)
            } else {
                SmileArc()
                    .stroke(eyeColor.opacity(0.68), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                    .frame(width: 7.0, height: 2.6)
            }
        }
    }

    private var leftEyeScale: CGFloat {
        if isBlinking { return 0.16 }
        if isActing { return 0.82 }
        if isListening { return 1.06 + CGFloat(audioLevel) * 0.24 }
        if isThinking { return 0.80 }
        return 1.0
    }

    private var rightEyeScale: CGFloat {
        if case .confirmation = state { return 1.22 }
        return leftEyeScale
    }

    private func expressiveEye(heightScale: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Capsule()
                .fill(eyeColor)
                .frame(width: 4.0, height: max(1.4, 6.2 * heightScale))

            if !isBlinking && heightScale > 0.5 {
                Circle()
                    .fill(.white.opacity(isActing ? 0.7 : 0.92))
                    .frame(width: 1.6, height: 1.6)
                    .offset(x: 0.8, y: 0.9)
            }
        }
        .animation(.easeOut(duration: 0.085), value: heightScale)
    }
}

private struct BuddyWingShape: Shape {
    let flipped: Bool

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var p = Path()
        if !flipped {
            p.move(to: CGPoint(x: w, y: h * 0.22))
            p.addQuadCurve(to: CGPoint(x: w * 0.08, y: h * 0.55), control: CGPoint(x: w * 0.22, y: h * 0.05))
            p.addQuadCurve(to: CGPoint(x: w, y: h * 0.88), control: CGPoint(x: w * 0.35, y: h * 0.95))
            p.closeSubpath()
        } else {
            p.move(to: CGPoint(x: 0, y: h * 0.22))
            p.addQuadCurve(to: CGPoint(x: w * 0.92, y: h * 0.55), control: CGPoint(x: w * 0.78, y: h * 0.05))
            p.addQuadCurve(to: CGPoint(x: 0, y: h * 0.88), control: CGPoint(x: w * 0.65, y: h * 0.95))
            p.closeSubpath()
        }
        return p
    }
}

private struct HappyEyeArc: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.maxY),
            control: CGPoint(x: rect.midX, y: rect.minY - 1.2)
        )
        return path
    }
}

private struct SmileArc: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: rect.midX, y: rect.maxY + 1.2)
        )
        return path
    }
}
