# Glider

Fast, local macOS assistant inspired by Skydive, built natively in Swift 6 / AppKit / SwiftUI (Liquid Glass) for Apple Silicon and local Splash inference (`http://127.0.0.1:8000/v1`).

## Milestone 1 (Current)
- **Menu bar app (`LSUIElement`)** with customizable global hotkeys via `KeyboardShortcuts`:
  - `⌥Space` — Toggle floating assistant pill
  - `⌥⇧H` — Trigger click-through screen highlight demo
  - `⌥⇧Esc` — Global emergency kill switch (plus `Double-Esc` kill switch)
- **Non-activating Liquid Glass floating pill** (`FloatingPillPanel` + `FloatingPillView`) with distinct `idle`, `listening`, `fastAction`, `thinking`, and `confirmation` states.
- **Transparent, full-screen, click-through overlay canvas** (`OverlayCanvasWindow` + `OverlayCanvasView`) with animated corner reticles and Liquid Glass callout badges.
- **Clean Milestone 2–4 seams** in `Sources/Glider/Core/Seams/`:
  - `SpeechPipelineProtocol.swift` — Apple `SpeechAnalyzer` / `SpeechTranscriber` + optional `FluidAudio` VAD
  - `ReflexRouterProtocol.swift` — Mid-sentence zero-LLM reversible actions
  - `ReasoningClientProtocol.swift` — Local Splash OpenAI-compatible client (`1` concurrency, `14 GB` Metal budget)
  - `AccessibilityBridgeProtocol.swift` — `AXorcist` macOS Accessibility queries & actions

## Build & Run
```bash
chmod +x Scripts/build-app.sh
./Scripts/build-app.sh debug
open build/Glider.app
```
