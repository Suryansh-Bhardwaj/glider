import AppKit
import ApplicationServices
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Classification of a tool call before execution.
public enum ToolSafetyDisposition: Sendable {
    /// Safe read-only or reversible action that can run immediately.
    case safeImmediate
    /// Mutating, destructive, bulk, send, or overwrite action that MUST be previewed and confirmed first.
    case requiresConfirmation(title: String, steps: [String])
}

/// Output of executing a single local tool.
public struct ToolExecutionOutput: Sendable {
    public let success: Bool
    public let content: String
    /// Optional compact downscaled screenshot attached when `capture_screen_vision` is invoked as a fallback.
    public let visionScreenshot: DownscaledScreenshot?

    public init(success: Bool, content: String, visionScreenshot: DownscaledScreenshot? = nil) {
        self.success = success
        self.content = content
        self.visionScreenshot = visionScreenshot
    }
}

/// Tools-first local macOS executor with Cua Driver background UI control,
/// animated virtual cursor & drawing overlay callbacks, strict safety boundaries,
/// and instant Process cancellation.
public actor LocalToolExecutor {
    private var activeProcess: Process?
    private let accessibilityBridge: any AccessibilityBridgeProtocol
    private var executionMode: ExecutionMode = .background

    public func setExecutionMode(_ mode: ExecutionMode) async {
        executionMode = mode
        await accessibilityBridge.setExecutionMode(mode)
    }
    private var overlayHandler: (@Sendable (OverlayCommand) async -> OverlayCommandResult)?
    private var lastVisionScreenshot: DownscaledScreenshot?
    private var lastCanvasBox: CGRect?

    public init(accessibilityBridge: any AccessibilityBridgeProtocol = CuaDriverBridge()) {
        self.accessibilityBridge = accessibilityBridge
    }

    public func setOverlayHandler(_ handler: (@Sendable (OverlayCommand) async -> OverlayCommandResult)?) async {
        overlayHandler = handler
        await accessibilityBridge.setCursorSuppressionHandler { suppressed in
            _ = await handler?(.setCursorSuppressed(suppressed))
            if suppressed {
                _ = await handler?(.hideCursor)
            }
        }
    }

    @discardableResult
    private func sendOverlay(_ command: OverlayCommand) async -> OverlayCommandResult {
        guard let handler = overlayHandler else {
            return .failure("Overlay canvas is not connected.")
        }
        return await handler(command)
    }

    /// Immediately terminates any running shell or AppleScript subprocess.
    public func cancelRunningProcess() {
        if let proc = activeProcess, proc.isRunning {
            proc.terminate()
        }
        activeProcess = nil
    }

    // MARK: - Lean OpenAI Tool Schema (fast prefill on single-concurrency Splash)

    nonisolated(unsafe) public static let openAIToolSchemas: [[String: Any]] = [
            [
                "type": "function",
                "function": [
                    "name": "inspect_screen",
                    "description": "Inspect the frontmost (or named) macOS window's Accessibility tree via Cua Driver (AX before pixels). Returns element indices, roles, text, and global screen bounds.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "app_name": ["type": "string", "description": "Optional app name (e.g. Finder, Messages, Safari). Omit for frontmost app."],
                            "query": ["type": "string", "description": "Optional text filter to quickly find matching elements."]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "point_or_draw",
                    "description": "Glide Glider's animated virtual cursor to a UI element or screen area and draw an animated click-through annotation (circle, underline, arrow, or reticle). Always prefer `query` to snap dead-center via AX; if using vision fallback, pass raw image pixel `x,y` with `coordinate_space: vision_pixels` so Glider maps them exactly.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "query": ["type": "string", "description": "Visible text or control name to find and point at via AX"],
                            "app_name": ["type": "string", "description": "Optional target app name"],
                            "shape": ["type": "string", "enum": ["circle", "underline", "arrow", "reticle"], "description": "Annotation style (default: circle)"],
                            "label": ["type": "string", "description": "Short callout label shown near the annotation"],
                            "coordinate_space": ["type": "string", "enum": ["global", "vision_pixels"], "description": "Set vision_pixels when passing raw (px,py) from capture_screen_vision; otherwise global"],
                            "x": ["type": "number", "description": "Center X (or top-left X if width & height provided in global space)"],
                            "y": ["type": "number", "description": "Center Y (or top-left Y if width & height provided in global space)"],
                            "width": ["type": "number", "description": "Optional width (default 72 when centered)"],
                            "height": ["type": "number", "description": "Optional height (default 48 when centered)"]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "draw_freeform",
                    "description": "Draw a structured teaching diagram or freeform sketch on screen live stroke-by-stroke. ALWAYS organize diagrams into distinct named `parts` (each with `name`, `strokes`, and optional `labels`) so individual parts can be zoomed, dimmed, resized, or tweaked without redrawing. Defaults to a centered 420x420 box with normalized=true (0.0..1.0 coordinates).",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "title": ["type": "string", "description": "Short diagram title shown above the canvas"],
                            "normalized": ["type": "boolean", "description": "If true (default), coordinates are 0.0..1.0 relative to the canvas box"],
                            "x": ["type": "number", "description": "Optional canvas left X in global logical points"],
                            "y": ["type": "number", "description": "Optional canvas top Y in global logical points"],
                            "width": ["type": "number", "description": "Optional canvas width (default: 420)"],
                            "height": ["type": "number", "description": "Optional canvas height (default: 420)"],
                            "parts": [
                                "type": "array",
                                "description": "Preferred: distinct named parts of the diagram so each part can be independently focused, zoomed, dimmed, or edited.",
                                "items": [
                                    "type": "object",
                                    "properties": [
                                        "id": ["type": "string", "description": "Optional stable slug id (e.g. nucleus)"],
                                        "name": ["type": "string", "description": "Clear human-readable part name (e.g. Nucleus, Mitochondria, Cell Membrane)"],
                                        "strokes": [
                                            "type": "array",
                                            "items": [
                                                "type": "object",
                                                "properties": [
                                                    "svg_d": ["type": "string"],
                                                    "points": ["type": "array", "items": ["type": "array", "items": ["type": "number"]]],
                                                    "shape": ["type": "string", "enum": ["circle", "ellipse", "rect", "star", "polygon", "arrow", "line"]],
                                                    "cx": ["type": "number"], "cy": ["type": "number"], "r": ["type": "number"], "rx": ["type": "number"], "ry": ["type": "number"],
                                                    "x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"],
                                                    "sides": ["type": "integer"],
                                                    "from": ["type": "array", "items": ["type": "number"]],
                                                    "to": ["type": "array", "items": ["type": "number"]],
                                                    "color": ["type": "string"],
                                                    "fill": ["type": "string"],
                                                    "line_width": ["type": "number"],
                                                    "closed": ["type": "boolean"]
                                                ]
                                            ]
                                        ],
                                        "labels": [
                                            "type": "array",
                                            "items": [
                                                "type": "object",
                                                "properties": [
                                                    "text": ["type": "string"],
                                                    "x": ["type": "number"],
                                                    "y": ["type": "number"],
                                                    "color": ["type": "string"],
                                                    "font_size": ["type": "number"]
                                                ],
                                                "required": ["text", "x", "y"]
                                            ]
                                        ]
                                    ],
                                    "required": ["name", "strokes"]
                                ]
                            ],
                            "strokes": [
                                "type": "array",
                                "description": "Fallback flat stroke array for simple single-part sketches.",
                                "items": [
                                    "type": "object",
                                    "properties": [
                                        "svg_d": ["type": "string"],
                                        "points": ["type": "array", "items": ["type": "array", "items": ["type": "number"]]],
                                        "shape": ["type": "string", "enum": ["circle", "ellipse", "rect", "star", "polygon", "arrow", "line"]],
                                        "cx": ["type": "number"], "cy": ["type": "number"], "r": ["type": "number"], "rx": ["type": "number"], "ry": ["type": "number"],
                                        "x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"],
                                        "sides": ["type": "integer"],
                                        "from": ["type": "array", "items": ["type": "number"]],
                                        "to": ["type": "array", "items": ["type": "number"]],
                                        "color": ["type": "string"],
                                        "fill": ["type": "string"],
                                        "line_width": ["type": "number"],
                                        "closed": ["type": "boolean"]
                                    ]
                                ]
                            ],
                            "labels": [
                                "type": "array",
                                "items": [
                                    "type": "object",
                                    "properties": [
                                        "text": ["type": "string"],
                                        "x": ["type": "number"],
                                        "y": ["type": "number"],
                                        "color": ["type": "string"],
                                        "font_size": ["type": "number"]
                                    ],
                                    "required": ["text", "x", "y"]
                                ]
                            ]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "update_canvas",
                    "description": "Update, zoom, focus, dim, resize, recolor, move, add, or remove named parts on the EXISTING teaching canvas without redrawing everything from scratch.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "action": [
                                "type": "string",
                                "enum": ["focus_part", "update_part", "add_part", "remove_part", "zoom_in", "zoom_out", "reset_zoom", "center", "dim_rest", "undim", "undo"],
                                "description": "Canvas camera or in-place part update action."
                            ],
                            "part_name": ["type": "string", "description": "Exact name or id of the target part on screen."],
                            "zoom_scale": ["type": "number", "description": "Optional camera zoom scale (e.g. 2.2) for focus_part or zoom factor."],
                            "dim_rest": ["type": "boolean", "description": "For focus_part: dim all other parts (default: true)."],
                            "scale": ["type": "number", "description": "For update_part: new scale multiplier for that part (e.g. 1.3)."],
                            "dx": ["type": "number", "description": "For update_part: horizontal shift (normalized -1..1 if normalized=true, else points)."],
                            "dy": ["type": "number", "description": "For update_part: vertical shift (normalized -1..1 if normalized=true, else points)."],
                            "color": ["type": "string", "description": "For update_part: new stroke color name or #RRGGBB."],
                            "fill": ["type": "string", "description": "For update_part: new fill color name or #RRGGBB."],
                            "opacity": ["type": "number", "description": "For update_part: part opacity 0.1..1.0."],
                            "new_name": ["type": "string", "description": "For update_part: rename the part."],
                            "replace_strokes": ["type": "boolean", "description": "For update_part: if true, replace the part's strokes instead of appending."],
                            "normalized": ["type": "boolean", "description": "Whether strokes/labels/dx/dy use 0..1 normalized coordinates (default: true)."],
                            "strokes": [
                                "type": "array",
                                "description": "For add_part or update_part: strokes to add or replace.",
                                "items": ["type": "object"]
                            ],
                            "labels": [
                                "type": "array",
                                "description": "For add_part or update_part: labels to add.",
                                "items": ["type": "object"]
                            ]
                        ],
                        "required": ["action"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "clear_overlay",
                    "description": "Immediately clear all drawings, highlights, and virtual cursor annotations from the screen.",
                    "parameters": [
                        "type": "object",
                        "properties": [:]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "ui_interact",
                    "description": "Control macOS apps in the background via Cua Driver without moving the physical mouse. Supports both single actions (`focus_app`, `quit_app`, `close_tab`, `click`, `double_click`, `type`, `press_key`, `press_enter`, `wait`, `find_in_finder`, `draft_message`) AND batched sequential actions via `action: \"batch\"` + `steps: [...]` (up to 16 ordered steps). When you already know the next 2–3 sequential UI actions on the same screen (e.g. click input box -> type answer -> press Enter), emit them together in ONE batched `ui_interact` call instead of spending separate turns on each step, and only take a new `capture_screen_vision` after the batch finishes.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "action": ["type": "string", "enum": ["batch", "focus_app", "quit_app", "close_tab", "click", "double_click", "type", "press_key", "press_enter", "wait", "find_in_finder", "draft_message"]],
                            "app_name": ["type": "string", "description": "Target app name (e.g. Calculator, Finder, Messages, Safari, Google Chrome). Inherited by steps in a batch when omitted."],
                            "element_index": ["type": "integer", "description": "Element index from inspect_screen"],
                            "query": ["type": "string", "description": "Element text/name to locate via AX (preferred for buttons/fields), or filename for find_in_finder, or recipient for draft_message"],
                            "x": ["type": "number", "description": "Optional fallback click X (only when AX query cannot find the element)"],
                            "y": ["type": "number", "description": "Optional fallback click Y (only when AX query cannot find the element)"],
                            "coordinate_space": ["type": "string", "enum": ["global", "vision_pixels"], "description": "Set vision_pixels when passing raw (px,py) from capture_screen_vision. Inherited by steps in a batch when omitted."],
                            "text": ["type": "string", "description": "Text to type or draft message body"],
                            "key": ["type": "string", "description": "Key name for press_key (e.g. tab, escape, return, f)"],
                            "modifiers": ["type": "array", "items": ["type": "string"], "description": "Optional modifiers like command, shift"],
                            "press_enter": ["type": "boolean", "description": "Whether to press Enter after typing (default false; sending messages always requires confirmation)"],
                            "seconds": ["type": "number", "description": "For wait action: duration in seconds (0.05..10.0)"],
                            "milliseconds": ["type": "integer", "description": "For wait action: duration in milliseconds (50..10000)"],
                            "steps": [
                                "type": "array",
                                "description": "Ordered array of 1–16 sequential UI actions to execute in one call (stops immediately on first failure and returns verification state).",
                                "items": [
                                    "type": "object",
                                    "properties": [
                                        "action": ["type": "string", "enum": ["focus_app", "quit_app", "close_tab", "click", "double_click", "type", "press_key", "press_enter", "wait", "find_in_finder", "draft_message"]],
                                        "app_name": ["type": "string"],
                                        "element_index": ["type": "integer"],
                                        "query": ["type": "string"],
                                        "x": ["type": "number"],
                                        "y": ["type": "number"],
                                        "coordinate_space": ["type": "string", "enum": ["global", "vision_pixels"]],
                                        "text": ["type": "string"],
                                        "key": ["type": "string"],
                                        "modifiers": ["type": "array", "items": ["type": "string"]],
                                        "press_enter": ["type": "boolean"],
                                        "seconds": ["type": "number"],
                                        "milliseconds": ["type": "integer"]
                                    ],
                                    "required": ["action"]
                                ]
                            ]
                        ],
                        "required": ["action"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "capture_screen_vision",
                    "description": "Downscaled screenshot fallback (<= 1280px JPEG). Call ONLY when inspect_screen did not expose the target text or element in the Accessibility tree.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "reason": ["type": "string", "description": "Why AX inspection was insufficient"]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "list_files",
                    "description": "List files in a local folder with sizes and modified dates. Read-only.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "path": ["type": "string", "description": "Folder path, e.g. ~/Desktop or ~/Downloads"],
                            "sort_by": ["type": "string", "enum": ["size", "date", "name"], "description": "Sort order (default: size)"],
                            "limit": ["type": "integer", "description": "Max items to return (default: 20, max: 50)"]
                        ],
                        "required": ["path"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "read_file_snippet",
                    "description": "Read up to 6 KB of a local text file. Read-only.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "path": ["type": "string", "description": "File path, e.g. ~/Desktop/notes.txt"]
                        ],
                        "required": ["path"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "open_target",
                    "description": "Open a URL, local file/folder, or macOS application.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "target": ["type": "string", "description": "URL (https://...), file path, or app name"]
                        ],
                        "required": ["target"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "edit_photo",
                    "description": "Fast native macOS photo edit using Core Image / sips. Saves a new copy alongside the original by default unless overwrite=true.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "input_path": ["type": "string", "description": "Path to source image"],
                            "operation": ["type": "string", "enum": ["resize", "rotate", "convert", "brightness", "contrast", "saturation", "bw", "sepia"]],
                            "value": ["type": "string", "description": "Operation value: max pixel dimension (e.g. 1600), degrees (90/180/270), format (jpg/png/heic), or adjustment (-1.0 to 1.0 / 0.0 to 2.0)"],
                            "overwrite": ["type": "boolean", "description": "Set true ONLY if user explicitly asked to overwrite original"]
                        ],
                        "required": ["input_path", "operation"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "plan_file_operations",
                    "description": "Propose a dry-run plan for moving, renaming, creating folders, or deleting files. Always requires user confirmation before execution.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "title": ["type": "string", "description": "Short plan title"],
                            "operations": [
                                "type": "array",
                                "items": [
                                    "type": "object",
                                    "properties": [
                                        "action": ["type": "string", "enum": ["mkdir", "move", "rename", "trash"]],
                                        "source": ["type": "string", "description": "Source path (or folder path for mkdir)"],
                                        "destination": ["type": "string", "description": "Destination path for move/rename"]
                                    ],
                                    "required": ["action", "source"]
                                ]
                            ]
                        ],
                        "required": ["title", "operations"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "run_applescript",
                    "description": "Run a short macOS AppleScript for app/system queries or automation.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "script": ["type": "string", "description": "AppleScript source"],
                            "description": ["type": "string", "description": "Brief description of what this script does"]
                        ],
                        "required": ["script", "description"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "run_shell",
                    "description": "Run a macOS zsh command. Read-only commands execute immediately; mutating commands require user confirmation.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "command": ["type": "string", "description": "Shell command"],
                            "description": ["type": "string", "description": "Brief description of what this command does"]
                        ],
                        "required": ["command", "description"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "web_search",
                    "description": "Search the live web using DuckDuckGo (keyless). Use for up-to-date information or unfamiliar error codes. Returns a numbered list of title, URL, and snippet.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "query": ["type": "string", "description": "Search query"],
                            "max_results": ["type": "integer", "description": "Max results to return (default: 5, range: 1..10)"]
                        ],
                        "required": ["query"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "fetch_webpage",
                    "description": "Fetch and extract clean plain text from an http/https webpage (truncated to ~6,000 chars). Call ONLY when a web_search snippet isn't enough.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "url": ["type": "string", "description": "Full http:// or https:// URL to fetch"]
                        ],
                        "required": ["url"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "run_shell_command",
                    "description": "Run a macOS zsh command immediately with a 15s timeout and destructive-command guardrails (blocks rm -rf /, sudo, diskutil, dd, mkfs, curl/wget pipe-to-sh, and cua-driver). Prefer for fast file, system, clipboard, and app-launch tasks.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "command": ["type": "string", "description": "zsh command to run"]
                        ],
                        "required": ["command"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "render_3d_scene",
                    "description": "Render or update an interactive native macOS 3D SceneKit overlay window with primitives, compound multi-part assemblies, 3D billboard text labels, PBR colors/materials, simple animations, and camera framing. For complex subjects (jet engines, solar systems, cars, architecture, molecules), build rich 15–40+ primitive assemblies with realistic colors/metalness/roughness, distinct axis spacing for exploded views, and offset billboard `text` labels for major parts. Users can orbit, pan, and scroll/pinch-zoom freely. Pass action=\"clear\" or \"close\" to dismiss.",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "action": ["type": "string", "enum": ["render", "update_camera", "clear", "close"], "description": "Operation (default: render)"],
                            "title": ["type": "string", "description": "Short title displayed in the 3D window header"],
                            "background": ["type": "string", "description": "Optional hex background color (default #14161A)"],
                            "show_grid": ["type": "boolean", "description": "Whether to show the subtle ground grid (default true)"],
                            "objects": [
                                "type": "array",
                                "description": "3D primitives and labels in the scene",
                                "items": [
                                    "type": "object",
                                    "properties": [
                                        "name": ["type": "string", "description": "Part name"],
                                        "shape": ["type": "string", "enum": ["box", "sphere", "cylinder", "cone", "torus", "plane", "capsule", "pyramid", "text"]],
                                        "position": ["type": "array", "items": ["type": "number"], "description": "[x, y, z] position"],
                                        "rotation": ["type": "array", "items": ["type": "number"], "description": "[rx, ry, rz] Euler rotation in degrees"],
                                        "scale": ["type": "array", "items": ["type": "number"], "description": "[sx, sy, sz] scale multipliers"],
                                        "color": ["type": "string", "description": "Hex color (#RRGGBB) or color name"],
                                        "opacity": ["type": "number", "description": "0.05..1.0"],
                                        "metalness": ["type": "number", "description": "0.0..1.0"],
                                        "roughness": ["type": "number", "description": "0.0..1.0"],
                                        "text": ["type": "string", "description": "Text string when shape=text"],
                                        "width": ["type": "number"],
                                        "height": ["type": "number"],
                                        "length": ["type": "number"],
                                        "radius": ["type": "number"],
                                        "ring_radius": ["type": "number"],
                                        "pipe_radius": ["type": "number"],
                                        "chamfer_radius": ["type": "number"],
                                        "font_size": ["type": "number"],
                                        "animation": [
                                            "type": "object",
                                            "properties": [
                                                "kind": ["type": "string", "enum": ["rotate_y", "rotate_x", "bob", "pulse"]],
                                                "speed": ["type": "number", "description": "Speed multiplier (default 1.0)"]
                                            ]
                                        ]
                                    ],
                                    "required": ["shape"]
                                ]
                            ],
                            "camera": [
                                "type": "object",
                                "description": "Optional camera preset or explicit position/look_at",
                                "properties": [
                                    "preset": ["type": "string", "enum": ["isometric", "front", "back", "top", "side", "left", "right", "close"]],
                                    "position": ["type": "array", "items": ["type": "number"]],
                                    "look_at": ["type": "array", "items": ["type": "number"]],
                                    "fov": ["type": "number"]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]

    // MARK: - Safety Classifier (Hard Boundary)

    public func classifySafety(of call: PendingToolCall) -> ToolSafetyDisposition {
        let args = parseJSONObject(call.argumentsJSON)

        switch call.name {
        case "inspect_screen", "point_or_draw", "draw_freeform", "update_canvas", "clear_overlay",
             "capture_screen_vision", "list_files", "read_file_snippet", "open_target",
             "web_search", "fetch_webpage", "run_shell_command", "render_3d_scene":
            return .safeImmediate

        case "ui_interact":
            if let rawSteps = (args["steps"] as? [[String: Any]]) ?? (args["batch"] as? [[String: Any]]), !rawSteps.isEmpty {
                let inheritedApp = args["app_name"] as? String
                var confirmTitle: String?
                var confirmSteps: [String] = []
                for step in rawSteps {
                    if case let .requiresConfirmation(title, steps) = classifySingleUIInteractSafety(step, inheritedAppName: inheritedApp) {
                        if confirmTitle == nil { confirmTitle = title }
                        confirmSteps.append(contentsOf: steps)
                    }
                }
                if let confirmTitle, !confirmSteps.isEmpty {
                    return .requiresConfirmation(title: confirmTitle, steps: confirmSteps)
                }
                return .safeImmediate
            }
            return classifySingleUIInteractSafety(args, inheritedAppName: nil)

        case "edit_photo":
            let overwrite = (args["overwrite"] as? Bool) ?? false
            let inputPath = expandPath((args["input_path"] as? String) ?? "")
            let op = (args["operation"] as? String) ?? "edit"
            if overwrite {
                let filename = URL(fileURLWithPath: inputPath).lastPathComponent
                return .requiresConfirmation(
                    title: "Overwrite \(filename)?",
                    steps: ["Overwrite original image in place with \(op) edit: \(abbreviatePath(inputPath))"]
                )
            }
            return .safeImmediate

        case "plan_file_operations":
            let title = (args["title"] as? String) ?? "Apply file changes?"
            let ops = (args["operations"] as? [[String: Any]]) ?? []
            let steps: [String] = ops.map { op in
                let action = (op["action"] as? String) ?? "change"
                let src = abbreviatePath(expandPath((op["source"] as? String) ?? ""))
                let dst = (op["destination"] as? String).map { abbreviatePath(expandPath($0)) }
                switch action {
                case "mkdir": return "Create folder \(src)"
                case "move": return "Move \(src) → \(dst ?? "?")"
                case "rename": return "Rename \(src) → \(dst ?? "?")"
                case "trash": return "Move to Trash: \(src)"
                default: return "\(action) \(src)"
                }
            }
            return .requiresConfirmation(
                title: title,
                steps: steps.isEmpty ? ["Apply planned file operations"] : steps
            )

        case "run_applescript":
            let script = (args["script"] as? String) ?? ""
            let desc = (args["description"] as? String) ?? "Run AppleScript"
            if isAppleScriptMutating(script) {
                return .requiresConfirmation(title: desc, steps: ["AppleScript: \(script.prefix(160))"])
            }
            return .safeImmediate

        case "run_shell":
            let cmd = (args["command"] as? String) ?? ""
            let desc = (args["description"] as? String) ?? "Run shell command"
            if isShellCommandReadOnly(cmd) {
                return .safeImmediate
            }
            return .requiresConfirmation(title: desc, steps: ["Shell: \(cmd)"])

        default:
            return .requiresConfirmation(
                title: "Run \(call.name)?",
                steps: ["\(call.name)(\(call.argumentsJSON.prefix(140)))"]
            )
        }
    }

    // MARK: - Tool Execution

    public func execute(_ call: PendingToolCall) async -> ToolExecutionOutput {
        let args = parseJSONObject(call.argumentsJSON)

        switch call.name {
        case "inspect_screen":
            return await executeInspectScreen(args)
        case "point_or_draw":
            return await executePointOrDraw(args)
        case "draw_freeform":
            return await executeDrawFreeform(args)
        case "update_canvas":
            return await executeUpdateCanvas(args)
        case "clear_overlay":
            lastCanvasBox = nil
            let result = await sendOverlay(.clearAll)
            return ToolExecutionOutput(success: result.success, content: result.message)
        case "ui_interact":
            return await executeUIInteract(args)
        case "capture_screen_vision":
            return await executeCaptureScreenVision(args)
        case "list_files":
            return executeListFiles(args)
        case "read_file_snippet":
            return executeReadSnippet(args)
        case "open_target":
            return await executeOpenTarget(args)
        case "edit_photo":
            return executeEditPhoto(args)
        case "plan_file_operations":
            return executeFileOperations(args)
        case "run_applescript":
            if (args["script"] as? String)?.contains("cua-driver") == true {
                return ToolExecutionOutput(success: false, content: "Use ui_interact for driver actions.")
            }
            return await executeProcess(
                executable: "/usr/bin/osascript",
                arguments: ["-e", (args["script"] as? String) ?? ""]
            )
        case "run_shell":
            let command = (args["command"] as? String) ?? ""
            if command.contains("cua-driver") {
                return ToolExecutionOutput(success: false, content: "Use ui_interact for driver actions, never run_shell.")
            }
            return await executeProcess(
                executable: "/bin/zsh",
                arguments: ["-c", (args["command"] as? String) ?? ""]
            )
        case "web_search":
            return await executeWebSearch(args)
        case "fetch_webpage":
            return await executeFetchWebpage(args)
        case "run_shell_command":
            return await executeSafeShellCommand(args)
        case "render_3d_scene":
            return await executeRender3DScene(args)
        default:
            return ToolExecutionOutput(success: false, content: "Unknown tool: \(call.name)")
        }
    }

    // MARK: - Milestone 4: Cua Driver + Virtual Cursor + Live Drawing Tools

    private func executeInspectScreen(_ args: [String: Any]) async -> ToolExecutionOutput {
        let appName = args["app_name"] as? String
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            if let query, !query.isEmpty {
                let matches = try await accessibilityBridge.findElements(matching: query, appName: appName)
                if matches.isEmpty {
                    return ToolExecutionOutput(
                        success: true,
                        content: "No AX elements matched \"\(query)\" in \(appName ?? "frontmost app"). You may call capture_screen_vision as a fallback."
                    )
                }
                let lines = matches.map { formatElementLine($0) }
                return ToolExecutionOutput(
                    success: true,
                    content: "Matched \(matches.count) AX element(s) for \"\(query)\":\n" + lines.joined(separator: "\n")
                )
            }

            let result = try await accessibilityBridge.inspectWindow(appName: appName, maxElements: 90)
            let visible = result.elements.filter { !$0.displayText.isEmpty && $0.frame.width > 2 && $0.frame.height > 2 }
            let header = "Window: \(result.appName)\(result.windowTitle.map { " — \($0)" } ?? "") (via \(result.source), \(visible.count) labeled elements)"
            let lines = visible.prefix(55).map { formatElementLine($0) }
            return ToolExecutionOutput(
                success: true,
                content: ([header] + lines).joined(separator: "\n")
            )
        } catch {
            return ToolExecutionOutput(success: false, content: error.localizedDescription)
        }
    }

    private func executePointOrDraw(_ args: [String: Any]) async -> ToolExecutionOutput {
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let appName = args["app_name"] as? String
        let shapeStr = ((args["shape"] as? String) ?? "circle").lowercased()
        let shape = AnnotationShape(rawValue: shapeStr) ?? .circle
        let customLabel = (args["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let coordSpace = ((args["coordinate_space"] as? String) ?? "global").lowercased()

        var targetRect: CGRect?
        var resolvedLabel = customLabel ?? query ?? "Here"
        var subtitle: String?

        if let query, !query.isEmpty {
            if let matches = try? await accessibilityBridge.findElements(matching: query, appName: appName),
               let best = matches.first {
                targetRect = best.frame
                if customLabel == nil || customLabel?.isEmpty == true {
                    resolvedLabel = best.title ?? best.value ?? query
                }
                subtitle = best.role.replacingOccurrences(of: "AX", with: "")
                let winOrigin = best.windowOrigin.map { "(\(String(format: "%.1f", $0.x)), \(String(format: "%.1f", $0.y)))" } ?? "none"
                GliderLogger.shared.info(
                    "PointCoord",
                    "AX target=\"\(resolvedLabel)\" role=\(best.role) rawFrame=(\(String(format: "%.1f", best.frame.minX)), \(String(format: "%.1f", best.frame.minY)), \(String(format: "%.1f", best.frame.width))x\(String(format: "%.1f", best.frame.height))) center=(\(String(format: "%.1f", best.frame.midX)), \(String(format: "%.1f", best.frame.midY))) windowOrigin=\(winOrigin)"
                )
            } else {
                return ToolExecutionOutput(
                    success: false,
                    content: "Could not find \"\(query)\" in the Accessibility tree. Call capture_screen_vision if it's rendered visually (e.g., inside an image or canvas)."
                )
            }
        } else if let rawX = doubleVal(args["x"]), let rawY = doubleVal(args["y"]) {
            let hasExplicitSize = (doubleVal(args["width"]) != nil && doubleVal(args["height"]) != nil)
            let rawW = max(28, doubleVal(args["width"]) ?? 72)
            let rawH = max(24, doubleVal(args["height"]) ?? 48)

            if coordSpace == "vision_pixels", let shot = lastVisionScreenshot {
                let mappedCenter = mapInputPoint(rawX: rawX, rawY: rawY, coordSpace: coordSpace, label: "point_or_draw:\(resolvedLabel)")
                let scaleX = shot.globalBounds.width / CGFloat(max(1, shot.imageWidth))
                let scaleY = shot.globalBounds.height / CGFloat(max(1, shot.imageHeight))
                let w = hasExplicitSize ? max(28, rawW * scaleX) : 72
                let h = hasExplicitSize ? max(24, rawH * scaleY) : 48
                // Clamp inside captured display bounds so menu-bar icons don't drift to negative Y.
                let clampedX = max(shot.globalBounds.minX, min(shot.globalBounds.maxX - w, mappedCenter.x - w / 2))
                let clampedY = max(shot.globalBounds.minY, min(shot.globalBounds.maxY - h, mappedCenter.y - h / 2))
                targetRect = CGRect(x: clampedX, y: clampedY, width: w, height: h)
            } else if hasExplicitSize {
                targetRect = CGRect(x: rawX, y: rawY, width: rawW, height: rawH)
                GliderLogger.shared.info(
                    "PointCoord",
                    "GlobalRect target=\"\(resolvedLabel)\" rect=(\(String(format: "%.1f", rawX)), \(String(format: "%.1f", rawY)), \(String(format: "%.1f", rawW))x\(String(format: "%.1f", rawH))) center=(\(String(format: "%.1f", rawX + rawW/2)), \(String(format: "%.1f", rawY + rawH/2)))"
                )
            } else {
                // Center-based when width/height are omitted so circles don't drift down-right!
                targetRect = CGRect(x: rawX - rawW / 2, y: rawY - rawH / 2, width: rawW, height: rawH)
                GliderLogger.shared.info(
                    "PointCoord",
                    "GlobalCenter target=\"\(resolvedLabel)\" center=(\(String(format: "%.1f", rawX)), \(String(format: "%.1f", rawY)))"
                )
            }
        }

        guard let rect = targetRect, rect.width > 0, rect.height > 0 else {
            return ToolExecutionOutput(success: false, content: "Provide a query or valid x/y coordinates for point_or_draw.")
        }

        let startPt = CGPoint(x: rect.midX, y: rect.minY)
        // 1. Ensure Glider's rendition cursor is visible and glide it to the target
        _ = await sendOverlay(.setCursorSuppressed(false))
        _ = await sendOverlay(.glideCursor(globalPoint: startPt, mode: .drawing, label: resolvedLabel))
        try? await Task.sleep(for: .milliseconds(260))

        guard !Task.isCancelled else { return ToolExecutionOutput(success: false, content: "Cancelled") }
        // 2. Draw the live stroke-by-stroke click-through annotation (persistent)
        let drawRes = await sendOverlay(
            .showAnnotation(
                globalRect: rect,
                shape: shape,
                label: resolvedLabel,
                subtitle: subtitle,
                style: .target,
                autoClearSeconds: 12.0
            )
        )
        guard drawRes.success else {
            return ToolExecutionOutput(success: false, content: drawRes.message)
        }

        // 3. After the live stroke finishes, rest the bubbly cursor gently beside the target
        try? await Task.sleep(for: .milliseconds(650))
        guard !Task.isCancelled else { return ToolExecutionOutput(success: false, content: "Cancelled") }
        let restPt = CGPoint(x: rect.maxX + 18, y: rect.maxY + 14)
        _ = await sendOverlay(.glideCursor(globalPoint: restPt, mode: .pointing, label: resolvedLabel))

        return ToolExecutionOutput(
            success: true,
            content: "Pointed and drew \(shape.rawValue) around \"\(resolvedLabel)\" at (\(Int(rect.minX)), \(Int(rect.minY)), \(Int(rect.width))x\(Int(rect.height)))."
        )
    }

    private func defaultCanvasBox(width: CGFloat = 420, height: CGFloat = 420) async -> CGRect {
        let activeScreenGlobal: CGRect = await MainActor.run { () -> CGRect in
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
            let primaryH = NSScreen.screens.first?.frame.height ?? (screen?.frame.height ?? 900)
            let f = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            return CGRect(x: f.minX, y: primaryH - f.maxY, width: f.width, height: f.height)
        }
        return CGRect(x: activeScreenGlobal.midX - width / 2, y: activeScreenGlobal.midY - height / 2, width: width, height: height)
    }

    /// Smart coordinate mapper that prevents pixel coordinates from being multiplied by canvasBox.width
    /// and thrown tens of thousands of pixels off-screen when normalized=true.
    private func smartMapPoint(_ x: CGFloat, _ y: CGFloat, canvasBox: CGRect, normalized: Bool) -> CGPoint {
        guard x.isFinite, y.isFinite else { return CGPoint(x: canvasBox.midX, y: canvasBox.midY) }
        if normalized {
            // Normalized coordinates sit around 0..1 (allow slight bleed up to -0.5..2.0).
            if abs(x) <= 2.0 && abs(y) <= 2.0 {
                return CGPoint(x: canvasBox.minX + x * canvasBox.width, y: canvasBox.minY + y * canvasBox.height)
            }
            // Model accidentally sent canvas-local pixel coordinates (e.g. 0..420) with normalized=true.
            if x >= 0 && y >= 0 && x <= canvasBox.width * 1.25 && y <= canvasBox.height * 1.25 {
                return CGPoint(x: canvasBox.minX + x, y: canvasBox.minY + y)
            }
        }
        return CGPoint(x: x, y: y)
    }

    private func parseStrokes(_ rawStrokes: [[String: Any]], canvasBox: CGRect, normalized: Bool) -> [FreeformStroke] {
        var built: [FreeformStroke] = []
        for item in rawStrokes {
            let color = (item["color"] as? String) ?? (item["stroke"] as? String) ?? (item["stroke_color"] as? String)
            let fill = (item["fill"] as? String) ?? (item["fill_color"] as? String)
            let lineWidth = doubleVal(item["line_width"] ?? item["stroke_width"]) ?? 3.8
            let closed = (item["closed"] as? Bool) ?? false

            if let svg = ((item["svg_d"] as? String) ?? (item["d"] as? String) ?? (item["path"] as? String)),
               !svg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let looksNormalized = normalized && svgLooksNormalized(svg)
                let transformed = looksNormalized ? transformNormalizedSVG(svg, in: canvasBox) : svg
                built.append(FreeformStroke(svgPath: transformed, colorSpec: color, lineWidth: lineWidth, fillColorSpec: fill, closed: closed))
                continue
            }
            if let rawPts = item["points"] as? [[Any]], rawPts.count >= 2 {
                let pts: [CGPoint] = rawPts.compactMap { pair in
                    guard pair.count >= 2, let px = doubleVal(pair[0]), let py = doubleVal(pair[1]), px.isFinite, py.isFinite else { return nil }
                    return smartMapPoint(px, py, canvasBox: canvasBox, normalized: normalized)
                }
                if pts.count >= 2 {
                    built.append(FreeformStroke(points: pts, colorSpec: color, lineWidth: lineWidth, fillColorSpec: fill, closed: closed))
                }
                continue
            }
            if let x1 = doubleVal(item["x1"]), let y1 = doubleVal(item["y1"]),
               let x2 = doubleVal(item["x2"]), let y2 = doubleVal(item["y2"]) {
                let p1 = smartMapPoint(x1, y1, canvasBox: canvasBox, normalized: normalized)
                let p2 = smartMapPoint(x2, y2, canvasBox: canvasBox, normalized: normalized)
                built.append(FreeformStroke(points: [p1, p2], colorSpec: color, lineWidth: lineWidth, fillColorSpec: fill, closed: false))
                continue
            }
            if let shapeName = ((item["shape"] as? String) ?? (item["type"] as? String))?.lowercased() {
                let pts = buildPresetFreeformShape(shapeName, item: item, canvasBox: canvasBox, normalized: normalized)
                if pts.count >= 2 {
                    let autoClose = closed || ["circle", "ellipse", "rect", "rectangle", "star", "polygon"].contains(shapeName)
                    built.append(FreeformStroke(points: pts, colorSpec: color, lineWidth: lineWidth, fillColorSpec: fill, closed: autoClose))
                }
            }
        }
        return built
    }

    private func svgLooksNormalized(_ d: String) -> Bool {
        let pattern = #"[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return true }
        let ns = d as NSString
        let matches = regex.matches(in: d, range: NSRange(location: 0, length: ns.length))
        var maxVal: Double = 0
        for m in matches {
            if let v = Double(ns.substring(with: m.range)) {
                maxVal = max(maxVal, abs(v))
            }
        }
        return maxVal <= 2.5
    }

    private func parseLabels(_ rawLabels: [[String: Any]], canvasBox: CGRect, normalized: Bool) -> [FreeformTextLabel] {
        var built: [FreeformTextLabel] = []
        for lbl in rawLabels {
            guard let text = lbl["text"] as? String, !text.isEmpty,
                  let lx = doubleVal(lbl["x"]), let ly = doubleVal(lbl["y"]) else { continue }
            built.append(
                FreeformTextLabel(
                    text: text,
                    position: smartMapPoint(lx, ly, canvasBox: canvasBox, normalized: normalized),
                    colorSpec: lbl["color"] as? String,
                    fontSize: doubleVal(lbl["font_size"]) ?? 14
                )
            )
        }
        return built
    }

    private func executeDrawFreeform(_ args: [String: Any]) async -> ToolExecutionOutput {
        let w = max(60, doubleVal(args["width"]) ?? 420)
        let h = max(60, doubleVal(args["height"]) ?? 420)
        let defaultBox = await defaultCanvasBox(width: w, height: h)
        let boxX = doubleVal(args["x"]) ?? defaultBox.minX
        let boxY = doubleVal(args["y"]) ?? defaultBox.minY
        let canvasBox = CGRect(x: boxX, y: boxY, width: w, height: h)
        lastCanvasBox = canvasBox

        let normalized = (args["normalized"] as? Bool) ?? true
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = max(4.0, min(60.0, Double(doubleVal(args["duration_seconds"]) ?? 15.0)))

        var builtParts: [DrawingPart] = []
        var droppedParts: [String] = []
        if let rawParts = args["parts"] as? [[String: Any]], !rawParts.isEmpty {
            for (index, rawPart) in rawParts.enumerated() {
                let name = (rawPart["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedName = (name?.isEmpty == false ? name! : "Part \(index + 1)")
                let rawID = (rawPart["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let partID = (rawID?.isEmpty == false ? rawID! : DrawingPart.slug(from: resolvedName))
                let partStrokes = parseStrokes((rawPart["strokes"] as? [[String: Any]]) ?? [], canvasBox: canvasBox, normalized: normalized)
                let partLabels = parseLabels((rawPart["labels"] as? [[String: Any]]) ?? [], canvasBox: canvasBox, normalized: normalized)
                guard !partStrokes.isEmpty || !partLabels.isEmpty else {
                    droppedParts.append(resolvedName)
                    continue
                }
                builtParts.append(DrawingPart(id: partID, name: resolvedName, strokes: partStrokes, labels: partLabels))
            }
        }

        if builtParts.isEmpty, let rawStrokes = args["strokes"] as? [[String: Any]], !rawStrokes.isEmpty {
            let strokes = parseStrokes(rawStrokes, canvasBox: canvasBox, normalized: normalized)
            let labels = parseLabels((args["labels"] as? [[String: Any]]) ?? [], canvasBox: canvasBox, normalized: normalized)
            if !strokes.isEmpty {
                let fallbackName = (title?.isEmpty == false ? title! : "Drawing")
                builtParts.append(
                    DrawingPart(
                        id: DrawingPart.slug(from: fallbackName) + "_" + String(UUID().uuidString.prefix(6)),
                        name: fallbackName,
                        strokes: strokes,
                        labels: labels
                    )
                )
            }
        }

        guard !builtParts.isEmpty else {
            let detail = droppedParts.isEmpty ? "" : " (invalid/empty geometry in: \(droppedParts.joined(separator: ", ")))"
            return ToolExecutionOutput(success: false, content: "draw_freeform failed: no valid strokes or labels were parsed\(detail). Provide valid `points`, `shape`, or `svg_d` strokes.")
        }

        let drawing = FreeformDrawing(
            title: title,
            bounds: canvasBox,
            parts: builtParts,
            animateCursorAlongPath: true
        )
        _ = await sendOverlay(.setCursorSuppressed(false))
        let overlayResult = await sendOverlay(.showFreeformDrawing(drawing: drawing, autoClearSeconds: duration))
        guard overlayResult.success else {
            return ToolExecutionOutput(success: false, content: overlayResult.message)
        }

        let partNames = builtParts.map(\.name).joined(separator: ", ")
        return ToolExecutionOutput(
            success: true,
            content: "Drew\(title.map { " \($0)" } ?? " diagram") with \(builtParts.count) named part(s): \(partNames)."
        )
    }

    private func executeUpdateCanvas(_ args: [String: Any]) async -> ToolExecutionOutput {
        let action = ((args["action"] as? String) ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let partName = ((args["part_name"] as? String)
            ?? (args["part"] as? String)
            ?? (args["part_id"] as? String)
            ?? (args["name"] as? String)
            ?? (args["id"] as? String)
            ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (args["normalized"] as? Bool) ?? true
        let canvasBox: CGRect
        if let existing = lastCanvasBox {
            canvasBox = existing
        } else {
            let fresh = await defaultCanvasBox()
            lastCanvasBox = fresh
            canvasBox = fresh
        }

        switch action {
        case "focus_part":
            guard !partName.isEmpty else {
                return ToolExecutionOutput(success: false, content: "focus_part requires part_name.")
            }
            let zoomScale = doubleVal(args["zoom_scale"])
            let dimRest = (args["dim_rest"] as? Bool) ?? true
            let res = await sendOverlay(.updateCanvas(.focusPart(query: partName, zoomScale: zoomScale, dimRest: dimRest)))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "update_part":
            guard !partName.isEmpty else {
                return ToolExecutionOutput(success: false, content: "update_part requires part_name.")
            }
            let scale = doubleVal(args["scale"])
            let rawDX = doubleVal(args["dx"])
            let rawDY = doubleVal(args["dy"])
            let dx = rawDX.map { (normalized && abs($0) <= 2.0) ? $0 * canvasBox.width : $0 }
            let dy = rawDY.map { (normalized && abs($0) <= 2.0) ? $0 * canvasBox.height : $0 }
            let color = (args["color"] as? String) ?? (args["stroke"] as? String) ?? (args["stroke_color"] as? String)
            let fill = (args["fill"] as? String) ?? (args["fill_color"] as? String)
            let opacity = doubleVal(args["opacity"]).map { Double($0) }
            let newName = (args["new_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawStrokes = (args["strokes"] as? [[String: Any]]) ?? []
            let rawLabels = (args["labels"] as? [[String: Any]]) ?? []
            let addedStrokes = parseStrokes(rawStrokes, canvasBox: canvasBox, normalized: normalized)
            let addedLabels = parseLabels(rawLabels, canvasBox: canvasBox, normalized: normalized)

            if !rawStrokes.isEmpty && addedStrokes.isEmpty {
                return ToolExecutionOutput(success: false, content: "update_part failed: none of the supplied strokes for '\(partName)' had valid geometry.")
            }

            // Default to replacing strokes when new strokes are supplied (unless explicitly appending),
            // so updating a part's geometry never leaves stale strokes behind.
            let appendExplicit = (args["append_strokes"] as? Bool) ?? false
            let replaceStrokes = (args["replace_strokes"] as? Bool) ?? (!addedStrokes.isEmpty && !appendExplicit)

            let res = await sendOverlay(.updateCanvas(.updatePart(
                query: partName,
                scale: scale,
                dx: dx,
                dy: dy,
                colorSpec: color,
                fillColorSpec: fill,
                opacity: opacity,
                newName: newName,
                addedStrokes: addedStrokes,
                addedLabels: addedLabels,
                replaceStrokes: replaceStrokes
            )))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "add_part":
            let resolvedName = partName.isEmpty ? "Added Part" : partName
            let strokes = parseStrokes((args["strokes"] as? [[String: Any]]) ?? [], canvasBox: canvasBox, normalized: normalized)
            let labels = parseLabels((args["labels"] as? [[String: Any]]) ?? [], canvasBox: canvasBox, normalized: normalized)
            guard !strokes.isEmpty || !labels.isEmpty else {
                return ToolExecutionOutput(success: false, content: "add_part failed: requires valid strokes or labels.")
            }
            let part = DrawingPart(id: DrawingPart.slug(from: resolvedName), name: resolvedName, strokes: strokes, labels: labels)
            let res = await sendOverlay(.updateCanvas(.addPart(part)))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "remove_part":
            guard !partName.isEmpty else {
                return ToolExecutionOutput(success: false, content: "remove_part requires part_name.")
            }
            let res = await sendOverlay(.updateCanvas(.removePart(query: partName)))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "zoom_in":
            let factor = doubleVal(args["zoom_scale"]) ?? 1.35
            let res = await sendOverlay(.updateCanvas(.zoomIn(factor: factor)))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "zoom_out":
            let factor = doubleVal(args["zoom_scale"]) ?? 1.35
            let res = await sendOverlay(.updateCanvas(.zoomOut(factor: factor)))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "reset_zoom":
            let res = await sendOverlay(.updateCanvas(.resetZoom))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "center":
            let res = await sendOverlay(.updateCanvas(.center))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "dim_rest":
            let res = await sendOverlay(.updateCanvas(.dimRest))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "undim":
            let res = await sendOverlay(.updateCanvas(.undim))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "undo":
            let res = await sendOverlay(.updateCanvas(.undo))
            return ToolExecutionOutput(success: res.success, content: res.message)

        default:
            return ToolExecutionOutput(success: false, content: "Unsupported update_canvas action: \(action)")
        }
    }

    private func buildPresetFreeformShape(
        _ shape: String,
        item: [String: Any],
        canvasBox: CGRect,
        normalized: Bool
    ) -> [CGPoint] {
        func mapPt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            smartMapPoint(x, y, canvasBox: canvasBox, normalized: normalized)
        }
        func mapRX(_ v: CGFloat) -> CGFloat { (normalized && abs(v) <= 2.0) ? v * canvasBox.width : v }
        func mapRY(_ v: CGFloat) -> CGFloat { (normalized && abs(v) <= 2.0) ? v * canvasBox.height : v }

        switch shape {
        case "circle", "ellipse":
            let cx = doubleVal(item["cx"]) ?? 0.5
            let cy = doubleVal(item["cy"]) ?? 0.5
            let rFallback = doubleVal(item["r"] ?? item["radius"]) ?? 0.35
            let rx = mapRX(doubleVal(item["rx"]) ?? rFallback)
            let ry = mapRY(doubleVal(item["ry"]) ?? rFallback)
            let center = mapPt(cx, cy)
            let steps = 40
            return (0...steps).map { i in
                let angle = (CGFloat(i) / CGFloat(steps)) * .pi * 2
                return CGPoint(x: center.x + cos(angle) * rx, y: center.y + sin(angle) * ry)
            }

        case "rect", "rectangle":
            let x = doubleVal(item["x"]) ?? 0.2
            let y = doubleVal(item["y"]) ?? 0.2
            let w = doubleVal(item["width"]) ?? 0.6
            let h = doubleVal(item["height"]) ?? 0.6
            return [mapPt(x, y), mapPt(x + w, y), mapPt(x + w, y + h), mapPt(x, y + h), mapPt(x, y)]

        case "star":
            let cx = doubleVal(item["cx"]) ?? 0.5
            let cy = doubleVal(item["cy"]) ?? 0.5
            let outerR = doubleVal(item["r"]) ?? 0.38
            let innerR = outerR * 0.42
            let spikes = max(3, min(12, (item["sides"] as? Int) ?? 5))
            let center = mapPt(cx, cy)
            let totalVerts = spikes * 2
            return (0...totalVerts).map { i in
                let angle = -CGFloat.pi / 2 + (CGFloat(i) / CGFloat(totalVerts)) * .pi * 2
                let r = (i % 2 == 0) ? outerR : innerR
                return CGPoint(x: center.x + cos(angle) * mapRX(r), y: center.y + sin(angle) * mapRY(r))
            }

        case "polygon":
            let cx = doubleVal(item["cx"]) ?? 0.5
            let cy = doubleVal(item["cy"]) ?? 0.5
            let r = doubleVal(item["r"]) ?? 0.35
            let sides = max(3, min(16, (item["sides"] as? Int) ?? 6))
            let center = mapPt(cx, cy)
            return (0...sides).map { i in
                let angle = -CGFloat.pi / 2 + (CGFloat(i) / CGFloat(sides)) * .pi * 2
                return CGPoint(x: center.x + cos(angle) * mapRX(r), y: center.y + sin(angle) * mapRY(r))
            }

        case "line", "arrow":
            guard let fromArr = item["from"] as? [Any], fromArr.count >= 2,
                  let toArr = item["to"] as? [Any], toArr.count >= 2,
                  let fx = doubleVal(fromArr[0]), let fy = doubleVal(fromArr[1]),
                  let tx = doubleVal(toArr[0]), let ty = doubleVal(toArr[1]) else { return [] }
            let p1 = mapPt(fx, fy)
            let p2 = mapPt(tx, ty)
            if shape == "line" { return [p1, p2] }
            let angle = atan2(p2.y - p1.y, p2.x - p1.x)
            let headLen: CGFloat = 15
            let spread: CGFloat = .pi / 6
            let left = CGPoint(x: p2.x - headLen * cos(angle - spread), y: p2.y - headLen * sin(angle - spread))
            let right = CGPoint(x: p2.x - headLen * cos(angle + spread), y: p2.y - headLen * sin(angle + spread))
            return [p1, p2, left, p2, right]

        default:
            return []
        }
    }

    private func transformNormalizedSVG(_ d: String, in box: CGRect) -> String {
        let pattern = #"[A-Za-z]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return d }
        let ns = d as NSString
        let tokens = regex.matches(in: d, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }

        var out: [String] = []
        var idx = 0
        var cmd: Character = "M"

        func num() -> CGFloat? {
            guard idx < tokens.count, let v = Double(tokens[idx]) else { return nil }
            idx += 1
            return CGFloat(v)
        }
        func fmt(_ v: CGFloat) -> String { String(format: "%.1f", v) }

        while idx < tokens.count {
            let tok = tokens[idx]
            if tok.count == 1, let ch = tok.first, ch.isLetter {
                cmd = ch
                out.append(tok)
                idx += 1
                if ch == "Z" || ch == "z" { continue }
            }

            switch cmd {
            case "M", "L", "T":
                if let x = num(), let y = num() {
                    out.append(fmt(box.minX + x * box.width))
                    out.append(fmt(box.minY + y * box.height))
                } else { idx += 1 }
            case "m", "l", "t":
                if let dx = num(), let dy = num() {
                    out.append(fmt(dx * box.width))
                    out.append(fmt(dy * box.height))
                } else { idx += 1 }
            case "H":
                if let x = num() { out.append(fmt(box.minX + x * box.width)) } else { idx += 1 }
            case "h":
                if let dx = num() { out.append(fmt(dx * box.width)) } else { idx += 1 }
            case "V":
                if let y = num() { out.append(fmt(box.minY + y * box.height)) } else { idx += 1 }
            case "v":
                if let dy = num() { out.append(fmt(dy * box.height)) } else { idx += 1 }
            case "Q", "S":
                if let x1 = num(), let y1 = num(), let x = num(), let y = num() {
                    out.append(contentsOf: [
                        fmt(box.minX + x1 * box.width), fmt(box.minY + y1 * box.height),
                        fmt(box.minX + x * box.width), fmt(box.minY + y * box.height)
                    ])
                } else { idx += 1 }
            case "q", "s":
                if let x1 = num(), let y1 = num(), let x = num(), let y = num() {
                    out.append(contentsOf: [
                        fmt(x1 * box.width), fmt(y1 * box.height),
                        fmt(x * box.width), fmt(y * box.height)
                    ])
                } else { idx += 1 }
            case "C":
                if let x1 = num(), let y1 = num(), let x2 = num(), let y2 = num(), let x = num(), let y = num() {
                    out.append(contentsOf: [
                        fmt(box.minX + x1 * box.width), fmt(box.minY + y1 * box.height),
                        fmt(box.minX + x2 * box.width), fmt(box.minY + y2 * box.height),
                        fmt(box.minX + x * box.width), fmt(box.minY + y * box.height)
                    ])
                } else { idx += 1 }
            case "c":
                if let x1 = num(), let y1 = num(), let x2 = num(), let y2 = num(), let x = num(), let y = num() {
                    out.append(contentsOf: [
                        fmt(x1 * box.width), fmt(y1 * box.height),
                        fmt(x2 * box.width), fmt(y2 * box.height),
                        fmt(x * box.width), fmt(y * box.height)
                    ])
                } else { idx += 1 }
            case "A", "a":
                if let rx = num(), let ry = num(), let rot = num(), let la = num(), let sw = num(), let x = num(), let y = num() {
                    let isRel = (cmd == "a")
                    out.append(contentsOf: [
                        fmt(rx * box.width), fmt(ry * box.height), fmt(rot), fmt(la), fmt(sw),
                        fmt(isRel ? x * box.width : box.minX + x * box.width),
                        fmt(isRel ? y * box.height : box.minY + y * box.height)
                    ])
                } else { idx += 1 }
            default:
                idx += 1
            }
        }
        return out.joined(separator: " ")
    }

    private func inferredUIAction(from args: [String: Any]) -> String {
        if let explicit = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !explicit.isEmpty {
            return explicit
        }
        if args["steps"] is [[String: Any]] {
            return "batch"
        }
        if let text = args["text"] as? String, !text.isEmpty {
            return "type"
        }
        if let key = args["key"] as? String, !key.isEmpty {
            return "press_key"
        }
        if args["element_index"] != nil
            || !((args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
            || (args["x"] != nil && args["y"] != nil) {
            return "click"
        }
        return ""
    }

    private func classifySingleUIInteractSafety(
        _ args: [String: Any],
        inheritedAppName: String?
    ) -> ToolSafetyDisposition {
        let action = inferredUIAction(from: args)
        let rawApp = (args["app_name"] as? String) ?? inheritedAppName ?? ""
        let appName = rawApp.lowercased()
        let query = ((args["query"] as? String) ?? "").lowercased()
        let key = ((args["key"] as? String) ?? "").lowercased()
        let pressEnter = (args["press_enter"] as? Bool) ?? false

        let messagingApps = ["messages", "mail", "slack", "discord", "whatsapp", "telegram"]
        let isMessagingApp = messagingApps.contains(where: { appName.contains($0) })

        // Hard guardrail: NEVER auto-send a message, email, or destructive action!
        if (action == "type" && pressEnter && isMessagingApp)
            || (action == "press_enter" && isMessagingApp)
            || (action == "press_key" && (key == "return" || key == "enter") && isMessagingApp) {
            let targetApp = rawApp.isEmpty ? "Messages" : rawApp
            let text = (args["text"] as? String) ?? ""
            let step = text.isEmpty
                ? "Send message in \(targetApp)"
                : "Type and send in \(targetApp): \"\(text)\""
            return .requiresConfirmation(
                title: "Send in \(targetApp)?",
                steps: [step]
            )
        }

        if action == "click" || action == "double_click" {
            let riskyTargets = ["send", "delete", "trash", "remove", "empty", "submit", "purchase", "buy", "pay", "erase", "format"]
            if riskyTargets.contains(where: { query.contains($0) }) {
                return .requiresConfirmation(
                    title: "Confirm click \"\(query)\"?",
                    steps: ["Click \"\(query)\" in \(rawApp.isEmpty ? "frontmost app" : rawApp)"]
                )
            }
        }

        return .safeImmediate
    }

    private func executeUIInteract(_ args: [String: Any]) async -> ToolExecutionOutput {
        let action = ((args["action"] as? String) ?? "").lowercased()
        let rawSteps = (args["steps"] as? [[String: Any]]) ?? (args["batch"] as? [[String: Any]])
        if action == "batch" || (rawSteps != nil && !rawSteps!.isEmpty) {
            guard let steps = rawSteps, !steps.isEmpty else {
                return ToolExecutionOutput(success: false, content: "ui_interact batch requires a non-empty `steps` array.")
            }
            return await executeUIInteractBatch(
                steps,
                defaultAppName: args["app_name"] as? String,
                defaultCoordSpace: args["coordinate_space"] as? String
            )
        }
        return await executeSingleUIInteract(args)
    }

    private func executeUIInteractBatch(
        _ rawSteps: [[String: Any]],
        defaultAppName: String?,
        defaultCoordSpace: String?
    ) async -> ToolExecutionOutput {
        // Suppress and hide Glider's own overlay cursor across the entire batch (including inter-step
        // settle pauses) so only Cua Driver's animated cursor is visible.
        _ = await sendOverlay(.setCursorSuppressed(true))
        _ = await sendOverlay(.hideCursor)

        let maxSteps = 16
        let stepsToRun = Array(rawSteps.prefix(maxSteps))
        let total = stepsToRun.count
        var succeededLines: [String] = []
        var lastAppName = defaultAppName

        for (index, rawStep) in stepsToRun.enumerated() {
            if Task.isCancelled {
                let verify = await finalBatchVerificationSummary(appName: lastAppName)
                let body = (succeededLines + ["Step \(index + 1)/\(total) CANCELLED", verify]).joined(separator: "\n")
                return ToolExecutionOutput(success: false, content: "Batch cancelled after \(succeededLines.count)/\(total) step(s):\n\(body)")
            }

            var stepArgs = rawStep
            if stepArgs["app_name"] == nil, let defaultAppName, !defaultAppName.isEmpty {
                stepArgs["app_name"] = defaultAppName
            }
            if stepArgs["coordinate_space"] == nil, let defaultCoordSpace, !defaultCoordSpace.isEmpty {
                stepArgs["coordinate_space"] = defaultCoordSpace
            }
            if let explicitApp = stepArgs["app_name"] as? String, !explicitApp.isEmpty {
                lastAppName = explicitApp
            }

            let stepAction = ((stepArgs["action"] as? String) ?? "").lowercased()
            let stepDesc = describeBatchStep(stepArgs)
            let result = await executeSingleUIInteract(stepArgs, inBatch: true)
            let compactOutput = result.content.replacingOccurrences(of: "\n", with: " | ")

            if !result.success {
                let verify = await finalBatchVerificationSummary(appName: lastAppName)
                var lines = ["Batch stopped on step \(index + 1)/\(total) (\(succeededLines.count) succeeded, 1 failed):"]
                lines.append(contentsOf: succeededLines)
                lines.append("✗ Step \(index + 1)/\(total) [\(stepDesc)] FAILED: \(compactOutput)")
                lines.append(verify)
                return ToolExecutionOutput(success: false, content: lines.joined(separator: "\n"))
            }

            succeededLines.append("✓ Step \(index + 1)/\(total) [\(stepDesc)]: \(compactOutput)")

            // Brief settle pause between non-wait steps so focus/input state lands before the next step.
            if index + 1 < total && stepAction != "wait" && stepAction != "sleep" {
                try? await Task.sleep(for: .milliseconds(120))
            }
        }

        let verify = await finalBatchVerificationSummary(appName: lastAppName)
        var lines = ["Batch completed (\(total)/\(total) steps succeeded):"]
        lines.append(contentsOf: succeededLines)
        if rawSteps.count > maxSteps {
            lines.append("Note: truncated to \(maxSteps) steps (received \(rawSteps.count)).")
        }
        lines.append(verify)
        return ToolExecutionOutput(success: true, content: lines.joined(separator: "\n"))
    }

    private func describeBatchStep(_ args: [String: Any]) -> String {
        let action = ((args["action"] as? String) ?? "?").lowercased()
        switch action {
        case "click", "double_click":
            if let q = args["query"] as? String, !q.isEmpty { return "\(action) \"\(q.prefix(32))\"" }
            if let idx = args["element_index"] as? Int { return "\(action) #\(idx)" }
            if let x = doubleVal(args["x"]), let y = doubleVal(args["y"]) { return "\(action) (\(Int(x)),\(Int(y)))" }
            return action
        case "type":
            let txt = (args["text"] as? String) ?? ""
            let enterSuffix = ((args["press_enter"] as? Bool) == true) ? " + Enter" : ""
            return "type \"\(txt.prefix(32))\"\(enterSuffix)"
        case "press_key":
            let key = (args["key"] as? String) ?? "?"
            let mods = (args["modifiers"] as? [String]) ?? []
            return mods.isEmpty ? "press_key \(key)" : "press_key \(mods.joined(separator: "+"))+\(key)"
        case "press_enter":
            return "press_enter"
        case "wait", "sleep":
            if let secs = doubleVal(args["seconds"]) { return "wait \(String(format: "%.2f", secs))s" }
            if let ms = doubleVal(args["milliseconds"]) { return "wait \(Int(ms))ms" }
            return "wait"
        default:
            if let app = args["app_name"] as? String, !app.isEmpty { return "\(action) \(app)" }
            return action
        }
    }

    private func finalBatchVerificationSummary(appName: String?) async -> String {
        let snapshot: (app: String, windowTitle: String, focusedSummary: String?) = await MainActor.run {
            let targetApp: NSRunningApplication?
            if let appName, !appName.isEmpty {
                targetApp = NSWorkspace.shared.runningApplications.first {
                    ($0.localizedName ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
                        || ($0.bundleIdentifier ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
                } ?? NSWorkspace.shared.frontmostApplication
            } else {
                targetApp = NSWorkspace.shared.frontmostApplication
            }

            let resolvedApp = targetApp?.localizedName ?? (appName ?? "Unknown")
            var winTitle = ""
            var focusedSummary: String?

            if let pid = targetApp?.processIdentifier {
                if let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                    for win in windowList {
                        let ownerPID = (win[kCGWindowOwnerPID as String] as? Int32) ?? -1
                        let layer = (win[kCGWindowLayer as String] as? Int) ?? -1
                        if ownerPID == pid && layer == 0,
                           let name = win[kCGWindowName as String] as? String,
                           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            winTitle = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            break
                        }
                    }
                }

                if AXIsProcessTrusted() {
                    let appElem = AXUIElementCreateApplication(pid)
                    var focusedRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                       let rawElem = focusedRef,
                       CFGetTypeID(rawElem) == AXUIElementGetTypeID() {
                        let focused = unsafeDowncast(rawElem, to: AXUIElement.self)
                        func axStr(_ attr: CFString) -> String? {
                            var val: CFTypeRef?
                            guard AXUIElementCopyAttributeValue(focused, attr, &val) == .success,
                                  let s = val as? String else { return nil }
                            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                            return trimmed.isEmpty ? nil : trimmed
                        }
                        let role = axStr(kAXRoleAttribute as CFString) ?? "AXElement"
                        let title = axStr(kAXTitleAttribute as CFString) ?? axStr(kAXDescriptionAttribute as CFString)
                        let value = axStr(kAXValueAttribute as CFString)
                        var parts = [role]
                        if let title { parts.append("title=\"\(title.prefix(60))\"") }
                        if let value { parts.append("value=\"\(value.prefix(80))\"") }
                        focusedSummary = parts.joined(separator: " ")
                    }
                }
            }
            return (resolvedApp, winTitle, focusedSummary)
        }

        let winSuffix = snapshot.windowTitle.isEmpty ? "" : " — \(snapshot.windowTitle)"
        if let focused = snapshot.focusedSummary {
            return "[Batch AX state: \(snapshot.app)\(winSuffix) | focused: \(focused)]"
        }
        return "[Batch AX state: \(snapshot.app)\(winSuffix) | focused: unavailable]"
    }

    private func executeSingleUIInteract(_ args: [String: Any], inBatch: Bool = false) async -> ToolExecutionOutput {
        let action = inferredUIAction(from: args)
        let appName = args["app_name"] as? String
        let elementIndex = args["element_index"] as? Int
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (args["text"] as? String) ?? ""
        let key = (args["key"] as? String) ?? ""
        let modifiers = (args["modifiers"] as? [String]) ?? []
        let pressEnter = (args["press_enter"] as? Bool) ?? false

        let usesCuaDriverCursor = ["focus_app", "close_tab", "click", "double_click", "type", "press_key", "press_enter", "draft_message"].contains(action)
        if usesCuaDriverCursor {
            _ = await sendOverlay(.setCursorSuppressed(true))
            _ = await sendOverlay(.hideCursor)
        }

        do {
            if let appName, !appName.isEmpty, ["click", "double_click", "type", "press_key"].contains(action) {
                let alreadyRunning = await MainActor.run {
                    NSWorkspace.shared.runningApplications.contains {
                        ($0.localizedName ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
                    }
                }
                if !alreadyRunning {
                    _ = try? await accessibilityBridge.backgroundFocusApp(appName)
                    try? await Task.sleep(for: .milliseconds(380))
                }
            }

            switch action {
            case "inspect_screen":
                return await executeInspectScreen(args)

            case "focus_app":
                guard let target = appName ?? query, !target.isEmpty else {
                    return ToolExecutionOutput(success: false, content: "Missing app_name for focus_app.")
                }
                let res = try await accessibilityBridge.backgroundFocusApp(target)
                return ToolExecutionOutput(success: true, content: res)

            case "quit_app":
                guard let target = appName ?? query, !target.isEmpty else {
                    return ToolExecutionOutput(success: false, content: "Missing app_name for quit_app.")
                }
                let terminated = await MainActor.run { () -> Bool in
                    let matches = NSWorkspace.shared.runningApplications.filter {
                        ($0.localizedName ?? "").localizedCaseInsensitiveCompare(target) == .orderedSame
                            || ($0.bundleIdentifier ?? "").localizedCaseInsensitiveCompare(target) == .orderedSame
                    }
                    guard !matches.isEmpty else { return false }
                    for app in matches { app.terminate() }
                    return true
                }
                if terminated {
                    return ToolExecutionOutput(success: true, content: "Closed \(target).")
                }
                return ToolExecutionOutput(success: true, content: "\(target) was not running.")

            case "close_tab":
                if let appName, !appName.isEmpty {
                    _ = try? await accessibilityBridge.backgroundFocusApp(appName)
                    try? await Task.sleep(for: .milliseconds(160))
                }
                let res = try await accessibilityBridge.backgroundPressKey("w", modifiers: ["command"], appName: appName)
                return ToolExecutionOutput(success: true, content: "Closed active tab in \(appName ?? "frontmost app") (\(res)).")

            case "click", "double_click":
                var targetIndex = elementIndex
                var targetPoint: CGPoint?
                var targetLabel = query ?? "Target"
                let coordSpace = ((args["coordinate_space"] as? String) ?? "global").lowercased()

                // 1. Always prefer exact AX element frame center (midX, midY) when query is provided.
                if targetIndex == nil, let query, !query.isEmpty {
                    let matches = try await accessibilityBridge.findElements(matching: query, appName: appName)
                    if let best = matches.first {
                        targetIndex = best.id.hasPrefix("cua-") ? best.index : nil
                        targetPoint = CGPoint(x: best.frame.midX, y: best.frame.midY)
                        targetLabel = best.title ?? query
                        let winOrigin = best.windowOrigin.map { "(\(String(format: "%.1f", $0.x)), \(String(format: "%.1f", $0.y)))" } ?? "none"
                        GliderLogger.shared.info(
                            "ClickCoord",
                            "AX resolved target=\"\(targetLabel)\" id=\(best.id) role=\(best.role) rawFrame=(\(String(format: "%.1f", best.frame.minX)), \(String(format: "%.1f", best.frame.minY)), \(String(format: "%.1f", best.frame.width))x\(String(format: "%.1f", best.frame.height))) clickCenter=(\(String(format: "%.1f", best.frame.midX)), \(String(format: "%.1f", best.frame.midY))) windowOrigin=\(winOrigin)"
                        )
                    }
                } else if let idx = targetIndex,
                          let inspection = try? await accessibilityBridge.inspectWindow(appName: appName, maxElements: 140),
                          let el = inspection.elements.first(where: { $0.index == idx }) {
                    targetIndex = el.id.hasPrefix("cua-") ? el.index : nil
                    targetPoint = CGPoint(x: el.frame.midX, y: el.frame.midY)
                    targetLabel = el.title ?? "#\(idx)"
                    let winOrigin = el.windowOrigin.map { "(\(String(format: "%.1f", $0.x)), \(String(format: "%.1f", $0.y)))" } ?? "none"
                    GliderLogger.shared.info(
                        "ClickCoord",
                        "AX-index resolved target=\"\(targetLabel)\" id=\(el.id) rawFrame=(\(String(format: "%.1f", el.frame.minX)), \(String(format: "%.1f", el.frame.minY)), \(String(format: "%.1f", el.frame.width))x\(String(format: "%.1f", el.frame.height))) clickCenter=(\(String(format: "%.1f", el.frame.midX)), \(String(format: "%.1f", el.frame.midY))) windowOrigin=\(winOrigin)"
                    )
                }

                // 2. Fallback to explicit (x, y) — mapping vision_pixels through exact display scale & origin.
                if targetPoint == nil, let rawX = doubleVal(args["x"]), let rawY = doubleVal(args["y"]) {
                    targetPoint = mapInputPoint(rawX: rawX, rawY: rawY, coordSpace: coordSpace, label: "click:\(targetLabel)")
                }

                // Keep Glider's overlay cursor suppressed while Cua Driver drives the pointer.
                try Task.checkCancellation()
                let res = try await accessibilityBridge.backgroundClick(
                    elementIndex: targetIndex,
                    globalPoint: targetPoint,
                    doubleClick: action == "double_click",
                    appName: appName
                )
                // Only show Glider's own purple cursor when cua-driver is offline/inactive and
                // native AXPress executed outside a cua-driver batch.
                if !inBatch, res == "Pressed via native AX", let pt = targetPoint {
                    _ = await sendOverlay(.setCursorSuppressed(false))
                    _ = await sendOverlay(.glideCursor(globalPoint: pt, mode: .pointing, label: targetLabel))
                    _ = await sendOverlay(.clickPulse(globalPoint: pt, label: targetLabel))
                }
                return ToolExecutionOutput(success: true, content: res)

            case "type":
                // Resolve target field (element_index first, then query, then explicit coordinates) and focus it reliably before typing.
                var typePoint: CGPoint?
                var typeIndex: Int? = elementIndex
                var typeLabel = query ?? "Field"
                let coordSpace = ((args["coordinate_space"] as? String) ?? "global").lowercased()
                if let idx = typeIndex,
                   let inspection = try? await accessibilityBridge.inspectWindow(appName: appName, maxElements: 180),
                   let el = inspection.elements.first(where: { $0.index == idx }) {
                    typeIndex = el.id.hasPrefix("cua-") ? el.index : nil
                    typePoint = CGPoint(x: el.frame.midX, y: el.frame.midY)
                    typeLabel = el.title ?? "#\(idx)"
                } else if let query, !query.isEmpty {
                    if let matches = try? await accessibilityBridge.findElements(matching: query, appName: appName),
                       let best = matches.first {
                        typeIndex = best.id.hasPrefix("cua-") ? best.index : nil
                        typePoint = CGPoint(x: best.frame.midX, y: best.frame.midY)
                        typeLabel = best.title ?? query
                    }
                } else if let rawX = doubleVal(args["x"]), let rawY = doubleVal(args["y"]) {
                    typePoint = mapInputPoint(rawX: rawX, rawY: rawY, coordSpace: coordSpace, label: "type:\(typeLabel)")
                }
                if let pt = typePoint {
                    var clickRes = ""
                    do {
                        clickRes = try await accessibilityBridge.backgroundClick(elementIndex: typeIndex, globalPoint: pt, doubleClick: false, appName: appName)
                    } catch {
                        if let appName, !appName.isEmpty {
                            _ = try? await accessibilityBridge.backgroundFocusApp(appName)
                            try? await Task.sleep(for: .milliseconds(160))
                        }
                        clickRes = (try? await accessibilityBridge.backgroundClick(elementIndex: typeIndex, globalPoint: pt, doubleClick: false, appName: appName)) ?? ""
                    }
                    if !inBatch, clickRes == "Pressed via native AX" {
                        _ = await sendOverlay(.setCursorSuppressed(false))
                        _ = await sendOverlay(.glideCursor(globalPoint: pt, mode: .pointing, label: typeLabel))
                        _ = await sendOverlay(.clickPulse(globalPoint: pt, label: typeLabel))
                    }
                    try? await Task.sleep(for: .milliseconds(180))
                }
                if isMessagingAppName(appName), await isFocusedElementRecipientField(appName: appName) {
                    return ToolExecutionOutput(
                        success: false,
                        content: "Focused field in \(appName ?? "Messages") is a recipient (To:) field, not the message body. Select the conversation thread and message input field before typing or claiming it is ready."
                    )
                }
                let res = try await accessibilityBridge.backgroundType(
                    text: text,
                    appName: appName,
                    pressEnter: pressEnter
                )
                try? await Task.sleep(for: .milliseconds(150))
                let verification = await verifyTypedValue(expected: text, appName: appName, pressEnter: pressEnter)
                return ToolExecutionOutput(success: true, content: "\(res)\n\(verification)")

            case "press_key":
                guard !key.isEmpty else {
                    return ToolExecutionOutput(success: false, content: "Missing key for press_key.")
                }
                let res = try await accessibilityBridge.backgroundPressKey(key, modifiers: modifiers, appName: appName)
                return ToolExecutionOutput(success: true, content: res)

            case "press_enter":
                let res = try await accessibilityBridge.backgroundPressKey("return", modifiers: [], appName: appName)
                return ToolExecutionOutput(success: true, content: res)

            case "wait", "sleep":
                let rawSeconds: Double
                if let s = doubleVal(args["seconds"]) {
                    rawSeconds = Double(s)
                } else if let ms = doubleVal(args["milliseconds"]) {
                    rawSeconds = Double(ms) / 1000.0
                } else {
                    rawSeconds = 0.35
                }
                let clamped = max(0.05, min(10.0, rawSeconds))
                try await Task.sleep(for: .milliseconds(Int((clamped * 1000.0).rounded())))
                return ToolExecutionOutput(success: true, content: "Waited \(String(format: "%.2f", clamped))s.")

            case "find_in_finder":
                guard let needle = query, !needle.isEmpty else {
                    return ToolExecutionOutput(success: false, content: "Missing query (file name or path) for find_in_finder.")
                }

                var resolvedPath: String?
                var extraMatches = 0

                // Support direct file paths (e.g. from conversation memory) immediately without Spotlight delay
                let expandedDirect = expandPath(needle)
                if FileManager.default.fileExists(atPath: expandedDirect) {
                    resolvedPath = expandedDirect
                } else {
                    let search = await executeProcess(
                        executable: "/usr/bin/mdfind",
                        arguments: ["-onlyin", NSHomeDirectory(), "kMDItemDisplayName == '*\(needle)*'cdw"]
                    )
                    let paths = search.content
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) }
                    resolvedPath = paths.first
                    extraMatches = max(0, paths.count - 1)
                }

                if let first = resolvedPath {
                    let fileURL = URL(fileURLWithPath: first)
                    await MainActor.run {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                    // Highlight the revealed file in Finder with live stroke-by-stroke circle
                    try? await Task.sleep(for: .milliseconds(420))
                    if let matches = try? await accessibilityBridge.findElements(matching: fileURL.lastPathComponent, appName: "Finder"),
                       let best = matches.first {
                        _ = await sendOverlay(.setCursorSuppressed(false))
                        _ = await sendOverlay(.glideCursor(globalPoint: CGPoint(x: best.frame.midX, y: best.frame.minY), mode: .drawing, label: fileURL.lastPathComponent))
                        _ = await sendOverlay(.showAnnotation(globalRect: best.frame, shape: .circle, label: fileURL.lastPathComponent, subtitle: "Revealed in Finder", style: .fastAction, autoClearSeconds: 12.0))
                        try? await Task.sleep(for: .milliseconds(620))
                        _ = await sendOverlay(.glideCursor(globalPoint: CGPoint(x: best.frame.maxX + 18, y: best.frame.maxY + 12), mode: .pointing, label: fileURL.lastPathComponent))
                    }
                    let extra = extraMatches > 0 ? " (plus \(extraMatches) more matches)" : ""
                    return ToolExecutionOutput(success: true, content: "Found and revealed \(abbreviatePath(first)) in Finder\(extra).")
                }

                // Fallback: open Finder search window via Cua Driver
                _ = await sendOverlay(.setCursorSuppressed(true))
                _ = await sendOverlay(.hideCursor)
                _ = try await accessibilityBridge.backgroundFocusApp("Finder")
                _ = try await accessibilityBridge.backgroundPressKey("f", modifiers: ["command"], appName: "Finder")
                try? await Task.sleep(for: .milliseconds(250))
                _ = try await accessibilityBridge.backgroundType(text: needle, appName: "Finder", pressEnter: true)
                return ToolExecutionOutput(success: true, content: "Opened Finder search for \"\(needle)\".")

            case "draft_message":
                let recipient = query ?? ""
                let body = text
                // Open Messages safely to draft without EVER sending!
                _ = try? await accessibilityBridge.backgroundFocusApp("Messages")
                if !recipient.isEmpty {
                    let encodedBody = body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
                    let encodedRecip = recipient.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? recipient
                    let urlStr = body.isEmpty ? "sms:\(encodedRecip)" : "sms:\(encodedRecip)&body=\(encodedBody)"
                    if let url = URL(string: urlStr) {
                        _ = await MainActor.run { NSWorkspace.shared.open(url) }
                        try? await Task.sleep(for: .milliseconds(450))
                    }
                }

                // Try highlighting the compose box and typing draft text via Cua Driver if needed
                let recipDesc = recipient.isEmpty ? "current conversation" : recipient
                var typedIntoComposeField = false
                if let matches = try? await accessibilityBridge.findElements(matching: "iMessage", appName: "Messages"),
                   let composeField = matches.first {
                    let center = CGPoint(x: composeField.frame.midX, y: composeField.frame.midY)
                    _ = await sendOverlay(.showAnnotation(globalRect: composeField.frame, shape: .reticle, label: "Draft Ready (Not Sent)", subtitle: "Review before sending", style: .preview, autoClearSeconds: 7.0))
                    if !body.isEmpty {
                        _ = try await accessibilityBridge.backgroundClick(elementIndex: composeField.index, globalPoint: center, doubleClick: false, appName: "Messages")
                        if await isFocusedElementRecipientField(appName: "Messages") {
                            return ToolExecutionOutput(
                                success: false,
                                content: "Messages focus is currently on the recipient (To:) field, NOT the message body for \(recipDesc). Did NOT type or mark the reply ready — open the conversation thread and focus the message field first."
                            )
                        }
                        _ = try await accessibilityBridge.backgroundType(text: body, appName: "Messages", pressEnter: false)
                        typedIntoComposeField = true
                    }
                } else if !body.isEmpty {
                    if await isFocusedElementRecipientField(appName: "Messages") {
                        return ToolExecutionOutput(
                            success: false,
                            content: "Messages focus is currently on the recipient (To:) field, NOT the message body for \(recipDesc). Did NOT type or mark the reply ready — open the conversation thread and focus the message field first."
                        )
                    }
                    _ = try await accessibilityBridge.backgroundType(text: body, appName: "Messages", pressEnter: false)
                    typedIntoComposeField = true
                }

                if typedIntoComposeField {
                    let endedInRecipient = await isFocusedElementRecipientField(appName: "Messages")
                    if endedInRecipient {
                        return ToolExecutionOutput(
                            success: false,
                            content: "Messages focus ended on the recipient (To:) field rather than the message body for \(recipDesc). Do NOT treat this reply as ready or in the right thread."
                        )
                    }
                }
                return ToolExecutionOutput(
                    success: true,
                    content: "Drafted message in Messages for \(recipDesc): \"\(body)\". Did NOT send — waiting for you to review or confirm."
                )

            default:
                return ToolExecutionOutput(success: false, content: "Unsupported ui_interact action: \(action)")
            }
        } catch {
            return ToolExecutionOutput(success: false, content: error.localizedDescription)
        }
    }

    private func executeCaptureScreenVision(_ args: [String: Any]) async -> ToolExecutionOutput {
        do {
            let shot = try await accessibilityBridge.captureDownscaledScreen(maxDimension: 1280)
            lastVisionScreenshot = shot
            let b = shot.globalBounds
            return ToolExecutionOutput(
                success: true,
                content: "Captured downscaled screen (\(shot.imageWidth)x\(shot.imageHeight) JPEG, scale=\(shot.backingScaleFactor)x, covering global logical rect x=\(Int(b.minX)), y=\(Int(b.minY)), w=\(Int(b.width)), h=\(Int(b.height))). Pass raw image pixel coordinates (px, py) with coordinate_space=\"vision_pixels\" directly to point_or_draw or ui_interact so Glider performs exact floating-point mapping automatically.",
                visionScreenshot: shot
            )
        } catch {
            return ToolExecutionOutput(success: false, content: error.localizedDescription)
        }
    }

    private func formatElementLine(_ el: AXElementSnapshot) -> String {
        let idx = el.index.map { "#\($0)" } ?? el.id
        let text = el.displayText.isEmpty ? "(unlabeled)" : el.displayText
        let r = el.frame
        return "\(idx) [\(el.role)] \"\(text.prefix(80))\" @ (\(Int(r.minX)), \(Int(r.minY)), \(Int(r.width))x\(Int(r.height)))"
    }

    // MARK: - File, Target & Photo Tool Implementations

    private func executeListFiles(_ args: [String: Any]) -> ToolExecutionOutput {
        let rawPath = (args["path"] as? String) ?? "~/Desktop"
        let sortBy = ((args["sort_by"] as? String) ?? "size").lowercased()
        let limit = max(1, min(50, (args["limit"] as? Int) ?? 20))
        let dirURL = URL(fileURLWithPath: expandPath(rawPath))

        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return ToolExecutionOutput(success: false, content: "Could not read folder: \(rawPath)")
        }

        struct Entry {
            let name: String
            let isDir: Bool
            let size: Int64
            let modified: Date
        }

        var entries: [Entry] = urls.map { url in
            let vals = try? url.resourceValues(forKeys: Set(keys))
            let isDir = vals?.isDirectory ?? false
            let size = Int64(vals?.fileSize ?? 0)
            let mod = vals?.contentModificationDate ?? .distantPast
            return Entry(name: url.lastPathComponent, isDir: isDir, size: size, modified: mod)
        }

        switch sortBy {
        case "date":
            entries.sort { $0.modified > $1.modified }
        case "name":
            entries.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        default:
            entries.sort { $0.size > $1.size }
        }

        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let dateFmt = DateFormatter()
        dateFmt.dateStyle = .short
        dateFmt.timeStyle = .none

        let lines = entries.prefix(limit).map { entry -> String in
            let kind = entry.isDir ? "[dir]" : formatter.string(fromByteCount: entry.size)
            return "- \(entry.name) (\(kind), \(dateFmt.string(from: entry.modified)))"
        }

        let header = "Folder \(abbreviatePath(dirURL.path)) (\(entries.count) items, showing top \(min(limit, entries.count)) by \(sortBy)):"
        return ToolExecutionOutput(success: true, content: ([header] + lines).joined(separator: "\n"))
    }

    private func executeReadSnippet(_ args: [String: Any]) -> ToolExecutionOutput {
        guard let rawPath = args["path"] as? String else {
            return ToolExecutionOutput(success: false, content: "Missing path argument.")
        }
        let path = expandPath(rawPath)
        guard let data = FileManager.default.contents(atPath: path) else {
            return ToolExecutionOutput(success: false, content: "Could not read file: \(rawPath)")
        }
        let clipped = data.prefix(6144)
        let text = String(decoding: clipped, as: UTF8.self)
        let suffix = data.count > 6144 ? "\n…[truncated, \(data.count) bytes total]" : ""
        return ToolExecutionOutput(success: true, content: text + suffix)
    }

    private func executeOpenTarget(_ args: [String: Any]) async -> ToolExecutionOutput {
        guard let target = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty else {
            return ToolExecutionOutput(success: false, content: "Missing target.")
        }

        if let url = URL(string: target), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()) {
            _ = await MainActor.run { NSWorkspace.shared.open(url) }
            return ToolExecutionOutput(success: true, content: "Opened URL \(target)")
        }

        let expanded = expandPath(target)
        if FileManager.default.fileExists(atPath: expanded) {
            let fileURL = URL(fileURLWithPath: expanded)
            _ = await MainActor.run { NSWorkspace.shared.open(fileURL) }
            return ToolExecutionOutput(success: true, content: "Opened \(abbreviatePath(expanded))")
        }

        let searchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities"]
        for dir in searchDirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("\(target).app")
            if FileManager.default.fileExists(atPath: candidate.path) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = (executionMode == .foreground)
                _ = try? await NSWorkspace.shared.openApplication(at: candidate, configuration: config)
                let suffix = executionMode == .background ? " in background" : ""
                return ToolExecutionOutput(success: true, content: "Opened app \(target)\(suffix)")
            }
        }

        return ToolExecutionOutput(success: false, content: "Could not find target: \(target)")
    }

    private func executeEditPhoto(_ args: [String: Any]) -> ToolExecutionOutput {
        guard let rawInput = args["input_path"] as? String,
              let operation = (args["operation"] as? String)?.lowercased() else {
            return ToolExecutionOutput(success: false, content: "Missing input_path or operation.")
        }

        let inputPath = expandPath(rawInput)
        let inputURL = URL(fileURLWithPath: inputPath)
        guard FileManager.default.fileExists(atPath: inputPath) else {
            return ToolExecutionOutput(success: false, content: "Image not found: \(rawInput)")
        }

        let overwrite = (args["overwrite"] as? Bool) ?? false
        let value = (args["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let targetExt: String
        if operation == "convert", !value.isEmpty {
            targetExt = value.lowercased() == "jpeg" ? "jpg" : value.lowercased()
        } else {
            targetExt = inputURL.pathExtension.isEmpty ? "png" : inputURL.pathExtension.lowercased()
        }

        let outputURL: URL
        if overwrite && operation != "convert" {
            outputURL = inputURL
        } else {
            let baseName = inputURL.deletingPathExtension().lastPathComponent
            let suffix = operation == "convert" ? "" : "_\(operation)"
            var candidate = inputURL.deletingLastPathComponent()
                .appendingPathComponent("\(baseName)\(suffix).\(targetExt)")
            if candidate == inputURL || FileManager.default.fileExists(atPath: candidate.path) {
                candidate = inputURL.deletingLastPathComponent()
                    .appendingPathComponent("\(baseName)\(suffix)_\(Int(Date().timeIntervalSince1970) % 10000).\(targetExt)")
            }
            outputURL = candidate
        }

        if ["resize", "rotate", "convert"].contains(operation) {
            var sipsArgs: [String] = []
            switch operation {
            case "resize":
                let dim = Int(value) ?? 1600
                sipsArgs = ["-Z", "\(max(64, min(10000, dim)))", inputPath, "--out", outputURL.path]
            case "rotate":
                let deg = Int(value) ?? 90
                sipsArgs = ["-r", "\(deg)", inputPath, "--out", outputURL.path]
            case "convert":
                let sipsFmt = targetExt == "jpg" ? "jpeg" : targetExt
                sipsArgs = ["-s", "format", sipsFmt, inputPath, "--out", outputURL.path]
            default:
                break
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
            proc.arguments = sipsArgs
            let errPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    return ToolExecutionOutput(
                        success: true,
                        content: "Saved edited photo to \(abbreviatePath(outputURL.path))"
                    )
                } else {
                    let errStr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    return ToolExecutionOutput(success: false, content: "sips error: \(errStr)")
                }
            } catch {
                return ToolExecutionOutput(success: false, content: "sips failed: \(error.localizedDescription)")
            }
        }

        guard let ciImage = CIImage(contentsOf: inputURL) else {
            return ToolExecutionOutput(success: false, content: "Could not decode image: \(rawInput)")
        }

        let filtered: CIImage?
        switch operation {
        case "bw":
            filtered = ciImage.applyingFilter("CIPhotoEffectNoir")
        case "sepia":
            let intensity = Double(value) ?? 0.8
            filtered = ciImage.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: intensity])
        case "brightness":
            let amount = Double(value) ?? 0.12
            filtered = ciImage.applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: amount])
        case "contrast":
            let amount = Double(value) ?? 1.15
            filtered = ciImage.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: amount])
        case "saturation":
            let amount = Double(value) ?? 1.25
            filtered = ciImage.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: amount])
        default:
            filtered = nil
        }

        guard let outImage = filtered else {
            return ToolExecutionOutput(success: false, content: "Unsupported photo operation: \(operation)")
        }

        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(outImage, from: outImage.extent) else {
            return ToolExecutionOutput(success: false, content: "Core Image render failed.")
        }

        let utType: UTType = (targetExt == "jpg" || targetExt == "jpeg") ? .jpeg : .png
        guard let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, utType.identifier as CFString, 1, nil) else {
            return ToolExecutionOutput(success: false, content: "Could not create image destination.")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return ToolExecutionOutput(success: false, content: "Failed writing edited image.")
        }

        return ToolExecutionOutput(
            success: true,
            content: "Saved \(operation) photo to \(abbreviatePath(outputURL.path))"
        )
    }

    private func executeFileOperations(_ args: [String: Any]) -> ToolExecutionOutput {
        let ops = (args["operations"] as? [[String: Any]]) ?? []
        let fm = FileManager.default
        var results: [String] = []
        var hadError = false

        for op in ops {
            let action = (op["action"] as? String) ?? ""
            let srcPath = expandPath((op["source"] as? String) ?? "")
            let dstPath = (op["destination"] as? String).map { expandPath($0) }

            do {
                switch action {
                case "mkdir":
                    try fm.createDirectory(atPath: srcPath, withIntermediateDirectories: true)
                    results.append("Created \(abbreviatePath(srcPath))")
                case "move", "rename":
                    guard let dstPath, !dstPath.isEmpty else {
                        hadError = true
                        results.append("Missing destination for \(abbreviatePath(srcPath))")
                        continue
                    }
                    let parentDir = URL(fileURLWithPath: dstPath).deletingLastPathComponent().path
                    if !fm.fileExists(atPath: parentDir) {
                        try fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
                    }
                    try fm.moveItem(atPath: srcPath, toPath: dstPath)
                    results.append("Moved \(abbreviatePath(srcPath)) → \(abbreviatePath(dstPath))")
                case "trash":
                    var trashedURL: NSURL?
                    try fm.trashItem(at: URL(fileURLWithPath: srcPath), resultingItemURL: &trashedURL)
                    results.append("Moved to Trash: \(abbreviatePath(srcPath))")
                default:
                    hadError = true
                    results.append("Skipped unknown action: \(action)")
                }
            } catch {
                hadError = true
                results.append("Failed \(action) \(abbreviatePath(srcPath)): \(error.localizedDescription)")
            }
        }

        return ToolExecutionOutput(success: !hadError, content: results.joined(separator: "\n"))
    }

    private func executeProcess(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 15
    ) async -> ToolExecutionOutput {
        let proc = Process()
        proc.environment = CuaDriverBridge.environment()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        activeProcess = proc
        defer {
            if activeProcess === proc {
                activeProcess = nil
            }
        }

        // Drain stdout/stderr concurrently before termination to prevent >64KB pipe-buffer deadlocks.
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let outReader = Task.detached(priority: .utility) { outHandle.readDataToEndOfFile() }
        let errReader = Task.detached(priority: .utility) { errHandle.readDataToEndOfFile() }

        enum ProcessExitState: Sendable {
            case exited(Int32)
            case timedOut
            case launchFailed(String)
        }

        let exitState: ProcessExitState = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = SingleResumeBox()

                let timeoutTask = Task.detached(priority: .userInitiated) {
                    try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                    guard !Task.isCancelled, gate.tryClaim() else { return }
                    if proc.isRunning {
                        proc.terminate()
                    }
                    continuation.resume(returning: .timedOut)
                }

                proc.terminationHandler = { finished in
                    timeoutTask.cancel()
                    guard gate.tryClaim() else { return }
                    continuation.resume(returning: .exited(finished.terminationStatus))
                }

                do {
                    try proc.run()
                } catch {
                    timeoutTask.cancel()
                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()
                    guard gate.tryClaim() else { return }
                    continuation.resume(returning: .launchFailed(error.localizedDescription))
                }
            }
        } onCancel: {
            if proc.isRunning {
                proc.terminate()
            }
        }

        switch exitState {
        case .launchFailed(let message):
            outReader.cancel()
            errReader.cancel()
            return ToolExecutionOutput(success: false, content: "Process launch failed: \(message)")
        case .timedOut:
            outReader.cancel()
            errReader.cancel()
            return ToolExecutionOutput(success: false, content: "Process timed out after \(Int(timeoutSeconds))s.")
        case .exited(let status):
            let outData = await outReader.value
            let errData = await errReader.value
            let outStr = String(decoding: outData.prefix(6144), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let errStr = String(decoding: errData.prefix(2048), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let combined: String
            if status == 0 {
                combined = outStr.isEmpty ? "Done." : outStr
            } else {
                combined = [outStr, errStr].filter { !$0.isEmpty }.joined(separator: "\n")
            }
            return ToolExecutionOutput(
                success: status == 0,
                content: combined.isEmpty ? "Exit code \(status)" : combined
            )
        }
    }

    // MARK: - Safety & Path Helpers

    private func isShellCommandReadOnly(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let blockedTokens = [
            ">", ">>", "rm ", "mv ", "cp ", "mkdir ", "rmdir ", "touch ", "chmod ", "chown ",
            "sudo ", "kill ", "pkill ", "killall ", "defaults write", "defaults delete",
            "launchctl ", "diskutil ", "dd ", "tee ", "sed -i", "git push", "git reset",
            "git checkout", "git clean", "osascript", "curl -X", "curl --data", "brew install",
            "brew uninstall", "pip ", "npm ", "python", "ruby ", "perl ", "sh ", "bash ", "zsh "
        ]
        let lower = " " + trimmed.lowercased() + " "
        for token in blockedTokens {
            if lower.contains(token) {
                return false
            }
        }

        let allowedLeading = [
            "ls", "du", "df", "find", "stat", "wc", "head", "tail", "cat", "mdfind",
            "sw_vers", "uname", "date", "pwd", "which", "ps", "file", "grep", "rg",
            "sips -g", "uptime", "whoami", "cal", "bc", "echo"
        ]
        return allowedLeading.contains { trimmed.lowercased().hasPrefix($0) }
    }

    private func isAppleScriptMutating(_ script: String) -> Bool {
        let lower = script.lowercased()
        let mutatingKeywords = [
            "delete", "move", "trash", "empty", "do shell script", "quit",
            "shut down", "restart", "sleep", "set volume", "make new", "close", "save", "send "
        ]
        return mutatingKeywords.contains { lower.contains($0) }
    }

    private func expandPath(_ raw: String) -> String {
        (raw as NSString).expandingTildeInPath
    }

    private func abbreviatePath(_ full: String) -> String {
        (full as NSString).abbreviatingWithTildeInPath
    }

    private func parseJSONObject(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private func mapInputPoint(rawX: CGFloat, rawY: CGFloat, coordSpace: String, label: String) -> CGPoint {
        let rawPt = CGPoint(x: rawX, y: rawY)
        if coordSpace == "vision_pixels", let shot = lastVisionScreenshot {
            let mapped = shot.mapVisionPixelToGlobal(rawPt)
            let b = shot.globalBounds
            GliderLogger.shared.info(
                "CoordMap",
                "label=\"\(label)\" space=vision_pixels input=(\(String(format: "%.1f", rawX)), \(String(format: "%.1f", rawY))) image=(\(shot.imageWidth)x\(shot.imageHeight)) targetFrame=(\(String(format: "%.1f", b.minX)), \(String(format: "%.1f", b.minY)), \(String(format: "%.1f", b.width))x\(String(format: "%.1f", b.height))) finalScreen=(\(String(format: "%.1f", mapped.x)), \(String(format: "%.1f", mapped.y)))"
            )
            return mapped
        }
        GliderLogger.shared.info(
            "CoordMap",
            "label=\"\(label)\" space=\(coordSpace) input=(\(String(format: "%.1f", rawX)), \(String(format: "%.1f", rawY))) image=none targetFrame=global finalScreen=(\(String(format: "%.1f", rawX)), \(String(format: "%.1f", rawY)))"
        )
        return rawPt
    }

    private func isMessagingAppName(_ appName: String?) -> Bool {
        guard let lower = appName?.lowercased(), !lower.isEmpty else { return false }
        let messagingApps = ["messages", "mail", "slack", "discord", "whatsapp", "telegram"]
        return messagingApps.contains(where: { lower.contains($0) })
    }

    private func isFocusedElementRecipientField(appName: String?) async -> Bool {
        guard AXIsProcessTrusted() else { return false }
        return await MainActor.run {
            let targetApp: NSRunningApplication?
            if let appName, !appName.isEmpty {
                targetApp = NSWorkspace.shared.runningApplications.first {
                    ($0.localizedName ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
                        || ($0.bundleIdentifier ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
                } ?? NSWorkspace.shared.frontmostApplication
            } else {
                targetApp = NSWorkspace.shared.frontmostApplication
            }
            guard let pid = targetApp?.processIdentifier else { return false }

            let appElem = AXUIElementCreateApplication(pid)
            var focusedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                  let rawElem = focusedRef,
                  CFGetTypeID(rawElem) == AXUIElementGetTypeID() else {
                return false
            }
            let focused = unsafeDowncast(rawElem, to: AXUIElement.self)

            func attrString(_ attr: CFString) -> String {
                var val: CFTypeRef?
                guard AXUIElementCopyAttributeValue(focused, attr, &val) == .success,
                      let s = val as? String else {
                    return ""
                }
                return s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let title = attrString(kAXTitleAttribute as CFString)
            let desc = attrString(kAXDescriptionAttribute as CFString)
            let placeholder = attrString("AXPlaceholderValue" as CFString)
            let identifier = attrString("AXIdentifier" as CFString)
            let combined = [title, desc, placeholder, identifier].filter { !$0.isEmpty }.joined(separator: " ")
            if combined.isEmpty { return false }
            let markers = ["to:", "recipient", "add recipient", "to field", "contact"]
            if markers.contains(where: { combined.contains($0) }) {
                return true
            }
            return title == "to" || desc == "to" || placeholder == "to"
        }
    }

    // MARK: - Web Search, Webpage Fetch & Safe Shell Command

    private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private func executeWebSearch(_ args: [String: Any]) async -> ToolExecutionOutput {
        let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return ToolExecutionOutput(success: false, content: "Missing query for web_search.")
        }
        let requestedMax = (args["max_results"] as? Int) ?? 5
        let maxResults = max(1, min(10, requestedMax))

        var components = URLComponents(string: "https://html.duckduckgo.com/html/")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components?.url else {
            return ToolExecutionOutput(success: false, content: "Could not construct search URL for: \(query)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10.0
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ToolExecutionOutput(success: false, content: "web_search received a non-HTTP response.")
            }
            guard (200...299).contains(http.statusCode) else {
                return ToolExecutionOutput(success: false, content: "web_search failed with HTTP \(http.statusCode).")
            }
            let html = String(decoding: data, as: UTF8.self)
            let results = parseDuckDuckGoResults(html: html, maxResults: maxResults)
            if results.isEmpty {
                return ToolExecutionOutput(success: true, content: "No web results found for \"\(query)\".")
            }
            let formatted = results.enumerated().map { idx, item -> String in
                var line = "\(idx + 1). \(item.title)\n   \(item.url)"
                if !item.snippet.isEmpty {
                    line += "\n   \(item.snippet)"
                }
                return line
            }.joined(separator: "\n")
            return ToolExecutionOutput(success: true, content: "Web search results for \"\(query)\":\n\(formatted)")
        } catch {
            return ToolExecutionOutput(success: false, content: "web_search error: \(error.localizedDescription)")
        }
    }

    private func parseDuckDuckGoResults(html: String, maxResults: Int) -> [(title: String, url: String, snippet: String)] {
        guard let linkRegex = try? NSRegularExpression(
            pattern: #"class="result__a"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive]
        ) else {
            return []
        }
        let snippetRegex = try? NSRegularExpression(
            pattern: #"class="result__snippet"[^>]*>(.*?)</(?:a|div)>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive]
        )

        let ns = html as NSString
        let matches = linkRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var results: [(title: String, url: String, snippet: String)] = []

        for (i, match) in matches.enumerated() {
            if results.count >= maxResults { break }
            guard match.numberOfRanges >= 3 else { continue }
            let rawHref = decodeHTMLEntities(ns.substring(with: match.range(at: 1)))
            let resolvedURL = unwrapDuckDuckGoURL(rawHref)
            let rawTitle = ns.substring(with: match.range(at: 2))
            let title = cleanHTMLText(rawTitle)
            guard !title.isEmpty, !resolvedURL.isEmpty else { continue }

            var snippet = ""
            let start = match.range.location + match.range.length
            let nextLimit = (i + 1 < matches.count) ? matches[i + 1].range.location : ns.length
            let windowLen = min(max(0, nextLimit - start), 1800)
            if windowLen > 0, let snippetRegex {
                let windowRange = NSRange(location: start, length: windowLen)
                if let snipMatch = snippetRegex.firstMatch(in: html, range: windowRange),
                   snipMatch.numberOfRanges >= 2 {
                    snippet = cleanHTMLText(ns.substring(with: snipMatch.range(at: 1)))
                }
            }
            results.append((title: title, url: resolvedURL, snippet: snippet))
        }
        return results
    }

    private func unwrapDuckDuckGoURL(_ rawHref: String) -> String {
        let normalized = rawHref.hasPrefix("//") ? "https:" + rawHref : rawHref
        if let components = URLComponents(string: normalized),
           let uddg = components.queryItems?.first(where: { $0.name == "uddg" })?.value,
           !uddg.isEmpty {
            return uddg
        }
        return normalized
    }

    private func executeFetchWebpage(_ args: [String: Any]) async -> ToolExecutionOutput {
        let rawURL = ((args["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ToolExecutionOutput(success: false, content: "Invalid URL (must start with http:// or https://): \(rawURL)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10.0
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,text/plain;q=0.9", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ToolExecutionOutput(success: false, content: "fetch_webpage received a non-HTTP response.")
            }
            guard (200...299).contains(http.statusCode) else {
                return ToolExecutionOutput(success: false, content: "fetch_webpage failed with HTTP \(http.statusCode) for \(rawURL)")
            }
            let maxBytes = 1_500_000
            let html = String(decoding: data.prefix(maxBytes), as: UTF8.self)
            var cleaned = stripNonContentHTML(html)
            cleaned = cleanHTMLText(cleaned)
            if cleaned.isEmpty {
                return ToolExecutionOutput(success: true, content: "Fetched \(rawURL), but no readable text was found.")
            }
            let maxChars = 6000
            let truncated = cleaned.count > maxChars
                ? String(cleaned.prefix(maxChars)) + "\n…[truncated at \(maxChars) chars]"
                : cleaned
            return ToolExecutionOutput(success: true, content: truncated)
        } catch {
            return ToolExecutionOutput(success: false, content: "fetch_webpage error: \(error.localizedDescription)")
        }
    }

    private func stripNonContentHTML(_ html: String) -> String {
        var output = html
        let patterns = [
            #"<script[^>]*>.*?</script>"#,
            #"<style[^>]*>.*?</style>"#,
            #"<!--.*?-->"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) {
                let range = NSRange(location: 0, length: (output as NSString).length)
                output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: " ")
            }
        }
        return output
    }

    private func cleanHTMLText(_ raw: String) -> String {
        let noTags = raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let decoded = decodeHTMLEntities(noTags)
        return decoded
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decodeHTMLEntities(_ text: String) -> String {
        var result = text
        let named: [(String, String)] = [
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&#x27;", "'"),
            ("&#X27;", "'"),
            ("&apos;", "'"),
            ("&nbsp;", " ")
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        if let decRegex = try? NSRegularExpression(pattern: #"&#(\d+);"#) {
            let ns = result as NSString
            let matches = decRegex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                if let code = Int(ns.substring(with: match.range(at: 1))),
                   let scalar = UnicodeScalar(code) {
                    result = (result as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        if let hexRegex = try? NSRegularExpression(pattern: #"&#[xX]([0-9a-fA-F]+);"#) {
            let ns = result as NSString
            let matches = hexRegex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                if let code = Int(ns.substring(with: match.range(at: 1)), radix: 16),
                   let scalar = UnicodeScalar(code) {
                    result = (result as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        return result
    }

    private func executeSafeShellCommand(_ args: [String: Any]) async -> ToolExecutionOutput {
        let command = ((args["command"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else {
            return ToolExecutionOutput(success: false, content: "Missing command for run_shell_command.")
        }
        if let reason = blockedShellReason(for: command) {
            return ToolExecutionOutput(success: false, content: "Blocked by safety guardrail: \(reason)")
        }
        return await executeShellWithTimeout(command, timeoutSeconds: 15, maxOutputChars: 5000)
    }

    private func blockedShellReason(for command: String) -> String? {
        if command.lowercased().contains("cua-driver") {
            return "Use ui_interact for driver actions, never run_shell_command."
        }
        let checks: [(pattern: String, label: String)] = [
            (#"\brm\s+(-[a-zA-Z]*r[a-zA-Z]*f|-[a-zA-Z]*f[a-zA-Z]*r|-r\s+-f|-f\s+-r)\s+/(\s|$|\*)"#, "destructive rm -rf /"),
            (#"\bsudo\b"#, "sudo is not allowed"),
            (#"\bdiskutil\b"#, "diskutil is not allowed"),
            (#"\bdd\s+"#, "dd is not allowed"),
            (#"\bmkfs\b"#, "mkfs is not allowed"),
            (#"\bcurl\b[^|\n]*\|\s*(sh|bash|zsh)\b"#, "piping curl to shell is not allowed"),
            (#"\bwget\b[^|\n]*\|\s*(sh|bash|zsh)\b"#, "piping wget to shell is not allowed")
        ]
        for check in checks {
            if command.range(of: check.pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return check.label
            }
        }
        return nil
    }

    private final class SingleResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false

        func tryClaim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if resumed { return false }
            resumed = true
            return true
        }
    }

    private func executeShellWithTimeout(
        _ command: String,
        timeoutSeconds: TimeInterval = 15,
        maxOutputChars: Int = 5000
    ) async -> ToolExecutionOutput {
        let proc = Process()
        proc.environment = CuaDriverBridge.environment()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-c", command]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        activeProcess = proc
        defer {
            if activeProcess === proc {
                activeProcess = nil
            }
        }

        // Drain stdout/stderr concurrently before termination to prevent >64KB pipe-buffer deadlocks.
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let outReader = Task.detached(priority: .utility) { outHandle.readDataToEndOfFile() }
        let errReader = Task.detached(priority: .utility) { errHandle.readDataToEndOfFile() }

        enum ShellExitState: Sendable {
            case exited(Int32)
            case timedOut
            case launchFailed(String)
        }

        let exitState: ShellExitState = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = SingleResumeBox()

                let timeoutTask = Task.detached(priority: .userInitiated) {
                    try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                    guard !Task.isCancelled, gate.tryClaim() else { return }
                    if proc.isRunning {
                        proc.terminate()
                    }
                    continuation.resume(returning: .timedOut)
                }

                proc.terminationHandler = { finished in
                    timeoutTask.cancel()
                    guard gate.tryClaim() else { return }
                    continuation.resume(returning: .exited(finished.terminationStatus))
                }

                do {
                    try proc.run()
                } catch {
                    timeoutTask.cancel()
                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()
                    guard gate.tryClaim() else { return }
                    continuation.resume(returning: .launchFailed(error.localizedDescription))
                }
            }
        } onCancel: {
            if proc.isRunning {
                proc.terminate()
            }
        }

        switch exitState {
        case .launchFailed(let message):
            outReader.cancel()
            errReader.cancel()
            return ToolExecutionOutput(success: false, content: "Process launch failed: \(message)")
        case .timedOut:
            outReader.cancel()
            errReader.cancel()
            return ToolExecutionOutput(success: false, content: "Command timed out after \(Int(timeoutSeconds))s.")
        case .exited(let status):
            let outData = await outReader.value
            let errData = await errReader.value
            let outStr = String(decoding: outData, as: UTF8.self)
            let errStr = String(decoding: errData, as: UTF8.self)
            var combined = [outStr, errStr]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if combined.count > maxOutputChars {
                combined = String(combined.prefix(maxOutputChars)) + "\n…[truncated at \(maxOutputChars) chars]"
            }

            let statusOK = (status == 0)
            let resultText = combined.isEmpty
                ? (statusOK ? "Done." : "Exit code \(status)")
                : combined
            return ToolExecutionOutput(success: statusOK, content: resultText)
        }
    }

    private func verifyTypedValue(expected: String, appName: String?, pressEnter: Bool) async -> String {
        guard AXIsProcessTrusted() else {
            return "[AX verify: unverifiable — Accessibility permission not granted]"
        }
        let readback: String? = await MainActor.run { () -> String? in
            let targetApp: NSRunningApplication?
            if let appName, !appName.isEmpty {
                targetApp = NSWorkspace.shared.runningApplications.first {
                    ($0.localizedName ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
                        || ($0.bundleIdentifier ?? "").localizedCaseInsensitiveCompare(appName) == .orderedSame
                } ?? NSWorkspace.shared.frontmostApplication
            } else {
                targetApp = NSWorkspace.shared.frontmostApplication
            }
            guard let pid = targetApp?.processIdentifier else { return nil }

            let appElem = AXUIElementCreateApplication(pid)
            var focusedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                  let rawElem = focusedRef,
                  CFGetTypeID(rawElem) == AXUIElementGetTypeID() else {
                return nil
            }
            let focused = unsafeDowncast(rawElem, to: AXUIElement.self)
            var valueRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valueRef) == .success,
                  let strVal = valueRef as? String else {
                return nil
            }
            return strVal
        }

        guard let actual = readback else {
            return "[AX verify: unverifiable — focused element exposed no readable AXValue]"
        }
        let trimmedExpected = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedActual = actual.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedExpected.isEmpty {
            return "[AX verify: read back value=\"\(trimmedActual.prefix(120))\"]"
        }
        if trimmedActual.contains(trimmedExpected) {
            return "[AX verify: OK — typed text is present in focused field (value=\"\(trimmedActual.prefix(120))\")]"
        }
        if pressEnter && trimmedActual.isEmpty {
            return "[AX verify: field is now empty after press_enter (may have submitted/sent — verify screen state before claiming success)]"
        }
        if trimmedActual.isEmpty {
            return "[AX verify: MISMATCH — focused field is empty; typed text did NOT appear to land]"
        }
        return "[AX verify: MISMATCH — focused field value is \"\(trimmedActual.prefix(120))\", expected text \"\(trimmedExpected.prefix(120))\"]"
    }

    // MARK: - Interactive 3D Scene Overlay

    private func executeRender3DScene(_ args: [String: Any]) async -> ToolExecutionOutput {
        let action = ((args["action"] as? String) ?? "render")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch action {
        case "clear", "close", "dismiss", "hide":
            let res = await sendOverlay(.threeD(.clear))
            return ToolExecutionOutput(success: res.success, content: res.message)

        case "update_camera", "camera", "focus", "rotate":
            let camDict = (args["camera"] as? [String: Any]) ?? args
            let camSpec = parseThreeDCamera(camDict) ?? ThreeDCameraSpec(preset: "isometric")
            let res = await sendOverlay(.threeD(.updateCamera(camSpec)))
            return ToolExecutionOutput(success: res.success, content: res.message)

        default:
            let title = ((args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "3D Scene"
            let background = ((args["background"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "#14161A"
            let showGrid = (args["show_grid"] as? Bool) ?? true
            let rawObjects = (args["objects"] as? [[String: Any]]) ?? []

            var objects: [ThreeDObjectSpec] = []
            for (index, item) in rawObjects.enumerated() {
                let rawShape = (item["shape"] as? String) ?? (item["type"] as? String) ?? "box"
                guard let shape = ThreeDPrimitiveShape(spec: rawShape) else { continue }
                let name = ((item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                    ?? "\(shape.rawValue.capitalized) \(index + 1)"
                let position = parseThreeDVector(item["position"], defaultValue: .zero)
                let rotation = parseThreeDVector(item["rotation"] ?? item["rotation_deg"], defaultValue: .zero)
                let scale: ThreeDVector
                if let uniformScale = doubleVal(item["scale"]) {
                    let s = Float(uniformScale)
                    scale = ThreeDVector(x: s, y: s, z: s)
                } else {
                    scale = parseThreeDVector(item["scale"], defaultValue: .one)
                }
                let colorHex = (item["color"] as? String) ?? (item["color_hex"] as? String) ?? "#5AC8FA"
                let opacity = doubleVal(item["opacity"]) ?? 1.0
                let metalness = doubleVal(item["metalness"]) ?? 0.25
                let roughness = doubleVal(item["roughness"]) ?? 0.35
                let text = (item["text"] as? String) ?? (item["label"] as? String)
                let dims = ThreeDDimensions(
                    width: doubleVal(item["width"]),
                    height: doubleVal(item["height"]),
                    length: doubleVal(item["length"] ?? item["depth"]),
                    radius: doubleVal(item["radius"]),
                    ringRadius: doubleVal(item["ring_radius"]),
                    pipeRadius: doubleVal(item["pipe_radius"]),
                    chamferRadius: doubleVal(item["chamfer_radius"]),
                    fontSize: doubleVal(item["font_size"])
                )
                let animation = parseThreeDAnimation(item["animation"])

                objects.append(
                    ThreeDObjectSpec(
                        name: name,
                        shape: shape,
                        position: position,
                        rotationDeg: rotation,
                        scale: scale,
                        colorHex: colorHex,
                        opacity: opacity,
                        metalness: metalness,
                        roughness: roughness,
                        text: text,
                        dimensions: dims,
                        animation: animation
                    )
                )
            }

            guard !objects.isEmpty else {
                return ToolExecutionOutput(
                    success: false,
                    content: "render_3d_scene requires at least one valid object in `objects` (or action=\"clear\"/\"update_camera\")."
                )
            }

            let camera = (args["camera"] as? [String: Any]).flatMap { parseThreeDCamera($0) }
                ?? (args["camera_preset"] as? String).map { ThreeDCameraSpec(preset: $0) }
            let spec = ThreeDSceneSpec(
                title: title,
                backgroundHex: background,
                showGrid: showGrid,
                objects: objects,
                camera: camera
            )
            let res = await sendOverlay(.threeD(.showScene(spec)))
            return ToolExecutionOutput(success: res.success, content: res.message)
        }
    }

    private func parseThreeDVector(_ raw: Any?, defaultValue: ThreeDVector) -> ThreeDVector {
        if let arr = raw as? [Any], arr.count >= 3,
           let x = doubleVal(arr[0]), let y = doubleVal(arr[1]), let z = doubleVal(arr[2]) {
            return ThreeDVector(x: Float(x), y: Float(y), z: Float(z))
        }
        if let dict = raw as? [String: Any] {
            let x = Float(doubleVal(dict["x"]) ?? CGFloat(defaultValue.x))
            let y = Float(doubleVal(dict["y"]) ?? CGFloat(defaultValue.y))
            let z = Float(doubleVal(dict["z"]) ?? CGFloat(defaultValue.z))
            return ThreeDVector(x: x, y: y, z: z)
        }
        return defaultValue
    }

    private func parseThreeDAnimation(_ raw: Any?) -> ThreeDAnimation? {
        if let kindStr = raw as? String {
            guard let kind = ThreeDAnimationKind(rawValue: kindStr.lowercased()) else { return nil }
            return ThreeDAnimation(kind: kind, speed: 1.0)
        }
        if let dict = raw as? [String: Any],
           let kindStr = (dict["kind"] as? String) ?? (dict["type"] as? String),
           let kind = ThreeDAnimationKind(rawValue: kindStr.lowercased()) {
            let speed = Double(doubleVal(dict["speed"]) ?? 1.0)
            return ThreeDAnimation(kind: kind, speed: speed)
        }
        return nil
    }

    private func parseThreeDCamera(_ dict: [String: Any]) -> ThreeDCameraSpec? {
        let preset = (dict["preset"] as? String) ?? (dict["camera_preset"] as? String)
        let pos = dict["position"].map { parseThreeDVector($0, defaultValue: ThreeDVector(x: 5, y: 4, z: 6)) }
        let look = (dict["look_at"] ?? dict["lookAt"]).map { parseThreeDVector($0, defaultValue: .zero) }
        let fov = doubleVal(dict["fov"] ?? dict["field_of_view"])
        if preset == nil && pos == nil && look == nil && fov == nil {
            return nil
        }
        return ThreeDCameraSpec(position: pos, lookAt: look, preset: preset, fieldOfView: fov)
    }

    private func doubleVal(_ raw: Any?) -> CGFloat? {
        if let d = raw as? Double { return CGFloat(d) }
        if let i = raw as? Int { return CGFloat(i) }
        if let n = raw as? NSNumber { return CGFloat(n.doubleValue) }
        return nil
    }
}
