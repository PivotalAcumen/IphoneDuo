import Metal
import simd

/// Shared Metal device, queue, shader library and pipeline caches.
final class MetalContext: @unchecked Sendable {
    static let shared = MetalContext()

    static let pixelFormat: MTLPixelFormat = .bgra8Unorm

    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary

    private let lock = NSLock()
    private var computeCache: [String: MTLComputePipelineState] = [:]
    private var renderCache: [String: MTLRenderPipelineState] = [:]

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else {
            fatalError("Metal is not available on this device")
        }
        self.device = device
        self.queue = queue
        self.library = library
    }

    func compute(_ name: String) -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        if let p = computeCache[name] { return p }
        guard let fn = library.makeFunction(name: name),
              let p = try? device.makeComputePipelineState(function: fn) else {
            fatalError("Missing compute function \(name)")
        }
        computeCache[name] = p
        return p
    }

    func render(fragment: String) -> MTLRenderPipelineState {
        lock.lock(); defer { lock.unlock() }
        if let p = renderCache[fragment] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "fullscreenVertex")
        d.fragmentFunction = library.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = Self.pixelFormat
        guard let p = try? device.makeRenderPipelineState(descriptor: d) else {
            fatalError("Missing fragment function \(fragment)")
        }
        renderCache[fragment] = p
        return p
    }

    func makeTexture(width: Int, height: Int, format: MTLPixelFormat,
                     usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(width, 1),
                                                         height: max(height, 1), mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        return device.makeTexture(descriptor: d)!
    }

    func dispatch(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        enc.setComputePipelineState(pipeline)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
    }

    func clear(_ textures: [MTLTexture], commandBuffer: MTLCommandBuffer) {
        guard let enc = commandBuffer.makeComputeCommandEncoder() else { return }
        let p = compute("clearTexture")
        for t in textures {
            enc.setTexture(t, index: 0)
            dispatch(enc, p, width: t.width, height: t.height)
        }
        enc.endEncoding()
    }
}

/// Two textures swapped after each simulation pass.
struct PingPong {
    var read: MTLTexture
    var write: MTLTexture
    mutating func swap() { (read, write) = (write, read) }
}

/// Per-frame input shared by both wallpapers.
struct FrameInput {
    var time: Float
    var dt: Float
    /// Device tilt relative to rest, roughly -0.6...0.6 in screen axes (x right, y down).
    var tilt: SIMD2<Float>
    var touches: [TouchSample]
    var parallax: Bool
}

struct TouchSample {
    /// Normalized position (0...1, origin top-left).
    var position: SIMD2<Float>
    /// Normalized units per second.
    var velocity: SIMD2<Float>
}

/// Matches `DisplayParams` in Shaders.metal.
struct DisplayParams {
    var parallax: SIMD2<Float> = .zero
    var overscan: Float = 1.06
    var time: Float = 0
    var aspect: Float = 1
    var sheen: Float = 0.3
    var light: SIMD2<Float> = SIMD2(-0.35, -0.5)
    var background: SIMD4<Float> = .zero
    var c0: SIMD4<Float> = .zero
    var c1: SIMD4<Float> = .zero
    var c2: SIMD4<Float> = .zero
    var c3: SIMD4<Float> = .zero
    var c4: SIMD4<Float> = .zero

    static func base(input: FrameInput, aspect: Float) -> DisplayParams {
        var d = DisplayParams()
        d.time = input.time
        d.aspect = aspect
        if input.parallax {
            d.parallax = input.tilt * 0.045
            d.light = SIMD2(-0.35, -0.5) + input.tilt * 1.4
        } else {
            d.overscan = 1.0
        }
        return d
    }
}

protocol WallpaperRenderer: AnyObject {
    /// Allocates simulation state for a surface of the given width / height.
    func resize(aspect: Float)
    /// Advances the simulation.
    func step(input: FrameInput, commandBuffer: MTLCommandBuffer)
    /// Draws the current state into a render pass.
    func display(input: FrameInput, pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer)
}

extension WallpaperRenderer {
    func drawFullscreen(fragment: String, texture: MTLTexture, params: DisplayParams,
                        pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) {
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var p = params
        enc.setRenderPipelineState(MetalContext.shared.render(fragment: fragment))
        enc.setFragmentTexture(texture, index: 0)
        enc.setFragmentBytes(&p, length: MemoryLayout<DisplayParams>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

func gridSize(aspect: Float, longSide: Int) -> (Int, Int) {
    aspect < 1
        ? (max(Int((Float(longSide) * aspect).rounded()), 8), longSide)
        : (longSide, max(Int((Float(longSide) / aspect).rounded()), 8))
}

func hslToRGB(h: Float, s: Float, l: Float) -> SIMD3<Float> {
    let h = h - floor(h)
    func f(_ n: Float) -> Float {
        let k = (n + h * 12).truncatingRemainder(dividingBy: 12)
        let a = s * min(l, 1 - l)
        return l - a * max(-1, min(k - 3, 9 - k, 1))
    }
    return SIMD3(f(0), f(8), f(4))
}
