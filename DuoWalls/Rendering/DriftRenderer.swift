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

/// Matches `FluidParams` in Shaders.metal.
private struct FluidParams {
    var velSize: SIMD2<Float>
    var gravity: SIMD2<Float>
    var dt: Float
    var time: Float
    var dissipation: Float
    var vorticity: Float
    var buoyancy: Float
    var ambient: Float
    var aspect: Float
    var splatCount: UInt32
}

/// Matches `Splat` in Shaders.metal.
private struct Splat {
    var pos: SIMD2<Float>
    var force: SIMD2<Float>
    var radius: Float
    var dye: Float
    var hue: Float
    var pad: Float = 0
}

private struct AdvectParams {
    var dt: Float
    var dissipation: Float
    var fade: Float
    var pad: Float = 0
}

/// GPU stable-fluids simulation whose smoke is lit like brushed metal.
final class DriftRenderer: WallpaperRenderer {
    var paletteIndex = 0

    private let ctx = MetalContext.shared
    private var vel: PingPong!
    private var pressure: PingPong!
    private var dye: PingPong!
    private var curl: MTLTexture!
    private var divergence: MTLTexture!
    private var aspect: Float = 0
    private var needsClear = true
    private var simTime: Float = 0

    private struct Emitter {
        var freq: SIMD2<Float>
        var phase: SIMD2<Float>
        var amp: SIMD2<Float>
        var hue: Float
    }

    private let emitters: [Emitter] = [
        Emitter(freq: [0.071, 0.053], phase: [0.0, 1.3], amp: [0.42, 0.40], hue: 0.05),
        Emitter(freq: [0.047, 0.083], phase: [2.1, 0.4], amp: [0.38, 0.42], hue: 0.30),
        Emitter(freq: [0.089, 0.061], phase: [4.0, 2.9], amp: [0.40, 0.36], hue: 0.55),
        Emitter(freq: [0.059, 0.043], phase: [5.2, 4.4], amp: [0.36, 0.41], hue: 0.80),
    ]

    func resize(aspect a: Float) {
        guard abs(a - aspect) > 0.002 else { return }
        aspect = a
        let (vw, vh) = gridSize(aspect: a, longSide: 224)
        let (dw, dh) = gridSize(aspect: a, longSide: 880)
        func pair(_ w: Int, _ h: Int, _ f: MTLPixelFormat) -> PingPong {
            PingPong(read: ctx.makeTexture(width: w, height: h, format: f),
                     write: ctx.makeTexture(width: w, height: h, format: f))
        }
        vel = pair(vw, vh, .rg16Float)
        pressure = pair(vw, vh, .r16Float)
        dye = pair(dw, dh, .rgba16Float)
        curl = ctx.makeTexture(width: vw, height: vh, format: .r16Float)
        divergence = ctx.makeTexture(width: vw, height: vh, format: .r16Float)
        needsClear = true
    }

    private func emitterState(_ e: Emitter, t: Float) -> (SIMD2<Float>, SIMD2<Float>) {
        let p = SIMD2<Float>(0.5 + e.amp.x * sin(e.freq.x * t * 6.283 + e.phase.x) * 0.85
                                 + 0.08 * sin(e.freq.y * t * 14.1 + e.phase.y),
                             0.5 + e.amp.y * sin(e.freq.y * t * 6.283 + e.phase.y) * 0.85
                                 + 0.08 * cos(e.freq.x * t * 11.3 + e.phase.x))
        let dt: Float = 0.05
        let p2 = SIMD2<Float>(0.5 + e.amp.x * sin(e.freq.x * (t + dt) * 6.283 + e.phase.x) * 0.85
                                  + 0.08 * sin(e.freq.y * (t + dt) * 14.1 + e.phase.y),
                              0.5 + e.amp.y * sin(e.freq.y * (t + dt) * 6.283 + e.phase.y) * 0.85
                                  + 0.08 * cos(e.freq.x * (t + dt) * 11.3 + e.phase.x))
        let d = p2 - p
        let len = max(simd_length(d), 1e-5)
        return (p, d / len)
    }

