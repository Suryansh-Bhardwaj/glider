import KeyboardShortcuts
import SwiftUI

/// Native Settings view with a fixed-width left sidebar organized into General, Model, Voice, and Shortcuts & Diagnostics.
struct SettingsView: View {
    @Bindable var coordinator: AppCoordinator
    @State private var showNoThinkingWarning = false
    @State private var previousEffort: ReasoningEffort = .low

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, idealWidth: 780, minHeight: 540, idealHeight: 560)
        .onAppear {
            previousEffort = coordinator.thinkingLevelPreference.fixedEffort
            coordinator.refreshAccessibilityStatus()
            coordinator.refreshSplashStatus()
            coordinator.refreshCuaDriverStatus()
            coordinator.refreshConversationTurnCount()
            coordinator.refreshKokoroStatus()
        }
        .alert("Enable None / No Thinking?", isPresented: $showNoThinkingWarning) {
            Button("Enable No Thinking", role: .destructive) {
                coordinator.thinkingLevelPreference = .none
                previousEffort = .off
            }
            Button("Cancel", role: .cancel) {
                coordinator.thinkingLevelPreference = ThinkingLevelPreference.from(effort: previousEffort)
            }
        } message: {
            Text("No-thinking mode is the fastest (\"blazing\") option, skips reasoning checks, and can take unpredictable actions without asking first.")
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(SettingsTab.allCases) { tab in
                let isSelected = coordinator.selectedSettingsTab == tab
                Button {
                    coordinator.selectedSettingsTab = tab
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            .frame(width: 18, alignment: .center)

                        Text(tab.title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .lineLimit(1)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 14)
        .frame(width: 196)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch coordinator.selectedSettingsTab {
        case .general:
            generalTab
        case .model:
            modelTab
        case .voice:
            voiceTab
        case .diagnostics:
            diagnosticsTab
        }
    }

    // MARK: - General Tab

    private var generalTab: some View {
        Form {
            Section("Floating Pill") {
                HStack {
                    Text(coordinator.isPillVisible ? "Pill is currently visible" : "Pill is currently hidden")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(coordinator.isPillVisible ? "Hide Pill" : "Show Pill") {
                        coordinator.togglePill()
                    }
                    Button("Clear Overlay") {
                        coordinator.clearOverlay(recordUndo: true)
                    }
                }
            }

            Section("Execution Mode") {
                Picker("Execution Mode", selection: $coordinator.executionMode) {
                    ForEach(ExecutionMode.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(coordinator.executionMode.summaryDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Text("You can also override this per prompt by saying \"in the background\" or \"in the foreground\".")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            Section("Background Control (Cua Driver)") {
                HStack(spacing: 8) {
                    Circle()
                        .fill(cuaStatusColor)
                        .frame(width: 8, height: 8)

                    Text(coordinator.cuaDriverStatus.shortLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer()

                    Button("Refresh") {
                        coordinator.refreshCuaDriverStatus()
                    }
                }

                Text("Uses CuaDriver.app for AX-first background actions without moving your physical mouse; falls back to native macOS AX when offline.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("Software Updates") {
                Toggle("Automatically check for updates", isOn: $coordinator.automaticallyChecksForUpdates)
                HStack {
                    Text(coordinator.isSparkleConfigured ? "Sparkle auto-updates active" : "Update feed placeholder configured (set SUFeedURL & SUPublicEDKey to enable live checks)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Check for Updates…") {
                        coordinator.checkForUpdates()
                    }
                }
            }

            Section("Session Memory") {
                HStack(spacing: 8) {
                    Text("Short-Term Memory: \(coordinator.conversationTurnCount) turn\(coordinator.conversationTurnCount == 1 ? "" : "s") active")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear Memory") {
                        coordinator.clearConversationMemory()
                    }
                    .disabled(coordinator.conversationTurnCount == 0)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Model Tab

    private var modelTab: some View {
        Form {
            Section("OpenAI-Compatible Backend & Keychain Presets") {
                Picker("Provider Preset", selection: providerPresetBinding) {
                    ForEach(APIProviderPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }

                HStack(spacing: 8) {
                    TextField("Base URL", text: $coordinator.splashBaseURLText)
                        .font(.system(.body, design: .monospaced))
                        .onSubmit {
                            coordinator.applySplashBaseURL()
                        }

                    Button("Apply & Test") {
                        coordinator.applySplashBaseURL()
                    }
                }

                HStack(spacing: 8) {
                    SecureField(coordinator.selectedProviderPreset.apiKeyPlaceholder, text: $coordinator.backendAPIKeyText)
                        .font(.system(.body, design: .monospaced))
                        .onSubmit {
                            coordinator.applySplashBaseURL()
                        }

                    if coordinator.hasStoredKeychainAPIKey {
                        Button("Clear Key", role: .destructive) {
                            coordinator.clearCurrentPresetAPIKey()
                        }
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: coordinator.hasStoredKeychainAPIKey ? "key.fill" : "lock.shield")
                        .font(.system(size: 11))
                        .foregroundStyle(coordinator.hasStoredKeychainAPIKey ? .green : .secondary)
                    Text(coordinator.hasStoredKeychainAPIKey ? "API key stored securely in macOS Keychain for \(coordinator.selectedProviderPreset.shortLabel)." : "API keys are stored exclusively in macOS Keychain (never UserDefaults).")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                TextField("Model ID (optional, auto-detected if blank)", text: $coordinator.backendModelOverrideText)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit {
                        coordinator.applySplashBaseURL()
                    }

                HStack(spacing: 8) {
                    Circle()
                        .fill(splashStatusColor)
                        .frame(width: 8, height: 8)

                    Text(coordinator.splashStatus.shortLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer()

                    Button("Refresh") {
                        coordinator.refreshSplashStatus()
                    }
                }
            }

            Section("Reasoning Effort") {
                Picker("Reasoning Effort", selection: reasoningEffortBinding) {
                    ForEach(coordinator.availableReasoningEfforts) { effort in
                        Text(effort.displayName).tag(effort)
                    }
                }

                Text(coordinator.thinkingLevelPreference.summaryDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(coordinator.thinkingLevelPreference == .none ? .orange : .secondary)
            }

            Section("Memory") {
                HStack(spacing: 8) {
                    Text("\(coordinator.conversationTurnCount) turn\(coordinator.conversationTurnCount == 1 ? "" : "s") in active memory")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear Memory") {
                        coordinator.clearConversationMemory()
                    }
                    .disabled(coordinator.conversationTurnCount == 0)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Voice Tab

    private var voiceTab: some View {
        Form {
            Section("Voice Input Trigger") {
                Picker("Trigger Mode", selection: $coordinator.voiceTriggerMode) {
                    ForEach(VoiceTriggerMode.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)

                Text(coordinator.voiceTriggerMode.summaryDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                if coordinator.voiceTriggerMode != .pushToTalkOnly && coordinator.speechOutputMode != .textOnly {
                    Text("Tip: Continuous always-on listening activates when Speech Output Mode is set to Text-Only.")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }

            Section("Speech Output") {
                Picker("Speech Output Mode", selection: $coordinator.speechOutputMode) {
                    ForEach(SpeechOutputMode.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(speechModeDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                if coordinator.speechOutputMode != .textOnly {
                    Picker("Voice Engine", selection: $coordinator.voiceEngine) {
                        ForEach(VoiceEngine.allCases) { engine in
                            Text(engine.displayName).tag(engine)
                        }
                    }
                    .pickerStyle(.segmented)

                    if coordinator.voiceEngine == .kokoro {
                        HStack(spacing: 8) {
                            Picker("Kokoro Voice", selection: $coordinator.selectedKokoroVoiceID) {
                                ForEach(KokoroVoicePreset.curated) { preset in
                                    Text(preset.displayName).tag(preset.id)
                                }
                            }

                            Button("Test Voice") {
                                coordinator.testSelectedVoice()
                            }
                        }

                        HStack(spacing: 8) {
                            kokoroStatusIndicator
                            Text(coordinator.kokoroAssetStatus.label)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer()
                            if case .downloadingVoice = coordinator.kokoroAssetStatus {
                                ProgressView()
                                    .controlSize(.small)
                            } else if !coordinator.isSelectedKokoroVoiceDownloaded {
                                Button("Download Voice") {
                                    coordinator.downloadSelectedKokoroVoice()
                                }
                                .controlSize(.small)
                            }
                        }

                        if !coordinator.areKokoroWeightsInstalled {
                            Text("Kokoro CoreML ANE weights are loaded from ~/Library/Caches/Kokoro/CoreML_ANE/segmented/ (+ config.json). Until installed, Glider automatically falls back to the built-in System voice.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    } else {
                        HStack(spacing: 8) {
                            Picker("Voice", selection: $coordinator.selectedVoiceID) {
                                ForEach(coordinator.availableVoices) { option in
                                    Text(option.displayName).tag(option.id)
                                }
                            }

                            Button("Test Voice") {
                                coordinator.testSelectedVoice()
                            }
                        }
                    }

                    Toggle("Disable voice barge-in on speakers (mute mic while speaking)", isOn: $coordinator.disableVoiceBargeInOnSpeakers)
                    Toggle("Always show text response cards during voice mode", isOn: $coordinator.showTextCardsDuringVoice)
                }

                Toggle("Use hardware AEC (experimental)", isOn: $coordinator.useHardwareAEC)
                Text("Off by default. Leave off if the built-in microphone stops transcribing. Speaker gating works independently.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Shortcuts & Diagnostics Tab

    private var diagnosticsTab: some View {
        Form {
            Section("Global Shortcuts") {
                KeyboardShortcuts.Recorder("Toggle Floating Pill:", name: .toggleAssistant)
                KeyboardShortcuts.Recorder("Push-to-Interrupt & Listen:", name: .pushToInterrupt)
                KeyboardShortcuts.Recorder("Click-Through Highlight Demo:", name: .demoHighlight)
                KeyboardShortcuts.Recorder("Emergency Kill Switch:", name: .emergencyKillSwitch)
            }

            Section("Kill Switch & Permissions") {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: coordinator.accessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(coordinator.accessibilityTrusted ? .green : .orange)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(coordinator.accessibilityTrusted ? "Global Double-Esc & Native AX Active" : "Accessibility Permission Needed (Optional with Cua Driver)")
                            .font(.system(size: 12.5, weight: .medium))
                        Text(
                            coordinator.accessibilityTrusted
                                ? "Press Esc twice anywhere to abort active work and clear overlays."
                                : "Grant Accessibility for global Double-Esc and native AX fallback."
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !coordinator.accessibilityTrusted {
                        Button("Open Settings") {
                            GlobalKillSwitch.openAccessibilitySettings()
                        }
                    }

                    Button("Refresh") {
                        coordinator.refreshAccessibilityStatus()
                    }
                }
            }

            Section("Self-Test") {
                HStack {
                    Button {
                        coordinator.runSelfTest(openDiagnosticsTab: false)
                    } label: {
                        if coordinator.isRunningSelfTest {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Running Self-Test…")
                            }
                        } else {
                            Label("Run Self-Test", systemImage: "checkmark.shield")
                        }
                    }
                    .disabled(coordinator.isRunningSelfTest)

                    Spacer()

                    Text("Checks backend, driver/AX, cursor & readback")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                if !coordinator.selfTestResults.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(coordinator.selfTestResults) { step in
                            HStack(alignment: .top, spacing: 8) {
                                selfTestIcon(for: step.status)
                                    .frame(width: 16, height: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(step.title)
                                        .font(.system(size: 12, weight: .medium))
                                    if !step.detail.isEmpty {
                                        Text(step.detail)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("Setup Wizard, Logs & Demos") {
                HStack {
                    Button {
                        coordinator.openOnboarding()
                    } label: {
                        Label("Run Setup Wizard…", systemImage: "sparkles")
                    }
                    Spacer()
                    Text("Re-run welcome, permissions, model & self-test")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Text("Diagnostics log: ~/Desktop/Glider/Logs/glider.log")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)

                HStack(spacing: 8) {
                    Button("Highlight Demo") {
                        coordinator.triggerClickThroughHighlightDemo()
                    }
                    .controlSize(.small)
                    Button("State Walkthrough") {
                        coordinator.triggerFullWalkthroughDemo()
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Helpers

    private var providerPresetBinding: Binding<APIProviderPreset> {
        Binding(
            get: { coordinator.selectedProviderPreset },
            set: { coordinator.selectProviderPreset($0) }
        )
    }

    private var reasoningEffortBinding: Binding<ReasoningEffort> {
        Binding(
            get: { coordinator.thinkingLevelPreference.fixedEffort },
            set: { newValue in
                if newValue == .off && coordinator.thinkingLevelPreference != .none {
                    previousEffort = coordinator.thinkingLevelPreference.fixedEffort
                    showNoThinkingWarning = true
                } else {
                    coordinator.thinkingLevelPreference = ThinkingLevelPreference.from(effort: newValue)
                    previousEffort = newValue
                }
            }
        )
    }

    @ViewBuilder
    private func selfTestIcon(for status: SelfTestStepStatus) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle")
                .foregroundStyle(.secondary)
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .passed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    private var speechModeDescription: String {
        switch coordinator.speechOutputMode {
        case .auto:
            return "Speaks replies when you use voice; shows text cards when you type."
        case .voiceOnly:
            return "Speaks all replies aloud and keeps the pill compact unless confirming an action or showing structured output."
        case .textOnly:
            return "Never speaks aloud — expands a clean vertical scrollable card under the pill and enables continuous listening."
        }
    }

    private var splashStatusColor: Color {
        switch coordinator.splashStatus {
        case .online: return .green
        case .checking: return .blue
        case .offline: return .orange
        case .unknown: return .secondary
        }
    }

    private var cuaStatusColor: Color {
        switch coordinator.cuaDriverStatus {
        case .online: return .green
        case .checking: return .blue
        case .offline: return .orange
        case .unknown: return .secondary
        }
    }

    @ViewBuilder
    private var kokoroStatusIndicator: some View {
        switch coordinator.kokoroAssetStatus {
        case .ready:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .downloadingVoice:
            Image(systemName: "arrow.down.circle")
                .foregroundStyle(.blue)
        case .voiceMissing, .weightsMissing:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }
}
