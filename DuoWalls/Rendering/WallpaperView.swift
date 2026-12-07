import CoreMotion
import MetalKit
import SwiftUI

enum WallpaperKind: String, CaseIterable, Identifiable {
    case drift, arabesque
    var id: String { rawValue }
    var title: String { self == .drift ? "Drift" : "Arabesque" }
}

struct WallpaperConfig: Equatable {
    var kind: WallpaperKind = .drift
    var paletteIndex = 0
    /// -1 = auto-cycle presets.
    var presetIndex = -1
    var parallax = true

    func makeRenderer() -> WallpaperRenderer {
        switch kind {
        case .drift:
            let r = DriftRenderer()
            r.paletteIndex = paletteIndex
            return r
        case .arabesque:
            let r = ArabesqueRenderer()
            r.presetIndex = presetIndex < 0 ? nil : presetIndex
            return r
        }
    }
}

/// Gravity-based tilt, re-centred slowly so whatever angle you hold the phone at becomes "rest".
final class MotionManager {
    static let shared = MotionManager()
    private let manager = CMMotionManager()
    private var reference: SIMD2<Float>?
    private var tilt = SIMD2<Float>.zero

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60
        manager.startDeviceMotionUpdates()
    }

    func sample(time: Float) -> SIMD2<Float> {
        guard let g = manager.deviceMotion?.gravity else {
            #if targetEnvironment(simulator)
            // The simulator has no gyro: sway gently so the parallax is visible.
            return SIMD2(sin(time * 0.35) * 0.22, sin(time * 0.27 + 1) * 0.18)
            #else
            return .zero
            #endif
        }
        let cur = SIMD2<Float>(Float(g.x), Float(-g.y))
        var ref = reference ?? cur
        ref += (cur - ref) * 0.003
        reference = ref
        let target = simd_clamp(cur - ref, SIMD2(repeating: -0.6), SIMD2(repeating: 0.6))
        tilt += (target - tilt) * 0.2
        return tilt
    }
}

final class WallpaperCoordinator: NSObject, MTKViewDelegate {
    var config = WallpaperConfig() {
        didSet { apply() }
    }
    private let drift = DriftRenderer()
    private let arabesque = ArabesqueRenderer()
    private var lastTimestamp: CFTimeInterval?
    private var time: Float = 0

    private struct TouchState {
        var position: SIMD2<Float>
        var velocity: SIMD2<Float>
        var timestamp: TimeInterval
    }
    private var touches: [ObjectIdentifier: TouchState] = [:]

    override init() {
        super.init()
        MotionManager.shared.start()
        apply()
    }

    private func apply() {
        drift.paletteIndex = config.paletteIndex
        arabesque.presetIndex = config.presetIndex < 0 ? nil : config.presetIndex
    }

    // MARK: Touches

    func handle(_ set: Set<UITouch>, in view: UIView, ended: Bool) {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        for t in set {
            let key = ObjectIdentifier(t)
            if ended { touches[key] = nil; continue }
            let loc = t.location(in: view)
            let p = SIMD2(Float(loc.x / size.width), Float(loc.y / size.height))
            if var s = touches[key] {
                let dt = max(Float(t.timestamp - s.timestamp), 1.0 / 240)
                let v = (p - s.position) / dt
                s.velocity = s.velocity * 0.3 + v * 0.7
                s.position = p
                s.timestamp = t.timestamp
                touches[key] = s
            } else {
                touches[key] = TouchState(position: p, velocity: .zero, timestamp: t.timestamp)
            }
        }
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = Float(lastTimestamp.map { now - $0 } ?? (1.0 / 60))
        lastTimestamp = now
        time += dt

        let size = view.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        let renderer: WallpaperRenderer = config.kind == .drift ? drift : arabesque
        renderer.resize(aspect: Float(size.width / size.height))

        let samples = touches.values.map { TouchSample(position: $0.position, velocity: $0.velocity) }
        for k in touches.keys { touches[k]?.velocity *= 0.5 }   // stationary finger stops pushing
        let input = FrameInput(time: time, dt: dt,
                               tilt: MotionManager.shared.sample(time: time),
                               touches: samples, parallax: config.parallax)

        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cb = MetalContext.shared.queue.makeCommandBuffer() else { return }
        renderer.step(input: input, commandBuffer: cb)
        renderer.display(input: input, pass: pass, commandBuffer: cb)
        cb.present(drawable)
        cb.commit()
    }
}

final class WallpaperMTKView: MTKView {
    weak var coordinator: WallpaperCoordinator?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        coordinator?.handle(touches, in: self, ended: false)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        coordinator?.handle(touches, in: self, ended: false)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        coordinator?.handle(touches, in: self, ended: true)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        coordinator?.handle(touches, in: self, ended: true)
    }
}

struct WallpaperView: UIViewRepresentable {
    var config: WallpaperConfig

    func makeCoordinator() -> WallpaperCoordinator { WallpaperCoordinator() }

    func makeUIView(context: Context) -> WallpaperMTKView {
        let v = WallpaperMTKView(frame: .zero, device: MetalContext.shared.device)
        v.colorPixelFormat = MetalContext.pixelFormat
        v.framebufferOnly = true
        v.preferredFramesPerSecond = 60
        v.isMultipleTouchEnabled = true
        v.delegate = context.coordinator
        v.coordinator = context.coordinator
        context.coordinator.config = config
        return v
    }

    func updateUIView(_ uiView: WallpaperMTKView, context: Context) {
        if context.coordinator.config != config { context.coordinator.config = config }
    }
}
