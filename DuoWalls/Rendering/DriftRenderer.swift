import Metal
import simd

/// Color schemes modeled on the Drift screensaver's options.
struct DriftPalette: Identifiable, Hashable {
    let id: Int
    let name: String
    let background: SIMD3<Float>
    let colors: [SIMD3<Float>]   // exactly 5, cyclic
    let sheen: Float

    static func rgb(_ hex: UInt32) -> SIMD3<Float> {
        SIMD3(Float((hex >> 16) & 0xFF), Float((hex >> 8) & 0xFF), Float(hex & 0xFF)) / 255
    }

    static let all: [DriftPalette] = [
        DriftPalette(id: 0, name: "Space Gray", background: rgb(0x0B0C0F),
                     colors: [0x8A8F99, 0xB7BBC4, 0x5E636E, 0xA2A7B2, 0xD4D7DD].map(rgb), sheen: 0.35),
        DriftPalette(id: 1, name: "Silver", background: rgb(0x121417),
                     colors: [0xD9DCE1, 0xB9BEC6, 0xF1F2F4, 0xA6ACB5, 0xCED2D8].map(rgb), sheen: 0.4),
        DriftPalette(id: 2, name: "Gold", background: rgb(0x0F0B07),
                     colors: [0xE8CFA6, 0xC9A472, 0xF3E2C4, 0xB8915E, 0xDDBE8E].map(rgb), sheen: 0.4),
        DriftPalette(id: 3, name: "Rose Gold", background: rgb(0x120B0B),
                     colors: [0xE9B9AE, 0xD49A90, 0xF4D3CB, 0xC08479, 0xE3A99D].map(rgb), sheen: 0.4),
        DriftPalette(id: 4, name: "Classic Gold", background: rgb(0x0E0A04),
                     colors: [0xD8B25A, 0xB8892F, 0xEED48C, 0x9E7426, 0xC99E45].map(rgb), sheen: 0.45),
        DriftPalette(id: 5, name: "Blue Hues", background: rgb(0x04070F),
                     colors: [0x2F6BFF, 0x37C6FF, 0x7A5CFF, 0x1E9BD7, 0x8FD3FF].map(rgb), sheen: 0.3),
        DriftPalette(id: 6, name: "Green Hues", background: rgb(0x030C07),
                     colors: [0x2FD27A, 0x9BE15D, 0x0FA3A3, 0x5BE3B0, 0x3C9E4C].map(rgb), sheen: 0.3),
        DriftPalette(id: 7, name: "Red Hues", background: rgb(0x0F0305),
                     colors: [0xFF3B4E, 0xFF8A3D, 0xD6246E, 0xFF6F61, 0xB51F2E].map(rgb), sheen: 0.3),
        DriftPalette(id: 8, name: "Spectrum", background: rgb(0x060608),
                     colors: [0xFF4D6D, 0xFFB443, 0x5EE07A, 0x3FA9FF, 0xA35CFF].map(rgb), sheen: 0.3),
    ]
}

/// Matches `RodParams` in Shaders.metal.
private struct RodParams {
    var grid: SIMD2<Float>
    var aspect: Float
    var time: Float
    var parallax: SIMD2<Float>
    var light: SIMD2<Float>
    var spacing: Float
    var sheen: Float
    var impulseCount: UInt32
    var pad: Float = 0
    var c0: SIMD4<Float>
    var c1: SIMD4<Float>
    var c2: SIMD4<Float>
    var c3: SIMD4<Float>
    var c4: SIMD4<Float>
}

/// A dense field of short, lit 3D rods combed by a slowly evolving curl-noise flow.
/// Rods tip toward the viewer in drifting patches, so the swirl reads as a sculpted surface.
final class DriftRenderer: WallpaperRenderer {
    var paletteIndex = 0

    /// Rods along the long side of the screen.
    private let rodsAcrossLongSide: Float = 140
    private var aspect: Float = 1
    private var simTime: Float = 0
    private var impulses = ImpulseTrail(radius: 0.09, decay: 0.9)

    func resize(aspect a: Float) { aspect = a }

    func step(input: FrameInput, commandBuffer: MTLCommandBuffer) {
        let dt = min(max(input.dt, 1.0 / 240), 1.0 / 20)
        simTime += dt
        impulses.update(touches: input.touches, aspect: aspect, dt: dt)
    }

    func display(input: FrameInput, pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) {
        let pal = DriftPalette.all[min(max(paletteIndex, 0), DriftPalette.all.count - 1)]
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass.clearing(to: pal.background))
        else { return }

        let base = DisplayParams.base(input: input, aspect: aspect)
        let spacing = max(aspect, 1) / rodsAcrossLongSide
        let cols = (aspect / spacing).rounded(.up) + 4
        let rows = (1 / spacing).rounded(.up) + 4
        let c = pal.colors.map { SIMD4($0, 1) }
        let imps = impulses.bufferItems
        var params = RodParams(grid: SIMD2(cols, rows), aspect: aspect, time: simTime,
                               parallax: base.parallax, light: base.light,
                               spacing: spacing, sheen: pal.sheen,
                               impulseCount: UInt32(impulses.items.count),
                               c0: c[0], c1: c[1], c2: c[2], c3: c[3], c4: c[4])

        enc.setRenderPipelineState(MetalContext.shared.render(vertex: "driftRodVertex",
                                                              fragment: "driftRodFragment",
                                                              blend: .premultipliedOver))
        enc.setVertexBytes(&params, length: MemoryLayout<RodParams>.stride, index: 0)
        enc.setVertexBytes(imps, length: MemoryLayout<Impulse>.stride * imps.count, index: 1)
        enc.setFragmentBytes(&params, length: MemoryLayout<RodParams>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                           instanceCount: Int(cols * rows))
        enc.endEncoding()
    }
}
