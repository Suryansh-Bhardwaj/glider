import AppKit
import Foundation

/// Supported native SceneKit primitive shapes for Glider's interactive 3D overlay.
public enum ThreeDPrimitiveShape: String, Equatable, Sendable {
    case box
    case sphere
    case cylinder
    case cone
    case torus
    case plane
    case capsule
    case pyramid
    case text

    public init?(spec: String) {
        switch spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "box", "cube", "rect": self = .box
        case "sphere", "ball", "orb": self = .sphere
        case "cylinder", "tube", "rod": self = .cylinder
        case "cone": self = .cone
        case "torus", "ring", "donut": self = .torus
        case "plane", "floor", "ground": self = .plane
        case "capsule", "pill": self = .capsule
        case "pyramid": self = .pyramid
        case "text", "label": self = .text
        default: return nil
        }
    }
}

/// Simple 3D vector for positions, Euler rotations (degrees), and scales.
public struct ThreeDVector: Equatable, Sendable {
    public var x: Float
    public var y: Float
    public var z: Float

    public init(x: Float = 0, y: Float = 0, z: Float = 0) {
        self.x = x
        self.y = y
        self.z = z
    }

    public static let zero = ThreeDVector(x: 0, y: 0, z: 0)
    public static let one = ThreeDVector(x: 1, y: 1, z: 1)
}

/// Optional lightweight continuous animation applied via SCNAction.
public enum ThreeDAnimationKind: String, Equatable, Sendable {
    case rotateY = "rotate_y"
    case rotateX = "rotate_x"
    case bob
    case pulse
}

/// Animation config for a 3D object.
public struct ThreeDAnimation: Equatable, Sendable {
    public let kind: ThreeDAnimationKind
    public let speed: Double

    public init(kind: ThreeDAnimationKind, speed: Double = 1.0) {
        self.kind = kind
        self.speed = max(0.1, min(8.0, speed))
    }
}

/// Optional geometry dimensions for primitives (defaults are chosen cleanly per shape).
public struct ThreeDDimensions: Equatable, Sendable {
    public var width: CGFloat?
    public var height: CGFloat?
    public var length: CGFloat?
    public var radius: CGFloat?
    public var ringRadius: CGFloat?
    public var pipeRadius: CGFloat?
    public var chamferRadius: CGFloat?
    public var fontSize: CGFloat?

    public init(
        width: CGFloat? = nil,
        height: CGFloat? = nil,
        length: CGFloat? = nil,
        radius: CGFloat? = nil,
        ringRadius: CGFloat? = nil,
        pipeRadius: CGFloat? = nil,
        chamferRadius: CGFloat? = nil,
        fontSize: CGFloat? = nil
    ) {
        self.width = width
        self.height = height
        self.length = length
        self.radius = radius
        self.ringRadius = ringRadius
        self.pipeRadius = pipeRadius
        self.chamferRadius = chamferRadius
        self.fontSize = fontSize
    }
}

/// Single object or label node in a Glider 3D scene.
public struct ThreeDObjectSpec: Equatable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var shape: ThreeDPrimitiveShape
    public var position: ThreeDVector
    public var rotationDeg: ThreeDVector
    public var scale: ThreeDVector
    public var colorHex: String
    public var opacity: CGFloat
    public var metalness: CGFloat
    public var roughness: CGFloat
    public var text: String?
    public var dimensions: ThreeDDimensions
    public var animation: ThreeDAnimation?

    public init(
        id: String = UUID().uuidString,
        name: String,
        shape: ThreeDPrimitiveShape,
        position: ThreeDVector = .zero,
        rotationDeg: ThreeDVector = .zero,
        scale: ThreeDVector = .one,
        colorHex: String = "#5AC8FA",
        opacity: CGFloat = 1.0,
        metalness: CGFloat = 0.25,
        roughness: CGFloat = 0.35,
        text: String? = nil,
        dimensions: ThreeDDimensions = ThreeDDimensions(),
        animation: ThreeDAnimation? = nil
    ) {
        self.id = id
        self.name = name
        self.shape = shape
        self.position = position
        self.rotationDeg = rotationDeg
        self.scale = scale
        self.colorHex = colorHex
        self.opacity = max(0.05, min(1.0, opacity))
        self.metalness = max(0.0, min(1.0, metalness))
        self.roughness = max(0.0, min(1.0, roughness))
        self.text = text
        self.dimensions = dimensions
        self.animation = animation
    }
}

/// Optional camera preset or explicit position/lookAt target.
public struct ThreeDCameraSpec: Equatable, Sendable {
    public var position: ThreeDVector?
    public var lookAt: ThreeDVector?
    public var preset: String?
    public var fieldOfView: CGFloat?

    public init(
        position: ThreeDVector? = nil,
        lookAt: ThreeDVector? = nil,
        preset: String? = nil,
        fieldOfView: CGFloat? = nil
    ) {
        self.position = position
        self.lookAt = lookAt
        self.preset = preset
        self.fieldOfView = fieldOfView
    }
}

/// Complete scene specification passed to `ThreeDOverlayWindow`.
/// Complex subjects (engines, solar systems, vehicles, exploded mechanical assemblies) should compose
/// 15–40+ primitives with distinct PBR materials, axis-separated exploded sub-assemblies when requested,
/// and offset billboard `.text` labels for major components.
public struct ThreeDSceneSpec: Equatable, Sendable {
    public var title: String
    public var backgroundHex: String
    public var showGrid: Bool
    public var objects: [ThreeDObjectSpec]
    public var camera: ThreeDCameraSpec?

    public init(
        title: String = "3D Scene",
        backgroundHex: String = "#14161A",
        showGrid: Bool = true,
        objects: [ThreeDObjectSpec],
        camera: ThreeDCameraSpec? = nil
    ) {
        self.title = title
        self.backgroundHex = backgroundHex
        self.showGrid = showGrid
        self.objects = objects
        self.camera = camera
    }
}

/// Commands routed from `LocalToolExecutor` to `ThreeDOverlayWindow`.
public enum ThreeDCommand: Sendable {
    case showScene(ThreeDSceneSpec)
    case updateCamera(ThreeDCameraSpec)
    case clear
}
