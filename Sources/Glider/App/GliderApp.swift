import AppKit
import Sparkle
import SwiftUI

@main
@MainActor
final class GliderAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let coordinator = AppCoordinator()
    private var updaterController: SPUStandardUpdaterController?
    private var statusItem: NSStatusItem?
    private var pillPanel: FloatingPillPanel?
    private var overlayWindow: OverlayCanvasWindow?
    private var threeDOverlayWindow: ThreeDOverlayWindow?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var thinkingTierMenu: NSMenu?
    private var voiceTextModeMenu: NSMenu?
    private var executionModeMenu: NSMenu?

    static func main() {
        let app = NSApplication.shared
        let delegate = GliderAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupSparkleUpdater()
        setupMainMenu()
        setupWindows()
        setupStatusBarMenu()
        bindCoordinator()

        coordinator.startServices()
        pillPanel?.showAnimated()

        if !coordinator.hasCompletedOnboarding {
            openOnboardingWindow()
        }
    }

    /// Initializes Sparkle 2 safely: starts automatic background update checks only when a real
    /// EdDSA public key and feed URL are present in Info.plist so placeholder builds never crash
    /// or pop startup error alerts.
    private func setupSparkleUpdater() {
        let info = Bundle.main.infoDictionary
        let feedURL = (info?["SUFeedURL"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pubKey = (info?["SUPublicEDKey"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasLiveConfig = !feedURL.isEmpty
            && !feedURL.hasPrefix("REPLACE_WITH_")
            && !pubKey.isEmpty
            && !pubKey.hasPrefix("REPLACE_WITH_")

        coordinator.isSparkleConfigured = hasLiveConfig

        let controller = SPUStandardUpdaterController(
            startingUpdater: hasLiveConfig,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        if hasLiveConfig {
            controller.updater.automaticallyChecksForUpdates = coordinator.automaticallyChecksForUpdates
        }
        self.updaterController = controller
    }

    /// Installs a standard Edit menu on `NSApp.mainMenu` so ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z / ⇧⌘Z
    /// work in Settings and all responder-chain text inputs even under `.accessory` activation policy.
    private func setupMainMenu() {
        let mainMenu = NSMenu(title: "MainMenu")

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Glider")
        let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(handleCheckForUpdates), keyEquivalent: "")
        updateItem.target = self
        appMenu.addItem(updateItem)
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Glider", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")

        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        undoItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(undoItem)

        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)

        editMenu.addItem(.separator())

        let cutItem = NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        cutItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(cutItem)

        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        pasteItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(pasteItem)

        editMenu.addItem(.separator())

        let selectAllItem = NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        selectAllItem.keyEquivalentModifierMask = [.command]
        editMenu.addItem(selectAllItem)

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stopServices()
    }

    // MARK: - Window Setup

    private func setupWindows() {
        let overlay = OverlayCanvasWindow(coordinator: coordinator)
        let threeD = ThreeDOverlayWindow()
        let pill = FloatingPillPanel(coordinator: coordinator)

        self.overlayWindow = overlay
        self.threeDOverlayWindow = threeD
        self.pillPanel = pill
    }

    private func bindCoordinator() {
        coordinator.onVisibilityChanged = { [weak self] visible in
            if visible {
                self?.pillPanel?.showAnimated()
            } else {
                self?.pillPanel?.hideAnimated()
            }
        }

        coordinator.onOverlayContentChanged = { [weak self] hasContent in
            self?.overlayWindow?.updateVisibility(hasContent: hasContent)
        }

        coordinator.activeScreenFrameProvider = { [weak self] in
            self?.overlayWindow?.alignToActiveScreen()
                ?? CGRect(origin: .zero, size: NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900))
        }

        coordinator.globalPointToCanvasConverter = { [weak self] globalPoint in
            self?.overlayWindow?.convertGlobalTopLeftPointToCanvas(globalPoint) ?? globalPoint
        }

        coordinator.globalRectToCanvasConverter = { [weak self] globalRect in
            self?.overlayWindow?.convertGlobalTopLeftRectToCanvas(globalRect) ?? globalRect
        }

        coordinator.cursorTopLeftProvider = { [weak self] in
            self?.overlayWindow?.cursorLocationInCanvas()
        }

        coordinator.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }

        coordinator.onOpenOnboarding = { [weak self] in
            self?.openOnboardingWindow()
        }

        coordinator.onCheckForUpdates = { [weak self] in
            self?.handleCheckForUpdates()
        }

        coordinator.onSetAutomaticallyChecksForUpdates = { [weak self] enabled in
            guard let self, self.coordinator.isSparkleConfigured else { return }
            self.updaterController?.updater.automaticallyChecksForUpdates = enabled
        }

        coordinator.onThreeDCommand = { [weak self] command in
            self?.threeDOverlayWindow?.handle(command) ?? .failure("3D overlay unavailable.")
        }
    }

    // MARK: - Essential Menu Bar

    private func setupStatusBarMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "wind", accessibilityDescription: "Glider")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Glider — Local macOS Assistant"
        }

        let menu = NSMenu()
        menu.delegate = self

        let micItem = NSMenuItem(title: "Start / Stop Listening (⌘)", action: #selector(handleToggleMic), keyEquivalent: "")
        micItem.target = self
        menu.addItem(micItem)

        menu.addItem(.separator())

        let thinkingMenu = NSMenu()
        thinkingMenu.delegate = self
        self.thinkingTierMenu = thinkingMenu
        let thinkingRoot = NSMenuItem(title: "Thinking Tier", action: nil, keyEquivalent: "")
        thinkingRoot.submenu = thinkingMenu
        menu.addItem(thinkingRoot)

        let voiceTextMenu = NSMenu()
        voiceTextMenu.delegate = self
        self.voiceTextModeMenu = voiceTextMenu
        let voiceTextRoot = NSMenuItem(title: "Voice / Text Mode", action: nil, keyEquivalent: "")
        voiceTextRoot.submenu = voiceTextMenu
        menu.addItem(voiceTextRoot)

        let execMenu = NSMenu()
        execMenu.delegate = self
        self.executionModeMenu = execMenu
        let execRoot = NSMenuItem(title: "Execution Mode", action: nil, keyEquivalent: "")
        execRoot.submenu = execMenu
        menu.addItem(execRoot)

        menu.addItem(.separator())

        let toggleItem = NSMenuItem(title: "Toggle Floating Pill", action: #selector(handleTogglePill), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let clearItem = NSMenuItem(title: "Clear Overlay", action: #selector(handleKillSwitch), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        let clearMemoryItem = NSMenuItem(title: "New Chat / Clear Memory", action: #selector(handleClearMemory), keyEquivalent: "")
        clearMemoryItem.target = self
        menu.addItem(clearMemoryItem)

        menu.addItem(.separator())

        let checkUpdatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(handleCheckForUpdates), keyEquivalent: "")
        checkUpdatesItem.target = self
        menu.addItem(checkUpdatesItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "Quit Glider", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === thinkingTierMenu {
            menu.removeAllItems()
            let currentEffort = coordinator.thinkingLevelPreference.fixedEffort
            for effort in coordinator.availableReasoningEfforts {
                let sub = NSMenuItem(title: effort.displayName, action: #selector(handleSelectThinkingTier(_:)), keyEquivalent: "")
                sub.target = self
                sub.representedObject = effort.rawValue
                sub.state = (effort == currentEffort) ? .on : .off
                menu.addItem(sub)
            }
        } else if menu === voiceTextModeMenu {
            menu.removeAllItems()
            for mode in SpeechOutputMode.allCases {
                let sub = NSMenuItem(title: mode.shortLabel, action: #selector(handleSelectSpeechMode(_:)), keyEquivalent: "")
                sub.target = self
                sub.representedObject = mode.rawValue
                sub.state = (mode == coordinator.speechOutputMode) ? .on : .off
                menu.addItem(sub)
            }
        } else if menu === executionModeMenu {
            menu.removeAllItems()
            for mode in ExecutionMode.allCases {
                let sub = NSMenuItem(title: mode.shortLabel, action: #selector(handleSelectExecutionMode(_:)), keyEquivalent: "")
                sub.target = self
                sub.representedObject = mode.rawValue
                sub.state = (mode == coordinator.executionMode) ? .on : .off
                menu.addItem(sub)
            }
        }
    }

    // MARK: - Settings & Onboarding Windows

    private func openSettingsWindow() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 780, height: 560),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Glider Settings"
            window.minSize = NSSize(width: 760, height: 540)
            window.isReleasedWhenClosed = false
            window.center()
            window.contentView = NSHostingView(rootView: SettingsView(coordinator: coordinator))
            settingsWindow = window
        }

        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openOnboardingWindow() {
        if onboardingWindow == nil {
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 720, height: 580),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "Welcome to Glider"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.05, blue: 0.11, alpha: 1.0)
            window.appearance = NSAppearance(named: .darkAqua)
            window.isReleasedWhenClosed = false
            window.center()
            let view = OnboardingView(coordinator: coordinator) { [weak self] in
                self?.onboardingWindow?.orderOut(nil)
            }
            window.contentView = NSHostingView(rootView: view)
            onboardingWindow = window
        }

        onboardingWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Menu Actions

    @objc private func handleTogglePill() {
        coordinator.togglePill()
    }

    @objc private func handleToggleMic() {
        coordinator.toggleMicrophone()
    }

    @objc private func handleSelectThinkingTier(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let effort = ReasoningEffort(rawValue: raw) else { return }
        coordinator.thinkingLevelPreference = ThinkingLevelPreference.from(effort: effort)
    }

    @objc private func handleSelectSpeechMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = SpeechOutputMode(rawValue: raw) else { return }
        coordinator.speechOutputMode = mode
    }

    @objc private func handleSelectExecutionMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ExecutionMode(rawValue: raw) else { return }
        coordinator.executionMode = mode
    }

    @objc private func handleClearMemory() {
        coordinator.clearConversationMemory()
    }

    @objc private func handleKillSwitch() {
        coordinator.triggerKillSwitch(source: "Menu")
    }

    @objc private func handleCheckForUpdates() {
        guard coordinator.isSparkleConfigured, let controller = updaterController else {
            let alert = NSAlert()
            alert.messageText = "Automatic Updates Not Yet Configured"
            alert.informativeText = "Sparkle 2 is integrated, but this build uses placeholder SUFeedURL / SUPublicEDKey values. Set GLIDER_SU_FEED_URL and GLIDER_SU_PUBLIC_ED_KEY when building a signed release to enable live update checks."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    @objc private func handleOpenSettings() {
        openSettingsWindow()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
