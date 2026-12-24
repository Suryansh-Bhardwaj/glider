import AppKit
import SwiftUI

/// Compact, minimal Skydive-inspired Liquid Glass floating pill.
/// - Voice mode: keeps the capsule sleek with a short few-word status/summary
/// - Text-Only mode: keeps the pill header compact and expands a full, vertically stacked
///   scrollable glass card underneath so long replies are never truncated
struct FloatingPillView: View {
    @Bindable var coordinator: AppCoordinator
    @Namespace private var buddyMorphNS

    var body: some View {
        VStack(spacing: 8) {
            GlassEffectContainer(spacing: 8) {
                ZStack(alignment: .top) {
                    HStack(spacing: 9) {
                        if coordinator.isDrivingScreen {
                            // Morphed cursor badge docked inside the compact bar while cua-driver drives the screen
                            Button {
                                coordinator.bargeInOrToggleMicrophone()
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(Color(red: 0.64, green: 0.41, blue: 0.99).opacity(0.22))
                                        .frame(width: 26, height: 26)
                                    CuaDriverPointerGlyph(width: 14, height: 15, outlineWidth: 1.35)
                                        .offset(x: 1, y: 1)
                                }
                                .matchedGeometryEffect(id: "gliderBuddyMorph", in: buddyMorphNS)
                            }
                            .buttonStyle(.plain)
                            .help("Glider is driving the screen — click to interrupt")
                            .transition(.scale(scale: 0.72).combined(with: .opacity))
                        }

                        pillContent
                            .transition(.identity)
                            .transaction { $0.animation = nil }
                    }
                    .padding(.leading, coordinator.isDrivingScreen ? 8 : 12)
                    .padding(.trailing, 6)
                    .frame(height: 40)
                    .clipShape(Capsule())
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .overlay {
                        Capsule()
                            .strokeBorder(borderGradient, lineWidth: 0.9)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 5)

                    // Expressive Glider Buddy perched neatly on top of the input bar;
                    // smoothly morphs into the cursor badge when cua-driver takes control.
                    if !coordinator.isDrivingScreen {
                        Button {
                            coordinator.bargeInOrToggleMicrophone()
                        } label: {
                            GliderBuddyView(
                                state: coordinator.pillState,
                                audioLevel: coordinator.liveAudioLevel,
                                reflexActive: coordinator.lastReflexBadge != nil,
                                isSpeaking: coordinator.isSpeakingAudio,
                                isActing: coordinator.isDrivingScreen
                            )
                            .matchedGeometryEffect(id: "gliderBuddyMorph", in: buddyMorphNS)
                        }
                        .buttonStyle(.plain)
                        .offset(y: -25)
                        .help(coordinator.canBargeIn ? "Interrupt & Speak" : (coordinator.isListening || coordinator.voiceSessionActive ? "Stop Voice Mode" : "Start Voice Mode"))
                        .transition(.scale(scale: 0.65).combined(with: .opacity))
                    }
                }
            }

            if let attachedCard {
                attachedCard
                    .transition(.opacity.combined(with: .move(edge: .top)).combined(with: .scale(scale: 0.97)))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.78), value: coordinator.isDrivingScreen)
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: coordinator.pillState)
        .animation(.spring(response: 0.25, dampingFraction: 0.86), value: coordinator.lastReflexBadge)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: coordinator.steeringDraft)
        .padding(.top, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.controlActiveState, .key)
    }

    // MARK: - Compact Pill Content

    @ViewBuilder
    private var pillContent: some View {
        switch coordinator.pillState {
        case .idle:
            idleInputBar
        case let .listening(transcript, _):
            listeningBar(transcript: transcript)
        case let .fastAction(title, _):
            fastActionBar(title: title)
        case let .thinking(summary, effort):
            thinkingBar(summary: summary, effort: effort)
        case let .confirmation(request):
            confirmationBar(request: request)
        case let .response(summary, detail, effort):
            responseBar(summary: summary, detail: detail, effort: effort)
        case let .statusBanner(message, isWarning):
            statusBar(message: message, isWarning: isWarning)
        }
    }

    private var idleInputBar: some View {
        HStack(spacing: 8) {
            TextField("Ask Glider…", text: $coordinator.inputText)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 162)
                .onSubmit {
                    coordinator.submitTextInput()
                }

            micButton(isActive: false)
        }
    }

    private func listeningBar(transcript: String) -> some View {
        HStack(spacing: 9) {
            LiveWaveformBars(bars: coordinator.liveWaveBars, level: coordinator.liveAudioLevel)
                .frame(width: 24, height: 18)

            if !transcript.isEmpty {
                Text(transcript)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(minWidth: 64, maxWidth: 210, alignment: .leading)
                    .transition(.opacity)
            }

            if let reflex = coordinator.lastReflexBadge {
                HStack(spacing: 3.5) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9, weight: .bold))
                    Text(reflex)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.mint)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.primary.opacity(0.08), in: Capsule())
                .transition(.scale(scale: 0.88).combined(with: .opacity))
            }

            if coordinator.isPushToTalkActive {
                Text("⌘ PTT")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(.primary.opacity(0.08), in: Capsule())
            }

            micButton(isActive: true)
        }
    }

    private func fastActionBar(title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.mint)

            Text(singleLine(title))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.identity)
                .frame(maxWidth: 200, alignment: .leading)
                .clipped()

            micButton(isActive: coordinator.voiceSessionActive)
        }
    }

    private func thinkingBar(summary: String, effort: ReasoningEffort) -> some View {
        HStack(spacing: 8) {
            if coordinator.isBargeInWatching {
                LiveWaveformBars(bars: coordinator.liveWaveBars, level: coordinator.liveAudioLevel)
                    .frame(width: 18, height: 14)
                    .help("Listening for 'stop' or a redirect")
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.primary)
            }

            Text(singleLine(summary))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.identity)
                .frame(maxWidth: 180, alignment: .leading)
                .clipped()

            if !coordinator.queuedPrompts.isEmpty {
                Text("+\(coordinator.queuedPrompts.count)")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.mint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.primary.opacity(0.08), in: Capsule())
                    .help("\(coordinator.queuedPrompts.count) queued follow-up(s)")
            }

            effortChip(effort)

            glassStopButton {
                coordinator.triggerKillSwitch(source: "Pill")
            }
        }
    }

    private func confirmationBar(request: ConfirmationRequest) -> some View {
        HStack(spacing: 8) {
            Text(request.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: 195, alignment: .leading)

            Button(request.cancelLabel) {
                coordinator.cancelPendingAction()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(.primary.opacity(0.08), in: Capsule())

            Button(request.confirmLabel) {
                coordinator.confirmPendingAction()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3.5)
            .background(.primary.opacity(0.16), in: Capsule())
        }
    }

    private func responseBar(summary: String, detail: String?, effort: ReasoningEffort) -> some View {
        let isVoiceSpeaking = coordinator.lastInputWasVoice && coordinator.spokenRepliesEnabled && !coordinator.shouldShowResponseCard
        let compactHeader = compactPillLabel(for: summary, isVoice: isVoiceSpeaking, hasCard: coordinator.shouldShowResponseCard)

        return HStack(spacing: 8) {
            if isVoiceSpeaking {
                if coordinator.isBargeInWatching {
                    LiveWaveformBars(bars: coordinator.liveWaveBars, level: coordinator.liveAudioLevel)
                        .frame(width: 18, height: 14)
                        .help("Speak to interrupt")
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.cyan)
                }
            }

            Text(compactHeader)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.identity)
                .frame(maxWidth: isVoiceSpeaking ? 150 : 185, alignment: .leading)
                .clipped()

            effortChip(effort)

            if coordinator.shouldShowResponseCard {
                Button {
                    let full = detail ?? summary
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(full, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Copy Reply")
            }

            if !coordinator.voiceSessionActive {
                Button {
                    coordinator.dismissResponse()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }

            if coordinator.canBargeIn && !coordinator.isListening {
                Button {
                    coordinator.bargeInOrToggleMicrophone()
                } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.cyan)
                        .frame(width: 28, height: 28)
                        .background(.primary.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Interrupt & Speak")
            } else {
                micButton(isActive: coordinator.voiceSessionActive)
            }
        }
    }

    private func singleLine(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Keeps the top pill compact:
    /// - Voice mode: crisp 2–5 word status so it never cramps full spoken prose into the capsule
    /// - Card mode (Text-Only / structured): concise header label while the full text lives in the vertical card below
    private func compactPillLabel(for summary: String, isVoice: Bool, hasCard: Bool) -> String {
        let cleaned = singleLine(summary)
        if hasCard {
            let words = cleaned.split(whereSeparator: \.isWhitespace)
            if words.count <= 4 && cleaned.count <= 28 {
                return cleaned
            }
            return words.prefix(4).joined(separator: " ") + "…"
        }
        if isVoice {
            let words = cleaned.split(whereSeparator: \.isWhitespace)
            if words.count <= 5 && cleaned.count <= 34 {
                return cleaned
            }
            return words.prefix(5).joined(separator: " ") + "…"
        }
        return cleaned
    }

    private func statusBar(message: String, isWarning: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: isWarning ? "xmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isWarning ? Color.secondary : Color.mint)

            Text(singleLine(message))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.identity)
                .frame(maxWidth: 230, alignment: .leading)
                .clipped()

            micButton(isActive: coordinator.voiceSessionActive)
        }
    }

    // MARK: - Attached Centered Glass Card (Confirmations, Text-Only Full Replies, Structured Output)

    private var attachedCard: AnyView? {
        if let draft = coordinator.steeringDraft {
            let trimmed = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let promptBinding = Binding<String>(
                get: { coordinator.steeringDraft?.prompt ?? "" },
                set: { coordinator.updateSteeringPrompt($0) }
            )
            return AnyView(
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("STEER ACTIVE RUN · ⌘⌘")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            coordinator.dismissSteeringDraft()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .background(.primary.opacity(0.08), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss")
                    }

                    if draft.isCapturingVoice {
                        HStack(spacing: 8) {
                            LiveWaveformBars(bars: coordinator.liveWaveBars, level: coordinator.liveAudioLevel)
                                .frame(width: 22, height: 16)
                            Text(trimmed.isEmpty ? "Listening… release ⌘ to choose" : trimmed)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(trimmed.isEmpty ? .secondary : .primary)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        TextField("Steer, queue, or pivot…", text: promptBinding)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .onSubmit {
                                if !trimmed.isEmpty {
                                    coordinator.applySteeringSteer()
                                }
                            }
                    }

                    HStack(spacing: 8) {
                        Button {
                            coordinator.applySteeringQueue()
                        } label: {
                            Label("Queue", systemImage: "text.append")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(.primary.opacity(0.09), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(trimmed.isEmpty)
                        .opacity(trimmed.isEmpty ? 0.45 : 1)

                        Button {
                            coordinator.applySteeringSteer()
                        } label: {
                            Label("Steer", systemImage: "arrow.triangle.branch")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(Color.cyan.opacity(0.22), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(trimmed.isEmpty)
                        .opacity(trimmed.isEmpty ? 0.45 : 1)

                        Button {
                            coordinator.applySteeringPivot()
                        } label: {
                            Label("Pivot", systemImage: "bolt.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(Color.orange.opacity(0.22), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(trimmed.isEmpty)
                        .opacity(trimmed.isEmpty ? 0.45 : 1)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(width: 410)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(borderGradient, lineWidth: 0.9)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
            )
        }

        switch coordinator.pillState {
        case let .confirmation(request) where !request.previewSteps.isEmpty:
            return AnyView(
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("DRY-RUN PREVIEW")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(request.previewSteps.count) step\(request.previewSteps.count == 1 ? "" : "s")")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(request.previewSteps.enumerated()), id: \.offset) { idx, step in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("\(idx + 1).")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Text(step)
                                        .font(.system(size: 11.5, weight: .regular))
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 150)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(width: 410)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(borderGradient, lineWidth: 0.9)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
            )

        case let .response(summary, detail, _) where coordinator.shouldShowResponseCard:
            let pinned = coordinator.speechOutputMode == .textOnly && !coordinator.finalResponse.isEmpty
            let fullText = pinned ? coordinator.finalResponse : (detail ?? summary)
            return AnyView(
                ScrollView(.vertical, showsIndicators: true) {
                    Text(fullText)
                        .font(.system(size: 12.5, weight: .regular))
                        .lineSpacing(3.5)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 2)
                }
                .id(fullText)
                .onAppear {
                    if pinned { GliderLogger.shared.info("TextOnly", "renderedChars=\(fullText.count) cardVisible=true") }
                }
                .frame(maxHeight: coordinator.speechOutputMode == .textOnly ? 280 : 180)
                .padding(.horizontal, 15)
                .padding(.vertical, 12)
                .frame(width: coordinator.speechOutputMode == .textOnly ? 440 : 410)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(borderGradient, lineWidth: 0.9)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
            )

        default:
            return nil
        }
    }

    // MARK: - Cohesive Glass Controls

    private func effortChip(_ effort: ReasoningEffort) -> some View {
        Text(effort.rawValue)
            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.primary.opacity(0.08), in: Capsule())
    }

    private func micButton(isActive: Bool) -> some View {
        Group {
            if isActive {
                glassStopButton {
                    coordinator.toggleMicrophone()
                }
            } else {
                Button {
                    coordinator.toggleMicrophone()
                } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.86))
                        .frame(width: 28, height: 28)
                        .background(.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Start Hands-Free Voice Listening")
            }
        }
    }

    private func glassStopButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(.primary.opacity(0.12))
                    .overlay {
                        Circle()
                            .strokeBorder(.primary.opacity(0.24), lineWidth: 1)
                    }

                RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                    .fill(.primary.opacity(0.9))
                    .frame(width: 8.5, height: 8.5)
            }
            .frame(width: 28, height: 28)
        }
        .buttonStyle(.plain)
        .help("Stop (Double-Esc)")
    }

    private var borderGradient: LinearGradient {
        LinearGradient(
            colors: [
                .white.opacity(0.28),
                .white.opacity(0.10),
                .white.opacity(0.16)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

/// Live 4-bar waveform driven directly by decibel-scaled microphone audio history.
private struct LiveWaveformBars: View {
    let bars: [Double]
    let level: Double
    private let centerWeights: [Double] = [0.78, 1.0, 0.94, 0.72]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<4, id: \.self) { index in
                let sample = index < bars.count ? bars[index] : level
                let weighted = min(1.0, max(0.0, sample * centerWeights[index]))
                let barHeight = 4.0 + CGFloat(weighted) * 14.0
                Capsule()
                    .fill(.primary.opacity(0.55 + weighted * 0.45))
                    .frame(width: 3, height: barHeight)
            }
        }
        .animation(.easeOut(duration: 0.06), value: bars)
    }
}
