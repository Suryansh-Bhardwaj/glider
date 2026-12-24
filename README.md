# Glider

v1.0.0 Early Beta (Pre-release) — a native macOS AI assistant with screen vision, voice, and computer control that runs locally or with your own API keys.

I started building Glider after getting tired of choosing between slow local setups, strict weekly usage caps, and open-source agents that broke on basic tasks. The idea is simple: a fast, native Mac assistant that is actually practical to leave running and use day to day.

- Download: [Glider-v1.0.zip (8.39 MB)](https://github.com/Suryansh-Bhardwaj/glider/releases/download/v1.0.0/Glider-v1.0.zip)
- Release Page: [v1.0.0 on GitHub Releases](https://github.com/Suryansh-Bhardwaj/glider/releases/tag/v1.0.0)
- Repository: [Suryansh-Bhardwaj/glider](https://github.com/Suryansh-Bhardwaj/glider)

## Features

- Guided setup wizard that walks through macOS permissions, self-tests, and picking your model
- Local model support for Splash / Qwen4, Ollama, and LM Studio out of the box
- Cloud API support for OpenAI, Anthropic, Gemini, or any custom OpenAI-compatible endpoint, with API keys stored in macOS Keychain
- Built-in local voice output powered by Kokoro
- Desktop UI control and screen inspection via CuaDriverBridge
- Built-in drawing and 3D model support

## Install

1. Download [Glider-v1.0.zip](https://github.com/Suryansh-Bhardwaj/glider/releases/download/v1.0.0/Glider-v1.0.zip) and unzip it.
2. Drag Glider.app into your Applications folder.
3. Open Glider and follow the setup wizard.

## Early Beta Notes

This is an early beta, so there are still a few rough edges I'm working through:

- Browser forms in Safari work best in Foreground mode right now. Strict Background mode can drop clicks or typing events inside WebKit pages, which I'm planning to fix in v1.1.
- Auto-updates aren't turned on yet. Sparkle 2 is already bundled in the app for future releases, just inactive in this build.
- Since this is a self-signed beta build (GliderDev), macOS Gatekeeper may ask you to allow it the first time you open it. You can right-click Glider.app and select Open, or allow it under System Settings > Privacy & Security.

## Feedback & Bugs

If you run into any bugs or have suggestions, feel free to [open an issue on GitHub](https://github.com/Suryansh-Bhardwaj/glider/issues).
