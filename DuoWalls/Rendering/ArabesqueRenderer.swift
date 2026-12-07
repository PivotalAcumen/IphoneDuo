import Metal
import simd

/// Light-up sequences for the disc lattice. Index matches `arabPattern` in Shaders.metal.
struct ArabesquePreset: Identifiable, Hashable {
    let id: Int
    let name: String

    static let all: [ArabesquePreset] = [
        "Wave", "Rows", "Columns", "Rings", "Checker", "Twinkle", "Diagonal",
    ].enumerated().map { ArabesquePreset(id: $0.offset, name: $0.element) }
}

/// Matches `ArabParams` in Shaders.metal.
private struct ArabParams {
    var grid: SIMD2<Float>
    var aspect: Float
    var time: Float
    var camera: SIMD2<Float>
    var spacing: Float
    var focusZ: Float
    var patternA: Float
    var patternB: Float
    var mixAB: Float
    var hueShift: Float
    var impulseCount: UInt32
    var saturation: Float
    var gradientDir: SIMD2<Float>
}

/// A lattice of glowing bokeh discs seen in perspective. Discs light up in sequences and
/// lunge toward the viewer, leaving soft streaks; the color gradient slowly turns and shifts.
final class ArabesqueRenderer: WallpaperRenderer {
    /// nil = cycle through sequences automatically, like the screensaver.
    var presetIndex: Int?

    private var aspect: Float = 1
    private var simTime: Float = 0
    private var hueShift = Float.random(in: 0..<1)
    private var current = 0
    private var previous = 0
    private var blend: Float = 1
    private var holdTimer: Float = 0
    private let holdDuration: Float = 9
    private var impulses = ImpulseTrail(radius: 0.1, decay: 1.6)

    func resize(aspect a: Float) { aspect = a }

    private func advancePattern(dt: Float) {
        let target: Int
        if let i = presetIndex {
            target = min(max(i, 0), ArabesquePreset.all.count - 1)
        } else {
            holdTimer += dt
            if holdTimer > holdDuration {
                holdTimer = 0
                var next = Int.random(in: 0..<ArabesquePreset.all.count)
                if next == current { next = (next + 1) % ArabesquePreset.all.count }
                target = next
            } else {
                target = current
            }
        }
        if target != current {
            previous = current
            current = target
            blend = 0
        }
        blend = min(blend + dt / 1.6, 1)
    }

    func step(input: FrameInput, commandBuffer: MTLCommandBuffer) {
        let dt = min(max(input.dt, 1.0 / 240), 1.0 / 20)
        simTime += dt
        hueShift += dt * 0.012
        advancePattern(dt: dt)
        impulses.update(touches: input.touches, aspect: aspect, dt: dt)
    }

    func display(input: FrameInput, pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) {
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass.clearing(to: .zero)) else { return }

        // Short side gets 9 discs; the long side as many as keep the cells square.
        let shortCount: Float = 9
        let longCount = max((shortCount * max(aspect, 1 / aspect) * 0.98).rounded(), shortCount)
        let cols = aspect >= 1 ? longCount : shortCount
        let rows = aspect >= 1 ? shortCount : longCount
        let zPlane: Float = 3
        let screenSpacing = min(0.68 * aspect / (cols - 1), 0.68 / (rows - 1))

        let t = simTime
        var camera = SIMD2<Float>(sin(t * 0.11) * 0.07, sin(t * 0.083 + 1.2) * 0.05)
        if input.parallax { camera += input.tilt * SIMD2(0.35, 0.3) }
        let angle = t * 0.05
        let imps = impulses.bufferItems
        let s = smoothstepF(blend)
        var params = ArabParams(grid: SIMD2(cols, rows), aspect: aspect, time: t,
                                camera: camera, spacing: screenSpacing * zPlane,
                                focusZ: 2.75 + 0.35 * sin(t * 0.17),
                                patternA: Float(previous), patternB: Float(current), mixAB: s,
                                hueShift: hueShift, impulseCount: UInt32(impulses.items.count),
                                saturation: 0.78, gradientDir: SIMD2(cos(angle), sin(angle)))

        enc.setRenderPipelineState(MetalContext.shared.render(vertex: "arabesqueVertex",
                                                              fragment: "arabesqueFragment",
                                                              blend: .additive))
        enc.setVertexBytes(&params, length: MemoryLayout<ArabParams>.stride, index: 0)
        enc.setVertexBytes(imps, length: MemoryLayout<Impulse>.stride * imps.count, index: 1)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                           instanceCount: Int(cols * rows))
        enc.endEncoding()
    }

    private func smoothstepF(_ x: Float) -> Float { x * x * (3 - 2 * x) }
}
