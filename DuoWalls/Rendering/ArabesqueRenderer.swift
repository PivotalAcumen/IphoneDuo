import Metal
import simd

/// Mirrors the parameter set of the Arabesque screensaver's presets
/// (speed, size, sizeVariation, sizeFrequency, sizeNoise, saturation, luminosity,
/// feedbackScale, feedbackBlur, feedbackMix, feedbackLum), plus a symmetry order.
struct ArabesquePreset: Identifiable, Hashable {
    let id: Int
    let name: String
    var speed: Float
    var size: Float
    var sizeVariation: Float
    var sizeFrequency: Float
    var sizeNoise: Float
    var saturation: Float
    var luminosity: Float
    var feedbackScale: Float
    var feedbackBlur: Float
    var feedbackMix: Float
    var feedbackLum: Float
    var symmetry: Int
    var spin: Float

    static let all: [ArabesquePreset] = [
        ArabesquePreset(id: 0, name: "Rosette", speed: 0.55, size: 0.045, sizeVariation: 0.55, sizeFrequency: 0.9,
                        sizeNoise: 0.15, saturation: 0.75, luminosity: 0.55, feedbackScale: 1.010, feedbackBlur: 0.8,
                        feedbackMix: 0.25, feedbackLum: 0.990, symmetry: 8, spin: 0.05),
        ArabesquePreset(id: 1, name: "Mosaic", speed: 0.4, size: 0.06, sizeVariation: 0.35, sizeFrequency: 0.5,
                        sizeNoise: 0.25, saturation: 0.65, luminosity: 0.5, feedbackScale: 0.992, feedbackBlur: 0.4,
                        feedbackMix: 0.1, feedbackLum: 0.994, symmetry: 6, spin: -0.04),
        ArabesquePreset(id: 2, name: "Lantern", speed: 0.7, size: 0.035, sizeVariation: 0.7, sizeFrequency: 1.4,
                        sizeNoise: 0.1, saturation: 0.85, luminosity: 0.58, feedbackScale: 1.016, feedbackBlur: 1.2,
                        feedbackMix: 0.35, feedbackLum: 0.985, symmetry: 5, spin: 0.09),
        ArabesquePreset(id: 3, name: "Zellige", speed: 0.35, size: 0.05, sizeVariation: 0.45, sizeFrequency: 0.7,
                        sizeNoise: 0.2, saturation: 0.6, luminosity: 0.48, feedbackScale: 1.004, feedbackBlur: 0.3,
                        feedbackMix: 0.05, feedbackLum: 0.996, symmetry: 12, spin: 0.02),
        ArabesquePreset(id: 4, name: "Ember", speed: 0.6, size: 0.04, sizeVariation: 0.6, sizeFrequency: 1.1,
                        sizeNoise: 0.3, saturation: 0.9, luminosity: 0.52, feedbackScale: 0.986, feedbackBlur: 1.0,
                        feedbackMix: 0.4, feedbackLum: 0.990, symmetry: 4, spin: -0.07),
    ]

    func lerp(to o: ArabesquePreset, _ t: Float) -> ArabesquePreset {
        func l(_ a: Float, _ b: Float) -> Float { a + (b - a) * t }
        var r = self
        r.speed = l(speed, o.speed); r.size = l(size, o.size)
        r.sizeVariation = l(sizeVariation, o.sizeVariation); r.sizeFrequency = l(sizeFrequency, o.sizeFrequency)
        r.sizeNoise = l(sizeNoise, o.sizeNoise); r.saturation = l(saturation, o.saturation)
        r.luminosity = l(luminosity, o.luminosity); r.feedbackScale = l(feedbackScale, o.feedbackScale)
        r.feedbackBlur = l(feedbackBlur, o.feedbackBlur); r.feedbackMix = l(feedbackMix, o.feedbackMix)
        r.feedbackLum = l(feedbackLum, o.feedbackLum); r.spin = l(spin, o.spin)
        return r
    }
}