    func step(input: FrameInput, commandBuffer cb: MTLCommandBuffer) {
        guard vel != nil else { return }
        if needsClear {
            ctx.clear([vel.read, vel.write, pressure.read, pressure.write, dye.read, dye.write, curl, divergence],
                      commandBuffer: cb)
            needsClear = false
        }
        let dt = min(max(input.dt, 1.0 / 240), 1.0 / 30)
        simTime += dt
        let velSize = SIMD2<Float>(Float(vel.read.width), Float(vel.read.height))

        var splats: [Splat] = []
        for (i, e) in emitters.enumerated() {
            let (p, dir) = emitterState(e, t: simTime + Float(i) * 7)
            // Push along the path with a slight sideways swirl.
            let swirl = SIMD2<Float>(-dir.y, dir.x) * 0.35 * sin(simTime * 0.21 + Float(i))
            let force = (dir + swirl) * 260 * dt
            let hue = e.hue + 0.06 * sin(simTime * 0.05 + Float(i))
            splats.append(Splat(pos: p, force: force, radius: 0.022, dye: 2.2 * dt, hue: hue))
        }
        for t in input.touches.prefix(8) {
            let force = t.velocity * velSize * 0.9 * min(dt * 60, 1.5)
            let speed = simd_length(t.velocity)
            splats.append(Splat(pos: t.position, force: force, radius: 0.035,
                                dye: min(0.15 + speed * 0.4, 1.2) * dt * 6,
                                hue: fmodf(simTime * 0.02 + t.position.x * 0.5, 1)))
        }

        var params = FluidParams(velSize: velSize,
                                 gravity: input.tilt * 90,
                                 dt: dt, time: simTime,
                                 dissipation: 1, vorticity: 22, buoyancy: 1,
                                 ambient: 7, aspect: aspect,
                                 splatCount: UInt32(splats.count))
        if splats.isEmpty { splats.append(Splat(pos: .zero, force: .zero, radius: 1, dye: 0, hue: 0)) }

        guard let enc = cb.makeComputeCommandEncoder() else { return }
        let vw = vel.read.width, vh = vel.read.height
        let pLen = MemoryLayout<FluidParams>.stride
        let sLen = MemoryLayout<Splat>.stride * splats.count

        // Curl
        enc.setTexture(vel.read, index: 0)
        enc.setTexture(curl, index: 1)
        ctx.dispatch(enc, ctx.compute("driftCurl"), width: vw, height: vh)

        // Forces + velocity splats
        enc.setTexture(vel.read, index: 0)
        enc.setTexture(curl, index: 1)
        enc.setTexture(dye.read, index: 2)
        enc.setTexture(vel.write, index: 3)
        enc.setBytes(&params, length: pLen, index: 0)
        enc.setBytes(splats, length: sLen, index: 1)
        ctx.dispatch(enc, ctx.compute("driftForces"), width: vw, height: vh)
        vel.swap()

        // Advect velocity
        var adv = AdvectParams(dt: dt, dissipation: powf(0.55, dt), fade: 0)
        enc.setTexture(vel.read, index: 0)
        enc.setTexture(vel.read, index: 1)
        enc.setTexture(vel.write, index: 2)
        enc.setBytes(&adv, length: MemoryLayout<AdvectParams>.stride, index: 0)
        ctx.dispatch(enc, ctx.compute("driftAdvect"), width: vw, height: vh)
        vel.swap()

        // Projection
        enc.setTexture(vel.read, index: 0)
        enc.setTexture(divergence, index: 1)
        ctx.dispatch(enc, ctx.compute("driftDivergence"), width: vw, height: vh)
        let jacobi = ctx.compute("driftJacobi")
        for _ in 0..<22 {
            enc.setTexture(pressure.read, index: 0)
            enc.setTexture(divergence, index: 1)
            enc.setTexture(pressure.write, index: 2)
            ctx.dispatch(enc, jacobi, width: vw, height: vh)
            pressure.swap()
        }
        enc.setTexture(vel.read, index: 0)
        enc.setTexture(pressure.read, index: 1)
        enc.setTexture(vel.write, index: 2)
        ctx.dispatch(enc, ctx.compute("driftGradient"), width: vw, height: vh)
        vel.swap()

        // Advect dye
        var dyeAdv = AdvectParams(dt: dt, dissipation: powf(0.80, dt), fade: 0.004 * dt)
        enc.setTexture(vel.read, index: 0)
        enc.setTexture(dye.read, index: 1)
        enc.setTexture(dye.write, index: 2)
        enc.setBytes(&dyeAdv, length: MemoryLayout<AdvectParams>.stride, index: 0)
        ctx.dispatch(enc, ctx.compute("driftAdvect"), width: dye.read.width, height: dye.read.height)
        dye.swap()

        // Inject dye
        enc.setTexture(dye.read, index: 0)
        enc.setTexture(dye.write, index: 1)
        enc.setBytes(&params, length: pLen, index: 0)
        enc.setBytes(splats, length: sLen, index: 1)
        ctx.dispatch(enc, ctx.compute("driftDyeSplat"), width: dye.read.width, height: dye.read.height)
        dye.swap()

        enc.endEncoding()
    }

    func display(input: FrameInput, pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) {
        guard dye != nil else { return }
        let pal = DriftPalette.all[min(max(paletteIndex, 0), DriftPalette.all.count - 1)]
        var d = DisplayParams.base(input: input, aspect: aspect)
        d.background = SIMD4(pal.background, 1)
        d.sheen = pal.sheen
        let c = pal.colors.map { SIMD4($0, 1) }
        (d.c0, d.c1, d.c2, d.c3, d.c4) = (c[0], c[1], c[2], c[3], c[4])
        drawFullscreen(fragment: "driftDisplay", texture: dye.read, params: d, pass: pass, commandBuffer: commandBuffer)
    }
}
