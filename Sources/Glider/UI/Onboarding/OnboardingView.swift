import AVFoundation
import Speech
import SwiftUI

/// 4-step first-run onboarding wizard with a dark translucent violet aesthetic,
/// animated radial mesh glow, reactive `GliderBuddyView`, `matchedGeometryEffect`
/// step indicator, live permission polling, and voice/CUA self-test waveform.
struct OnboardingView: View {
    enum Step: Int, CaseIterable, Identifiable {
        case welcome = 0
        case permissions = 1
        case model = 2
        case tutorial = 3

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .welcome: return "Welcome"
            case .permissions: return "Permissions"
            case .model: return "Model"
            case .tutorial: return "Self-Test"
            }
        }

        var subtitle: String {
            switch self {
            case .welcome: return "Local-first voice & screen assistant"
            case .permissions: return "Grant macOS access for hands-free control"
            case .model: return "Local Splash / Qwen4 or Keychain cloud API"
            case .tutorial: return "Verify voice output & CUA Driver"
            }
        }

        var symbolName: String {
            switch self {
            case .welcome: return "sparkles"
            case .permissions: return "hand.raised.fill"
            case .model: return "cpu"
            case .tutorial: return "checkmark.shield.fill"
            }
        }
    }

    @Bindable var coordinator: AppCoordinator
    let onFinish: () -> Void

    @Namespace private var stepDotNS
    @State private var currentStep: Step = .welcome
    @State private var isAdvancing = true
    @State private var glowPhase = false
    @State private var waveTick = false
    @State private var permissionPollTask: Task<Void, Never>?

    private let violetPrimary = Color(red: 0.60, green: 0.36, blue: 1.00)
    private let violetDeep = Color(red: 0.38, green: 0.20, blue: 0.88)
    private let violetSoft = Color(red: 0.76, green: 0.56, blue: 1.00)
    private let mintAccent = Color(red: 0.25, green: 0.90, blue: 0.68)

    var body: some View {
        ZStack {
            animatedMeshBackdrop

            VStack(spacing: 0) {
                topHeroAndProgress
                    .padding(.top, 26)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 14)

                // Translucent content card with smooth slide/fade step transitions
                ZStack {
                    ScrollView(.vertical, showsIndicators: false) {
                        stepContent
                            .id(currentStep)
                            .padding(22)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .transition(stepTransition)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.white.opacity(0.055))
                        .background(.ultraThinMaterial.opacity(0.45), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    violetSoft.opacity(0.32),
                                    Color.white.opacity(0.08),
                                    violetPrimary.opacity(0.18)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
                .shadow(color: Color.black.opacity(0.35), radius: 22, y: 10)
                .padding(.horizontal, 24)

                footerBar
                    .padding(.horizontal, 28)
                    .padding(.top, 16)
                    .padding(.bottom, 20)
            }
        }
        .frame(width: 720, height: 580)
        .preferredColorScheme(.dark)
        .onAppear {
            coordinator.refreshAllPermissions()
            coordinator.refreshSplashStatus()
            coordinator.refreshCuaDriverStatus()
            withAnimation(.easeInOut(duration: 5.5).repeatForever(autoreverses: true)) {
                glowPhase = true
            }
            withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                waveTick = true
            }
            startPermissionPollingIfNeeded()
        }
        .onChange(of: currentStep) { _, _ in
            startPermissionPollingIfNeeded()
        }
        .onDisappear {
            permissionPollTask?.cancel()
            permissionPollTask = nil
        }
    }

    // MARK: - Animated Radial Violet Mesh Backdrop

    private var animatedMeshBackdrop: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.06, green: 0.05, blue: 0.12),
                    Color(red: 0.08, green: 0.06, blue: 0.16),
                    Color(red: 0.05, green: 0.04, blue: 0.10)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [
                    violetPrimary.opacity(glowPhase ? 0.34 : 0.22),
                    violetDeep.opacity(0.12),
                    .clear
                ],
                center: glowPhase ? UnitPoint(x: 0.24, y: 0.18) : UnitPoint(x: 0.32, y: 0.26),
                startRadius: 20,
                endRadius: 340
            )
            .blendMode(.screen)

            RadialGradient(
                colors: [
                    Color(red: 0.36, green: 0.22, blue: 0.96).opacity(glowPhase ? 0.24 : 0.34),
                    Color(red: 0.18, green: 0.55, blue: 0.92).opacity(0.08),
                    .clear
                ],
                center: glowPhase ? UnitPoint(x: 0.80, y: 0.78) : UnitPoint(x: 0.72, y: 0.70),
                startRadius: 30,
                endRadius: 360
            )
            .blendMode(.screen)

            if currentStep == .tutorial && (coordinator.isSpeakingAudio || allSelfTestsPassed) {
                RadialGradient(
                    colors: [
                        mintAccent.opacity(0.18),
                        .clear
                    ],
                    center: UnitPoint(x: 0.5, y: 0.18),
                    startRadius: 10,
                    endRadius: 240
                )
                .blendMode(.screen)
                .transition(.opacity)
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Hero Buddy + Glowing Step Progress Dots

    private var topHeroAndProgress: some View {
        HStack(spacing: 16) {
            // Reactive GliderBuddyView badge
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                buddyHaloColor.opacity(coordinator.isSpeakingAudio ? 0.42 : 0.24),
                                .clear
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: 34
                        )
                    )
                    .frame(width: 64, height: 64)
                    .scaleEffect(coordinator.isSpeakingAudio ? (waveTick ? 1.12 : 0.96) : 1.0)

                Circle()
                    .fill(Color.white.opacity(0.07))
                    .overlay(
                        Circle()
                            .strokeBorder(buddyHaloColor.opacity(0.45), lineWidth: 1)
                    )
                    .frame(width: 52, height: 52)

                GliderBuddyView(
                    state: buddyStateForCurrentStep,
                    audioLevel: coordinator.isSpeakingAudio ? (waveTick ? 0.78 : 0.38) : 0.08,
                    reflexActive: buddyCelebrates,
                    isSpeaking: coordinator.isSpeakingAudio,
                    isActing: coordinator.isRunningSelfTest
                )
                .scaleEffect(1.06)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(currentStep == .welcome ? "Welcome to Glider" : currentStep.title)
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)

                    Text("Step \(currentStep.rawValue + 1) of \(Step.allCases.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(violetSoft)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(violetPrimary.opacity(0.18), in: Capsule())
                        .overlay(Capsule().strokeBorder(violetSoft.opacity(0.28), lineWidth: 0.75))
                }

                Text(currentStep.subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.white.opacity(0.68))
            }

            Spacer()

            // Glowing step progress pills with matchedGeometryEffect
            HStack(spacing: 6) {
                ForEach(Step.allCases) { step in
                    let isCurrent = step == currentStep
                    let isDone = step.rawValue < currentStep.rawValue
                    Button {
                        goToStep(step)
                    } label: {
                        ZStack {
                            if isCurrent {
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: [violetSoft, violetPrimary],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .matchedGeometryEffect(id: "activeStepGlow", in: stepDotNS)
                                    .shadow(color: violetPrimary.opacity(0.75), radius: 8, y: 0)
                            } else {
                                Capsule()
                                    .fill(isDone ? mintAccent.opacity(0.75) : Color.white.opacity(0.18))
                            }
                        }
                        .frame(width: isCurrent ? 28 : 10, height: 10)
                    }
                    .buttonStyle(.plain)
                    .help(step.title)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8))
        }
    }

    // MARK: - Step Transitions & Buddy State

    private var stepTransition: AnyTransition {
        let insertionEdge: Edge = isAdvancing ? .trailing : .leading
        let removalEdge: Edge = isAdvancing ? .leading : .trailing
        return .asymmetric(
            insertion: .move(edge: insertionEdge).combined(with: .opacity),
            removal: .move(edge: removalEdge).combined(with: .opacity)
        )
    }

    private var buddyStateForCurrentStep: AssistantState {
        switch currentStep {
        case .welcome:
            return .idle
        case .permissions:
            return allPermissionsGranted
                ? .fastAction(title: "All set!", detail: "")
                : .thinking(summary: "Waiting for permissions…", effort: .low)
        case .model:
            if case .checking = coordinator.splashStatus {
                return .thinking(summary: "Testing connection…", effort: .low)
            }
            if case .online = coordinator.splashStatus {
                return .response(summary: "Connected", detail: nil, effort: .low)
            }
            return .idle
        case .tutorial:
            if coordinator.isRunningSelfTest {
                return .thinking(summary: "Running self-test…", effort: .low)
            }
            return .response(summary: "Ready to glide!", detail: nil, effort: .low)
        }
    }

    private var buddyCelebrates: Bool {
        (currentStep == .permissions && allPermissionsGranted)
            || (currentStep == .tutorial && !coordinator.isRunningSelfTest && !coordinator.isSpeakingAudio)
    }

    private var buddyHaloColor: Color {
        if coordinator.isSpeakingAudio || buddyCelebrates {
            return mintAccent
        }
        return violetPrimary
    }

    private var allPermissionsGranted: Bool {
        coordinator.accessibilityTrusted
            && coordinator.screenRecordingGranted
            && coordinator.microphoneStatus == .authorized
            && coordinator.speechRecognitionStatus == .authorized
    }

    private var allSelfTestsPassed: Bool {
        !coordinator.selfTestResults.isEmpty
            && coordinator.selfTestResults.allSatisfy { $0.status == .passed }
    }

    // MARK: - Step Content

    @ViewBuilder
    private var stepContent: some View {
        switch currentStep {
        case .welcome:
            welcomeStep
        case .permissions:
            permissionsStep
        case .model:
            modelStep
        case .tutorial:
            tutorialStep
        }
    }

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [violetPrimary.opacity(0.32), violetDeep.opacity(0.24)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(violetSoft.opacity(0.45), lineWidth: 1)
                        )
                        .frame(width: 54, height: 54)
                        .shadow(color: violetPrimary.opacity(0.42), radius: 12, y: 4)

                    CuaDriverPointerGlyph(width: 24, height: 26, outlineWidth: 1.8)
                        .offset(x: 1, y: 1)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Your fast, local-first macOS copilot")
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("Glider sees, speaks, and acts across your apps — while keeping your voice, screen, and credentials under your control.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.white.opacity(0.70))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(spacing: 10) {
                featureCard(
                    icon: "lock.shield.fill",
                    tint: violetSoft,
                    title: "Local-First Privacy",
                    detail: "On-device Apple SpeechAnalyzer transcription, local Kokoro-82M CoreML neural voice, and your local Splash / Qwen4 server by default."
                )
                featureCard(
                    icon: "cursorarrow.motionlines",
                    tint: Color(red: 0.56, green: 0.74, blue: 1.0),
                    title: "Non-Intrusive Background Control",
                    detail: "Targets windows via Cua Driver and macOS Accessibility first so Glider works smoothly without hijacking your physical mouse."
                )
                featureCard(
                    icon: "key.fill",
                    tint: mintAccent,
                    title: "Optional Cloud Models in macOS Keychain",
                    detail: "Switch anytime to OpenAI, Anthropic, or Gemini with API keys stored exclusively in your macOS Keychain."
                )
            }
        }
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("macOS Privacy & Control")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("Grant only what you need. Checkmarks light up automatically as you enable each toggle in System Settings.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.white.opacity(0.68))
                }
                Spacer()
                Button {
                    coordinator.refreshAllPermissions()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.09), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 9) {
                permissionRow(
                    icon: "figure.walk.circle.fill",
                    title: "Accessibility / System & App Protection Override",
                    detail: "Global Double-Esc kill switch, Double-Tap ⌘ push-to-talk, and native AX element control.",
                    granted: coordinator.accessibilityTrusted,
                    actionTitle: "Open Accessibility"
                ) {
                    GlobalKillSwitch.openAccessibilitySettings()
                }

                permissionRow(
                    icon: "rectangle.dashed.badge.record",
                    title: "Screen & System Audio Recording",
                    detail: "Fallback visual grounding when Accessibility doesn't expose canvas or web-game controls.",
                    granted: coordinator.screenRecordingGranted,
                    actionTitle: "Grant / Open"
                ) {
                    coordinator.requestScreenRecordingPermission()
                }

                permissionRow(
                    icon: "mic.fill",
                    title: "Microphone",
                    detail: "Hands-free voice commands and Double-Tap ⌘ push-to-talk.",
                    granted: coordinator.microphoneStatus == .authorized,
                    actionTitle: coordinator.microphoneStatus == .notDetermined ? "Allow Mic" : "Open Settings"
                ) {
                    if coordinator.microphoneStatus == .notDetermined {
                        coordinator.requestMicrophonePermission()
                    } else {
                        coordinator.openPrivacyPane("Privacy_Microphone")
                    }
                }

                permissionRow(
                    icon: "waveform",
                    title: "Speech Recognition",
                    detail: "On-device Apple SpeechAnalyzer transcription with zero audio leaving your Mac.",
                    granted: coordinator.speechRecognitionStatus == .authorized,
                    actionTitle: coordinator.speechRecognitionStatus == .notDetermined ? "Allow Speech" : "Open Settings"
                ) {
                    if coordinator.speechRecognitionStatus == .notDetermined {
                        coordinator.requestSpeechRecognitionPermission()
                    } else {
                        coordinator.openPrivacyPane("Privacy_SpeechRecognition")
                    }
                }
            }
        }
    }

    private var modelStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Choose Your Reasoning Engine")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Glider defaults to your local Splash / Qwen4 server. You can also connect OpenAI, Anthropic, or Gemini — API keys are stored in macOS Keychain.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.68))
            }

            // 2-row provider preset selector: local presets on row 1, cloud/custom presets on row 2
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach([APIProviderPreset.localSplash, .ollama, .lmStudio]) { preset in
                        presetButton(preset)
                    }
                }
                HStack(spacing: 8) {
                    ForEach([APIProviderPreset.openAI, .anthropic, .gemini, .custom]) { preset in
                        presetButton(preset)
                    }
                }
            }

            if coordinator.selectedProviderPreset == .custom {
                Text("Connect any OpenAI-compatible endpoint (vLLM, OpenRouter, Together, or a self-hosted server).")
                    .font(.system(size: 11.5))
                    .foregroundStyle(violetSoft.opacity(0.9))
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            VStack(alignment: .leading, spacing: 10) {
                styledInputField(label: "Endpoint Base URL") {
                    TextField("Base URL", text: $coordinator.splashBaseURLText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                }

                if !coordinator.selectedProviderPreset.isLocal {
                    styledInputField(label: "API Key (Saved in macOS Keychain)") {
                        SecureField(coordinator.selectedProviderPreset.apiKeyPlaceholder, text: $coordinator.backendAPIKeyText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, design: .monospaced))
                    }
                }

                styledInputField(label: "Model ID (optional for local servers)") {
                    TextField("Auto-detected from server", text: $coordinator.backendModelOverrideText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                }
            }

            HStack(spacing: 12) {
                violetPrimaryButton(title: "Save & Test Connection", icon: "bolt.horizontal.fill") {
                    coordinator.applySplashBaseURL()
                }

                if coordinator.hasStoredKeychainAPIKey {
                    Label("Key in Keychain", systemImage: "key.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(mintAccent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(mintAccent.opacity(0.14), in: Capsule())
                }

                Spacer()

                HStack(spacing: 6) {
                    Circle()
                        .fill(splashStatusColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: splashStatusColor.opacity(0.7), radius: 4)
                    Text(coordinator.splashStatus.shortLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.78))
                }
            }
        }
    }

    private var tutorialStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Shortcuts, Voice & CUA Self-Test")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Run a quick check to confirm your backend, Cua Driver targeting, and Kokoro-82M voice are ready. You can re-run this anytime in Settings → Shortcuts & Diagnostics.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.68))
            }

            HStack(spacing: 10) {
                shortcutCard(keys: "Double-Tap ⌘", subtitle: "Hold to speak, release to send")
                shortcutCard(keys: "Double-Esc", subtitle: "Instant kill switch & clear")
                shortcutCard(keys: "⌘,", subtitle: "Open Glider Settings")
            }

            HStack(spacing: 10) {
                Button {
                    coordinator.runSelfTest(openDiagnosticsTab: false)
                } label: {
                    HStack(spacing: 7) {
                        if coordinator.isRunningSelfTest {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                            Text("Running Self-Test…")
                        } else {
                            Image(systemName: "checkmark.shield.fill")
                            Text("Run CUA Self-Test")
                        }
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        LinearGradient(
                            colors: [violetPrimary, violetDeep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(violetSoft.opacity(0.45), lineWidth: 0.9)
                    )
                    .shadow(color: violetPrimary.opacity(0.38), radius: 10, y: 3)
                }
                .buttonStyle(.plain)
                .disabled(coordinator.isRunningSelfTest)

                Button {
                    coordinator.testSelectedVoice()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: coordinator.isSpeakingAudio ? "waveform" : "speaker.wave.2.fill")
                            .foregroundStyle(coordinator.isSpeakingAudio ? mintAccent : violetSoft)
                        Text(coordinator.isSpeakingAudio ? "Speaking…" : "Test Kokoro Voice")
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(coordinator.isSpeakingAudio ? mintAccent.opacity(0.55) : Color.white.opacity(0.14), lineWidth: 0.9)
                    )
                }
                .buttonStyle(.plain)

                Spacer()

                if coordinator.isSpeakingAudio || coordinator.isRunningSelfTest {
                    livePulseWaveform(
                        tint: coordinator.isSpeakingAudio ? mintAccent : violetSoft,
                        label: coordinator.isSpeakingAudio ? "Kokoro Audio" : "Testing CUA"
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: coordinator.isSpeakingAudio)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: coordinator.isRunningSelfTest)

            if !coordinator.selfTestResults.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(coordinator.selfTestResults) { step in
                        HStack(alignment: .top, spacing: 9) {
                            statusIcon(for: step.status)
                                .frame(width: 16, height: 16)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(step.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text(step.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.white.opacity(0.66))
                            }
                            Spacer()
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8)
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 12) {
            if currentStep != .welcome {
                Button {
                    if let prev = Step(rawValue: currentStep.rawValue - 1) {
                        goToStep(prev)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Back")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(Color.white.opacity(0.84))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer()

            Button("Skip Setup") {
                coordinator.completeOnboarding()
                onFinish()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.55))
            .padding(.horizontal, 8)

            if currentStep == .tutorial {
                violetPrimaryButton(title: "Finish & Start Gliding", icon: "sparkles") {
                    coordinator.completeOnboarding()
                    onFinish()
                }
            } else {
                violetPrimaryButton(title: "Continue", icon: "arrow.right") {
                    if let next = Step(rawValue: currentStep.rawValue + 1) {
                        goToStep(next)
                    }
                }
            }
        }
    }

    // MARK: - Helpers & Styled Subcomponents

    private func goToStep(_ step: Step) {
        guard step != currentStep else { return }
        isAdvancing = step.rawValue > currentStep.rawValue
        withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
            currentStep = step
        }
    }

    private func startPermissionPollingIfNeeded() {
        permissionPollTask?.cancel()
        guard currentStep == .permissions else {
            permissionPollTask = nil
            return
        }
        permissionPollTask = Task { @MainActor in
            while !Task.isCancelled && currentStep == .permissions {
                coordinator.refreshAllPermissions()
                try? await Task.sleep(for: .milliseconds(1400))
            }
        }
    }

    private func presetButtonLabel(_ preset: APIProviderPreset) -> String {
        preset == .custom ? "Custom" : preset.displayName
    }

    private func presetButton(_ preset: APIProviderPreset) -> some View {
        let selected: Bool = coordinator.selectedProviderPreset == preset
        let labelText: String = presetButtonLabel(preset)
        let textColor: Color = selected ? .white : Color.white.opacity(0.76)
        let fillColor: Color = selected ? violetPrimary.opacity(0.32) : Color.white.opacity(0.06)
        let strokeColor: Color = selected ? violetSoft.opacity(0.65) : Color.white.opacity(0.10)
        let fontWeight: Font.Weight = selected ? .semibold : .medium
        let pillShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                coordinator.selectProviderPreset(preset)
            }
        } label: {
            Text(labelText)
                .font(.system(size: 12, weight: fontWeight))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34, alignment: .center)
                .background(fillColor, in: pillShape)
                .overlay(pillShape.strokeBorder(strokeColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var splashStatusColor: Color {
        switch coordinator.splashStatus {
        case .online: return mintAccent
        case .checking: return Color(red: 0.48, green: 0.72, blue: 1.0)
        case .offline: return .orange
        case .unknown: return .secondary
        }
    }

    private func violetPrimaryButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8.5)
            .background(
                LinearGradient(
                    colors: [violetPrimary, violetDeep],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(violetSoft.opacity(0.50), lineWidth: 0.9)
            )
            .shadow(color: violetPrimary.opacity(0.45), radius: 12, y: 4)
        }
        .buttonStyle(.plain)
    }

    private func featureCard(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.15))
                    .frame(width: 34, height: 34)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.system(size: 11.8))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.8)
        )
    }

    private func permissionRow(
        icon: String,
        title: String,
        detail: String,
        granted: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(granted ? mintAccent.opacity(0.20) : Color.orange.opacity(0.14))
                    .frame(width: 30, height: 30)
                Image(systemName: granted ? "checkmark.circle.fill" : icon)
                    .font(.system(size: granted ? 16 : 13.5, weight: .semibold))
                    .foregroundStyle(granted ? mintAccent : Color.orange)
                    .scaleEffect(granted ? 1.0 : 0.92)
                    .shadow(color: granted ? mintAccent.opacity(0.55) : .clear, radius: 6)
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.62), value: granted)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            if granted {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                    Text("Granted")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(mintAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(mintAccent.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(mintAccent.opacity(0.32), lineWidth: 0.75))
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            } else {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(violetPrimary.opacity(0.32), in: Capsule())
                        .overlay(Capsule().strokeBorder(violetSoft.opacity(0.45), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(granted ? mintAccent.opacity(0.06) : Color.white.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(granted ? mintAccent.opacity(0.28) : Color.white.opacity(0.09), lineWidth: 0.85)
        )
        .animation(.spring(response: 0.34, dampingFraction: 0.78), value: granted)
    }

    private func styledInputField<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.62))
            content()
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.black.opacity(0.28))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.85)
                )
        }
    }

    private func shortcutCard(keys: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(keys)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(violetSoft)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.68))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(violetPrimary.opacity(0.22), lineWidth: 0.85)
        )
    }

    private func livePulseWaveform(tint: Color, label: String) -> some View {
        let heights: [CGFloat] = waveTick ? [8, 18, 12, 20, 10] : [14, 9, 19, 11, 16]
        return HStack(spacing: 8) {
            HStack(spacing: 3) {
                ForEach(0..<5, id: \.self) { idx in
                    Capsule()
                        .fill(tint)
                        .frame(width: 3, height: heights[idx])
                        .shadow(color: tint.opacity(0.6), radius: 3)
                }
            }
            .frame(height: 22)
            .animation(.easeInOut(duration: 0.38).repeatForever(autoreverses: true), value: waveTick)

            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.32), lineWidth: 0.8))
    }

    @ViewBuilder
    private func statusIcon(for status: SelfTestStepStatus) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle").foregroundStyle(Color.white.opacity(0.4))
        case .running:
            ProgressView().controlSize(.mini).tint(violetSoft)
        case .passed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(mintAccent)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }
}