/// Matches `ArabesqueParams` in Shaders.metal.
private struct ArabesqueParams {
    var center: SIMD2<Float>
    var zoom: Float
    var rotation: Float
    var blur: Float
    var mixAmt: Float
    var lum: Float
    var aspect: Float
    var stampCount: UInt32
    var time: Float
    var pad: SIMD2<Float> = .zero
}

/// Matches `Stamp` in Shaders.metal.
private struct Stamp {
    var pos: SIMD2<Float>
    var radius: Float
    var pad: Float = 0
    var color: SIMD4<Float>
}

/// Kaleidoscopic discs drawn into a zooming, rotating feedback buffer.
final class ArabesqueRenderer: WallpaperRenderer {
    /// nil = cycle through presets automatically, like the screensaver.
    var presetIndex: Int?

    private let ctx = MetalContext.shared
    private var feedback: PingPong!
    private var aspect: Float = 0
    private var needsClear = true
    private var simTime: Float = 0
    private var genTime: Float = 0
    private var current = ArabesquePreset.all[0]
    private var autoIndex = 0
    private var autoTimer: Float = 0
    private let autoDuration: Float = 40
    private var hueBase = Float.random(in: 0..<1)
    private var lastTarget: Int = -1

    func resize(aspect a: Float) {
        guard abs(a - aspect) > 0.002 else { return }
        aspect = a
        let (w, h) = gridSize(aspect: a, longSide: 1100)
        feedback = PingPong(read: ctx.makeTexture(width: w, height: h, format: .rgba16Float),
                            write: ctx.makeTexture(width: w, height: h, format: .rgba16Float))
        needsClear = true
    }

    private func targetPreset(dt: Float) -> ArabesquePreset {
        if let i = presetIndex {
            return ArabesquePreset.all[min(max(i, 0), ArabesquePreset.all.count - 1)]
        }
        autoTimer += dt
        if autoTimer > autoDuration {
            autoTimer = 0
            autoIndex = (autoIndex + 1) % ArabesquePreset.all.count
        }
        return ArabesquePreset.all[autoIndex]
    }

    /// Generator position in height-normalized space centred on (0,0).
    private func generator(_ g: Int, t: Float) -> SIMD2<Float> {
        let gf = Float(g)
        let r = 0.02 + 0.30 * (0.5 + 0.5 * sin(t * 0.23 + gf * 2.4)) + 0.04 * sin(t * 1.13 + gf)
        let theta = t * (0.45 + 0.15 * gf) + 0.8 * sin(t * 0.19 + gf * 1.7) + gf * 1.1
        return SIMD2(cos(theta), sin(theta)) * r
    }

