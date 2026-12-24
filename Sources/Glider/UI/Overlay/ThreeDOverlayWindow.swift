import AppKit
import SceneKit
import SwiftUI

/// Custom SceneKit view that detects when the user manually orbits, zooms, or pans the camera
/// so subsequent agent scene updates don't fight the user's chosen viewpoint, and routes scroll
/// wheel + trackpad pinch gestures to explicit camera dollying instead of vertical panning.
final class InteractiveSCNView: SCNView {
    var onUserCameraInteraction: (() -> Void)?
    var onZoomDelta: ((CGFloat) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onUserCameraInteraction?()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onUserCameraInteraction?()
        super.rightMouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        onUserCameraInteraction?()
        super.otherMouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        onUserCameraInteraction?()
        let raw = event.scrollingDeltaY
        guard abs(raw) > 0.0001 else { return }
        let normalized = event.isDirectionInvertedFromDevice ? -raw : raw
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.012 : 0.10
        onZoomDelta?(normalized * scale)
    }

    override func magnify(with event: NSEvent) {
        onUserCameraInteraction?()
        let mag = event.magnification
        guard abs(mag) > 0.0001 else { return }
        onZoomDelta?(mag * 1.6)
    }
}

/// Native floating macOS interactive 3D overlay panel powered by SceneKit (zero external deps,
/// GPU-accelerated on Apple Silicon). Supports both user orbit/zoom/pan and agent camera presets.
@MainActor
final class ThreeDOverlayWindow {
    private var panel: NSPanel?
    private var scnView: InteractiveSCNView?
    private var scene: SCNScene
    private var contentRoot: SCNNode
    private var gridNode: SCNNode?
    private var cameraNode: SCNNode
    private var defaultCameraPosition = SCNVector3(5.2, 4.0, 6.2)
    private var defaultCameraLookAt = SCNVector3(0, 0.4, 0)
    private var defaultCameraFOV: CGFloat = 45
    private var userTookCameraControl = false

    private var titleLabel: NSTextField?
    private var subtitleLabel: NSTextField?

    init() {
        let scene = SCNScene()
        scene.background.contents = NSColor(hex: "#14161A") ?? NSColor.windowBackgroundColor
        self.scene = scene

        let contentRoot = SCNNode()
        contentRoot.name = "glider_3d_content"
        scene.rootNode.addChildNode(contentRoot)
        self.contentRoot = contentRoot

        let camera = SCNCamera()
        camera.fieldOfView = 45
        camera.zNear = 0.05
        camera.zFar = 200
        let cameraNode = SCNNode()
        cameraNode.name = "glider_3d_camera"
        cameraNode.camera = camera
        cameraNode.position = defaultCameraPosition
        cameraNode.look(at: defaultCameraLookAt)
        scene.rootNode.addChildNode(cameraNode)
        self.cameraNode = cameraNode

        setupLighting(in: scene)
    }

    @discardableResult
    func handle(_ command: ThreeDCommand) -> OverlayCommandResult {
        switch command {
        case let .showScene(spec):
            renderScene(spec)
            return .ok("Rendered 3D scene \"\(spec.title)\" with \(spec.objects.count) object(s).")

        case let .updateCamera(cameraSpec):
            guard panel?.isVisible == true else {
                return .failure("No active 3D scene is open.")
            }
            applyCamera(cameraSpec, animated: true)
            userTookCameraControl = false
            return .ok("Updated 3D camera.")

        case .clear:
            closeWindow()
            return .ok("Closed 3D overlay.")
        }
    }

    func closeWindow() {
        contentRoot.childNodes.forEach { $0.removeFromParentNode() }
        panel?.orderOut(nil)
        userTookCameraControl = false
    }

    // MARK: - Scene Construction

