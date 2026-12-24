import AppKit
import CoreGraphics
import Foundation

/// Drives interactive Milestone 1 demos for visual states and click-through screen annotations.
@MainActor
final class DemoScenarioController {
    private var activeTask: Task<Void, Never>?

    func cancel() {
        activeTask?.cancel()
        activeTask = nil
    }

    /// Highlights a region around the current cursor (or screen center) without blocking clicks.
    func runClickThroughHighlightDemo(
        screenFrame: CGRect,
        cursorPointTopLeft: CGPoint?,
        onUpdateHighlights: @escaping @MainActor ([OverlayHighlight]) -> Void,
        onStateChange: @escaping @MainActor (AssistantState) -> Void
    ) {
        cancel()

        let boxWidth: CGFloat = 340
        let boxHeight: CGFloat = 170
        let center = cursorPointTopLeft ?? CGPoint(x: screenFrame.width * 0.5, y: screenFrame.height * 0.42)

        let clampedX = min(max(center.x - boxWidth / 2, 48), max(48, screenFrame.width - boxWidth - 48))
        let clampedY = min(max(center.y - boxHeight / 2, 72), max(72, screenFrame.height - boxHeight - 140))

        let primaryRect = CGRect(x: clampedX, y: clampedY, width: boxWidth, height: boxHeight)
        let secondaryWidth: CGFloat = 240
        let secondaryHeight: CGFloat = 96
        let secondaryX = (clampedX + boxWidth + 28 + secondaryWidth < screenFrame.width - 36)
            ? clampedX + boxWidth + 28
            : max(48, clampedX - secondaryWidth - 28)
        let secondaryY = min(max(clampedY + 24, 72), max(72, screenFrame.height - secondaryHeight - 140))
        let secondaryRect = CGRect(x: secondaryX, y: secondaryY, width: secondaryWidth, height: secondaryHeight)

        let highlights = [
            OverlayHighlight(
                rect: primaryRect,
                label: "Click-Through Region",
                subtitle: "Mouse clicks pass straight through · Double-Esc to clear",
                stepBadge: 1,
                style: .target,
                cornerRadius: 18
            ),
            OverlayHighlight(
                rect: secondaryRect,
                label: "AX Preview Target",
                subtitle: "Ready for AXorcist bounds",
                stepBadge: 2,
                style: .preview,
                cornerRadius: 14
            )
        ]

        onUpdateHighlights(highlights)
        onStateChange(
            .fastAction(
                title: "Overlay Active",
                detail: "Click through highlighted regions · Double-Esc to clear"
            )
        )

        activeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            onUpdateHighlights([])
            onStateChange(.idle)
            self?.activeTask = nil
        }
    }

    /// Runs a smooth end-to-end visual walkthrough of all Skydive-inspired states.
    func runFullStateWalkthrough(
        screenFrame: CGRect,
        onUpdateHighlights: @escaping @MainActor ([OverlayHighlight]) -> Void,
        onStateChange: @escaping @MainActor (AssistantState) -> Void
    ) {
        cancel()

        activeTask = Task { [weak self] in
            let partialFrames: [(String, Double)] = [
                ("Open YouTube…", 0.35),
                ("Open YouTube and organize my…", 0.68),
                ("Open YouTube and organize my Downloads by type", 0.84)
            ]

            for (text, level) in partialFrames {
                guard !Task.isCancelled else { return }
                onStateChange(.listening(transcript: text, audioLevel: level))
                try? await Task.sleep(for: .milliseconds(750))
            }

            guard !Task.isCancelled else { return }
            let fastRect = CGRect(
                x: max(48, screenFrame.width * 0.14),
                y: max(90, screenFrame.height * 0.22),
                width: 310,
                height: 120
            )
            onUpdateHighlights([
                OverlayHighlight(
                    rect: fastRect,
                    label: "Instant Reflex · Zero LLM",
                    subtitle: "Mid-sentence URL / App launch seam",
                    stepBadge: 1,
                    style: .fastAction,
                    cornerRadius: 16
                )
            ])
            onStateChange(.fastAction(title: "Opening YouTube", detail: "Mid-sentence reflex fired in 18 ms"))
            try? await Task.sleep(for: .seconds(2.0))

            guard !Task.isCancelled else { return }
            onStateChange(.thinking(summary: "Planning dry-run for 14 files via Splash", effort: .high))
            let previewRect = CGRect(
                x: max(48, screenFrame.width * 0.5 - 210),
                y: max(96, screenFrame.height * 0.32),
                width: 420,
                height: 190
            )
            onUpdateHighlights([
                OverlayHighlight(
                    rect: previewRect,
                    label: "Dry-Run Plan Preview",
                    subtitle: "3 folders · 14 files · No destructive changes",
                    stepBadge: 2,
                    style: .preview,
                    cornerRadius: 18
                )
            ])
            try? await Task.sleep(for: .seconds(2.4))

            guard !Task.isCancelled else { return }
            onStateChange(
                .confirmation(
                    ConfirmationRequest(
                        title: "Organize 14 Downloads into 3 folders?",
                        detail: "Dry-run ready · Reversible move",
                        confirmLabel: "Apply",
                        cancelLabel: "Dismiss"
                    )
                )
            )
            self?.activeTask = nil
        }
    }

    /// Simulates live voice waveform oscillation while in Listening preview mode.
    func startListeningPreview(
        onStateChange: @escaping @MainActor (AssistantState) -> Void
    ) {
        cancel()
        activeTask = Task {
            let samples = [
                "Listening on-device…",
                "\"Open Safari and…\"",
                "\"Open Safari and check localhost:8000\""
            ]
            var tick = 0
            while !Task.isCancelled {
                let text = samples[min(tick / 8, samples.count - 1)]
                let level = 0.28 + 0.62 * abs(sin(Double(tick) * 0.55))
                onStateChange(.listening(transcript: text, audioLevel: level))
                tick += 1
                try? await Task.sleep(for: .milliseconds(160))
            }
        }
    }
}