    func step(input: FrameInput, commandBuffer cb: MTLCommandBuffer) {
        guard feedback != nil else { return }
        if needsClear {
            ctx.clear([feedback.read, feedback.write], commandBuffer: cb)
            needsClear = false
        }
        let dt = min(max(input.dt, 1.0 / 240), 1.0 / 30)
        simTime += dt

        let target = targetPreset(dt: dt)
        if target.id != lastTarget {
            lastTarget = target.id
            current = ArabesquePreset(id: target.id, name: target.name, speed: current.speed, size: current.size,
                                      sizeVariation: current.sizeVariation, sizeFrequency: current.sizeFrequency,
                                      sizeNoise: current.sizeNoise, saturation: current.saturation,
                                      luminosity: current.luminosity, feedbackScale: current.feedbackScale,
                                      feedbackBlur: current.feedbackBlur, feedbackMix: current.feedbackMix,
                                      feedbackLum: current.feedbackLum, symmetry: target.symmetry, spin: current.spin)
        }
        current = current.lerp(to: target, min(dt * 0.6, 1))
        let p = current

        let prevGen = genTime
        genTime += dt * p.speed
        hueBase += dt * 0.045 * p.speed

        var stamps: [Stamp] = []
        let maxStamps = 120
        let center = SIMD2<Float>(0.5, 0.5) + (input.parallax ? input.tilt * SIMD2(0.12, 0.10) : .zero)
        let n = max(p.symmetry, 1)
        let substeps = 3

        func addSymmetric(_ q: SIMD2<Float>, radius: Float, color: SIMD4<Float>, altColor: SIMD4<Float>? = nil) {
            for k in 0..<n {
                let a = Float(k) / Float(n) * 2 * .pi
                let (c, s) = (cos(a), sin(a))
                for mirror in [false, true] {
                    let m = mirror ? SIMD2(q.x, -q.y) : q
                    let r = SIMD2(c * m.x - s * m.y, s * m.x + c * m.y)
                    guard stamps.count < maxStamps else { return }
                    var c4 = color
                    if mirror, let alt = altColor { c4 = alt }
                    stamps.append(Stamp(pos: center + SIMD2(r.x / aspect, r.y), radius: radius, color: c4))
                }
            }
        }

        let gens = n >= 8 ? 1 : 2
        for sub in 1...substeps {
            let t = prevGen + (genTime - prevGen) * Float(sub) / Float(substeps)
            for g in 0..<gens {
                let q = generator(g, t: t)
                let noise = sin(t * 3.7 + Float(g) * 5) * sin(t * 2.3 + 1.3)
                let radius = max(p.size * 0.62 * (1 + p.sizeVariation * sin(t * p.sizeFrequency * 2.2 + Float(g))
                                              + p.sizeNoise * noise), 0.006)
                let hue = hueBase + Float(g) * 0.33 + 0.08 * sin(t * 0.7)
                let rgb = hslToRGB(h: hue, s: p.saturation, l: p.luminosity)
                let alt = hslToRGB(h: hue + 0.12, s: p.saturation, l: p.luminosity * 0.9)
                addSymmetric(q, radius: radius, color: SIMD4(rgb, 1), altColor: SIMD4(alt, 1))
            }
        }
        // Fingers paint extra symmetric beads.
        for touch in input.touches.prefix(2) {
            let q = SIMD2((touch.position.x - center.x) * aspect, touch.position.y - center.y)
            let rgb = hslToRGB(h: hueBase + 0.5, s: min(p.saturation + 0.1, 1), l: p.luminosity + 0.05)
            addSymmetric(q, radius: p.size * 0.9, color: SIMD4(rgb, 1))
        }

        let frames = dt * 60
        var params = ArabesqueParams(center: center,
                                     zoom: powf(p.feedbackScale, frames),
                                     rotation: p.spin * dt,
                                     blur: p.feedbackBlur,
                                     mixAmt: min(p.feedbackMix * frames, 1),
                                     lum: powf(p.feedbackLum, frames),
                                     aspect: aspect,
                                     stampCount: UInt32(stamps.count),
                                     time: simTime)
        if stamps.isEmpty { stamps.append(Stamp(pos: .zero, radius: 0, color: .zero)) }

        guard let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setTexture(feedback.read, index: 0)
        enc.setTexture(feedback.write, index: 1)
        enc.setBytes(&params, length: MemoryLayout<ArabesqueParams>.stride, index: 0)
        enc.setBytes(stamps, length: MemoryLayout<Stamp>.stride * stamps.count, index: 1)
        ctx.dispatch(enc, ctx.compute("arabesqueFeedback"), width: feedback.read.width, height: feedback.read.height)
        enc.endEncoding()
        feedback.swap()
    }

    func display(input: FrameInput, pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) {
        guard feedback != nil else { return }
        let d = DisplayParams.base(input: input, aspect: aspect)
        drawFullscreen(fragment: "arabesqueDisplay", texture: feedback.read, params: d,
                       pass: pass, commandBuffer: commandBuffer)
    }
}