    private func renderScene(_ spec: ThreeDSceneSpec) {
        ensurePanel()
        scene.background.contents = NSColor(hex: spec.backgroundHex) ?? NSColor(hex: "#14161A")!

        contentRoot.childNodes.forEach { $0.removeFromParentNode() }
        gridNode?.removeFromParentNode()
        gridNode = nil

        if spec.showGrid {
            let grid = buildGroundGrid(extent: 6, step: 1.0)
            scene.rootNode.addChildNode(grid)
            self.gridNode = grid
        }

        for obj in spec.objects {
            let node = buildNode(for: obj)
            contentRoot.addChildNode(node)
        }

        titleLabel?.stringValue = spec.title
        subtitleLabel?.stringValue = "\(spec.objects.count) object\(spec.objects.count == 1 ? "" : "s") · Drag to orbit · Scroll or pinch to zoom"

        if let explicitCamera = spec.camera {
            applyCamera(explicitCamera, animated: panel?.isVisible == true)
            userTookCameraControl = false
        } else if !userTookCameraControl {
            frameContentAutomatically(animated: panel?.isVisible == true)
        }

        if let panel, !panel.isVisible {
            panel.orderFront(nil)
        }
    }

    private func buildNode(for obj: ThreeDObjectSpec) -> SCNNode {
        let dims = obj.dimensions
        let geometry: SCNGeometry

        switch obj.shape {
        case .box:
            let w = dims.width ?? 1.2
            let h = dims.height ?? 1.2
            let l = dims.length ?? 1.2
            let box = SCNBox(width: w, height: h, length: l, chamferRadius: dims.chamferRadius ?? 0.06)
            geometry = box
        case .sphere:
            geometry = SCNSphere(radius: dims.radius ?? 0.75)
        case .cylinder:
            geometry = SCNCylinder(radius: dims.radius ?? 0.5, height: dims.height ?? 1.6)
        case .cone:
            geometry = SCNCone(topRadius: 0.0, bottomRadius: dims.radius ?? 0.65, height: dims.height ?? 1.5)
        case .torus:
            geometry = SCNTorus(ringRadius: dims.ringRadius ?? 0.85, pipeRadius: dims.pipeRadius ?? 0.22)
        case .plane:
            let plane = SCNPlane(width: dims.width ?? 2.4, height: dims.height ?? 2.4)
            plane.firstMaterial?.isDoubleSided = true
            geometry = plane
        case .capsule:
            geometry = SCNCapsule(capRadius: dims.radius ?? 0.4, height: dims.height ?? 1.6)
        case .pyramid:
            geometry = SCNPyramid(width: dims.width ?? 1.2, height: dims.height ?? 1.4, length: dims.length ?? 1.2)
        case .text:
            let textStr = (obj.text?.isEmpty == false ? obj.text! : obj.name)
            let scnText = SCNText(string: textStr, extrusionDepth: 0.06)
            scnText.font = NSFont.systemFont(ofSize: dims.fontSize ?? 0.45, weight: .semibold)
            scnText.flatness = 0.15
            geometry = scnText
        }

        let material = SCNMaterial()
        material.lightingModel = (obj.shape == .text) ? .constant : .physicallyBased
        material.diffuse.contents = NSColor(hex: obj.colorHex) ?? NSColor.systemCyan
        material.metalness.contents = obj.metalness
        material.roughness.contents = obj.roughness
        material.transparency = obj.opacity
        if obj.shape == .plane {
            material.isDoubleSided = true
        }
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        node.name = obj.name
        node.position = SCNVector3(obj.position.x, obj.position.y, obj.position.z)
        node.eulerAngles = SCNVector3(
            CGFloat(obj.rotationDeg.x) * .pi / 180.0,
            CGFloat(obj.rotationDeg.y) * .pi / 180.0,
            CGFloat(obj.rotationDeg.z) * .pi / 180.0
        )
        node.scale = SCNVector3(obj.scale.x, obj.scale.y, obj.scale.z)

        // Center 3D text pivot & keep labels readable toward camera
        if obj.shape == .text {
            let (minB, maxB) = node.boundingBox
            let dx = (minB.x + maxB.x) * 0.5
            let dy = (minB.y + maxB.y) * 0.5
            let dz = (minB.z + maxB.z) * 0.5
            node.pivot = SCNMatrix4MakeTranslation(dx, dy, dz)
            let billboard = SCNBillboardConstraint()
            billboard.freeAxes = .Y
            node.constraints = [billboard]
        }

        if let anim = obj.animation {
            let duration = max(0.4, 6.0 / anim.speed)
            switch anim.kind {
            case .rotateY:
                node.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: duration)))
            case .rotateX:
                node.runAction(.repeatForever(.rotateBy(x: .pi * 2, y: 0, z: 0, duration: duration)))
            case .bob:
                let up = SCNAction.moveBy(x: 0, y: 0.22, z: 0, duration: duration * 0.25)
                up.timingMode = .easeInEaseOut
                let down = SCNAction.moveBy(x: 0, y: -0.22, z: 0, duration: duration * 0.25)
                down.timingMode = .easeInEaseOut
                node.runAction(.repeatForever(.sequence([up, down])))
            case .pulse:
                let up = SCNAction.scale(by: 1.08, duration: duration * 0.25)
                up.timingMode = .easeInEaseOut
                let down = SCNAction.scale(by: 1.0 / 1.08, duration: duration * 0.25)
                down.timingMode = .easeInEaseOut
                node.runAction(.repeatForever(.sequence([up, down])))
            }
        }

        return node
    }

    private func setupLighting(in scene: SCNScene) {
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 380
        ambient.light?.color = NSColor(white: 0.92, alpha: 1)
        scene.rootNode.addChildNode(ambient)

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 1050
        keyLight.light?.color = NSColor.white
        keyLight.position = SCNVector3(6, 10, 8)
        keyLight.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(keyLight)

        let rimLight = SCNNode()
        rimLight.light = SCNLight()
        rimLight.light?.type = .omni
        rimLight.light?.intensity = 520
        rimLight.light?.color = NSColor(red: 0.65, green: 0.85, blue: 1.0, alpha: 1)
        rimLight.position = SCNVector3(-7, 4, -6)
        scene.rootNode.addChildNode(rimLight)
    }

    private func buildGroundGrid(extent: Int, step: CGFloat) -> SCNNode {
        let grid = SCNNode()
        grid.name = "glider_3d_grid"
        let lineColor = NSColor(white: 1.0, alpha: 0.14)
        let axisXColor = NSColor.systemRed.withAlphaComponent(0.45)
        let axisZColor = NSColor.systemBlue.withAlphaComponent(0.45)
        let total = CGFloat(extent) * step * 2

        for i in -extent...extent {
            let coord = CGFloat(i) * step
            let thickness: CGFloat = (i == 0) ? 0.018 : 0.008

            let lineX = SCNBox(width: total, height: 0.003, length: thickness, chamferRadius: 0)
            lineX.firstMaterial?.lightingModel = .constant
            lineX.firstMaterial?.diffuse.contents = (i == 0) ? axisXColor : lineColor
            let nodeX = SCNNode(geometry: lineX)
            nodeX.position = SCNVector3(0, -0.002, coord)
            grid.addChildNode(nodeX)

            let lineZ = SCNBox(width: thickness, height: 0.003, length: total, chamferRadius: 0)
            lineZ.firstMaterial?.lightingModel = .constant
            lineZ.firstMaterial?.diffuse.contents = (i == 0) ? axisZColor : lineColor
            let nodeZ = SCNNode(geometry: lineZ)
            nodeZ.position = SCNVector3(coord, -0.002, 0)
            grid.addChildNode(nodeZ)
        }
        return grid
    }

    // MARK: - Camera Framing & User Override

    private func frameContentAutomatically(animated: Bool) {
        let (minB, maxB) = contentRoot.boundingBox
        let center = SCNVector3(
            (minB.x + maxB.x) * 0.5,
            (minB.y + maxB.y) * 0.5,
            (minB.z + maxB.z) * 0.5
        )
        let sizeX = maxB.x - minB.x
        let sizeY = maxB.y - minB.y
        let sizeZ = maxB.z - minB.z
        let radius = max(1.5, sqrt(sizeX * sizeX + sizeY * sizeY + sizeZ * sizeZ) * 0.5)
        let dist = radius * 2.55

        defaultCameraLookAt = center
        defaultCameraPosition = SCNVector3(
            center.x + dist * 0.72,
            center.y + dist * 0.52,
            center.z + dist * 0.85
        )
        defaultCameraFOV = 45
        moveCamera(position: defaultCameraPosition, lookAt: defaultCameraLookAt, fov: defaultCameraFOV, animated: animated)
    }

    private func applyCamera(_ spec: ThreeDCameraSpec, animated: Bool) {
        let targetLookAt: SCNVector3
        if let look = spec.lookAt {
            targetLookAt = SCNVector3(look.x, look.y, look.z)
        } else {
            targetLookAt = defaultCameraLookAt
        }

        let targetPos: SCNVector3
        if let pos = spec.position {
            targetPos = SCNVector3(pos.x, pos.y, pos.z)
        } else if let preset = spec.preset?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
            let (minB, maxB) = contentRoot.boundingBox
            let sizeX = maxB.x - minB.x
            let sizeY = maxB.y - minB.y
            let sizeZ = maxB.z - minB.z
            let d = max(3.6, sqrt(sizeX * sizeX + sizeY * sizeY + sizeZ * sizeZ) * 1.4)
            switch preset {
            case "front":
                targetPos = SCNVector3(targetLookAt.x, targetLookAt.y + d * 0.15, targetLookAt.z + d)
            case "back":
                targetPos = SCNVector3(targetLookAt.x, targetLookAt.y + d * 0.15, targetLookAt.z - d)
            case "top":
                targetPos = SCNVector3(targetLookAt.x, targetLookAt.y + d * 1.25, targetLookAt.z + 0.01)
            case "side", "right":
                targetPos = SCNVector3(targetLookAt.x + d, targetLookAt.y + d * 0.2, targetLookAt.z)
            case "left":
                targetPos = SCNVector3(targetLookAt.x - d, targetLookAt.y + d * 0.2, targetLookAt.z)
            case "close", "closeup":
                targetPos = SCNVector3(targetLookAt.x + d * 0.45, targetLookAt.y + d * 0.3, targetLookAt.z + d * 0.55)
            default: // "isometric" / "reset"
                targetPos = SCNVector3(targetLookAt.x + d * 0.72, targetLookAt.y + d * 0.52, targetLookAt.z + d * 0.85)
            }
        } else {
            targetPos = defaultCameraPosition
        }

        let fov = spec.fieldOfView ?? defaultCameraFOV
        defaultCameraPosition = targetPos
        defaultCameraLookAt = targetLookAt
        defaultCameraFOV = fov
        moveCamera(position: targetPos, lookAt: targetLookAt, fov: fov, animated: animated)
    }

    private func moveCamera(position: SCNVector3, lookAt: SCNVector3, fov: CGFloat, animated: Bool) {
        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.42 : 0.0
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        cameraNode.camera?.fieldOfView = fov
        cameraNode.position = position
        cameraNode.look(at: lookAt)
        scnView?.pointOfView = cameraNode
        scnView?.defaultCameraController.target = lookAt
        SCNTransaction.commit()
    }

    private func dollyCamera(zoomDelta: CGFloat) {
        guard let view = scnView, abs(zoomDelta) > 0.0001 else { return }
        let activeCam = view.pointOfView ?? cameraNode
        let target = view.defaultCameraController.target

        var dx = activeCam.position.x - target.x
        var dy = activeCam.position.y - target.y
        var dz = activeCam.position.z - target.z
        var currentDistance = sqrt(dx * dx + dy * dy + dz * dz)

        if currentDistance < 0.0001 {
            let forward = activeCam.worldFront
            dx = -forward.x
            dy = -forward.y
            dz = -forward.z
            currentDistance = max(0.0001, sqrt(dx * dx + dy * dy + dz * dz))
        }

        let clampedDelta = max(-0.45, min(0.45, zoomDelta))
        let factor = exp(-clampedDelta)
        let newDistance = max(0.75, min(95.0, currentDistance * factor))
        let ratio = newDistance / currentDistance

        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.0
        activeCam.position = SCNVector3(
            target.x + dx * ratio,
            target.y + dy * ratio,
            target.z + dz * ratio
        )
        SCNTransaction.commit()
    }

    @objc private func handleResetCamera() {
        userTookCameraControl = false
        moveCamera(position: defaultCameraPosition, lookAt: defaultCameraLookAt, fov: defaultCameraFOV, animated: true)
    }

    @objc private func handleClosePanel() {
        closeWindow()
    }

    // MARK: - Window Hosting

    private func ensurePanel() {
        if panel != nil { return }

        let initialRect = NSRect(x: 0, y: 0, width: 540, height: 420)
        let panel = NSPanel(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "Glider 3D"
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 360, height: 280)
        panel.center()

        let root = NSView(frame: initialRect)
        root.autoresizingMask = [.width, .height]

        let headerHeight: CGFloat = 44
        let header = NSVisualEffectView(frame: NSRect(x: 0, y: initialRect.height - headerHeight, width: initialRect.width, height: headerHeight))
        header.material = .hudWindow
        header.blendingMode = .withinWindow
        header.state = .active
        header.autoresizingMask = [.width, .minYMargin]

        let titleLbl = NSTextField(labelWithString: "3D Scene")
        titleLbl.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLbl.frame = NSRect(x: 14, y: 20, width: 300, height: 18)
        titleLbl.autoresizingMask = [.width]

        let subLbl = NSTextField(labelWithString: "Drag to orbit · Scroll or pinch to zoom")
        subLbl.font = .systemFont(ofSize: 10.5)
        subLbl.textColor = .secondaryLabelColor
        subLbl.frame = NSRect(x: 14, y: 5, width: 300, height: 14)
        subLbl.autoresizingMask = [.width]

        let resetBtn = NSButton(title: "Reset Camera", target: self, action: #selector(handleResetCamera))
        resetBtn.bezelStyle = .rounded
        resetBtn.controlSize = .small
        resetBtn.frame = NSRect(x: initialRect.width - 178, y: 10, width: 98, height: 24)
        resetBtn.autoresizingMask = [.minXMargin]

        let closeBtn = NSButton(title: "Close", target: self, action: #selector(handleClosePanel))
        closeBtn.bezelStyle = .rounded
        closeBtn.controlSize = .small
        closeBtn.frame = NSRect(x: initialRect.width - 74, y: 10, width: 60, height: 24)
        closeBtn.autoresizingMask = [.minXMargin]

        header.addSubview(titleLbl)
        header.addSubview(subLbl)
        header.addSubview(resetBtn)
        header.addSubview(closeBtn)

        let view = InteractiveSCNView(frame: NSRect(x: 0, y: 0, width: initialRect.width, height: initialRect.height - headerHeight))
        view.autoresizingMask = [.width, .height]
        view.scene = scene
        view.pointOfView = cameraNode
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = NSColor(hex: "#14161A") ?? .black
        view.onUserCameraInteraction = { [weak self] in
            self?.userTookCameraControl = true
        }
        view.onZoomDelta = { [weak self] delta in
            self?.dollyCamera(zoomDelta: delta)
        }

        root.addSubview(view)
        root.addSubview(header)
        panel.contentView = root

        self.titleLabel = titleLbl
        self.subtitleLabel = subLbl
        self.scnView = view
        self.panel = panel
    }
}

private extension NSColor {
    convenience init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "#", with: "")
        switch cleaned {
        case "red": self.init(calibratedRed: 0.95, green: 0.28, blue: 0.28, alpha: 1); return
        case "orange": self.init(calibratedRed: 1.0, green: 0.58, blue: 0.15, alpha: 1); return
        case "yellow": self.init(calibratedRed: 1.0, green: 0.84, blue: 0.2, alpha: 1); return
        case "green", "mint": self.init(calibratedRed: 0.22, green: 0.84, blue: 0.52, alpha: 1); return
        case "cyan", "teal": self.init(calibratedRed: 0.35, green: 0.78, blue: 0.98, alpha: 1); return
        case "blue": self.init(calibratedRed: 0.25, green: 0.52, blue: 1.0, alpha: 1); return
        case "purple", "violet": self.init(calibratedRed: 0.68, green: 0.42, blue: 0.98, alpha: 1); return
        case "pink": self.init(calibratedRed: 1.0, green: 0.42, blue: 0.65, alpha: 1); return
        case "white": self.init(calibratedWhite: 0.96, alpha: 1); return
        case "gray", "grey", "silver": self.init(calibratedWhite: 0.62, alpha: 1); return
        case "black", "dark": self.init(calibratedWhite: 0.12, alpha: 1); return
        default: break
        }

        guard cleaned.count == 6, let rgb = UInt64(cleaned, radix: 16) else { return nil }
        let r = CGFloat((rgb & 0xFF0000) >> 16) / 255.0
        let g = CGFloat((rgb & 0x00FF00) >> 8) / 255.0
        let b = CGFloat(rgb & 0x0000FF) / 255.0
        self.init(calibratedRed: r, green: g, blue: b, alpha: 1.0)
    }
}
