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

    enum Blend { case premultipliedOver, additive }

    /// Pipeline for instanced geometry drawn straight into the drawable.
    func render(vertex: String, fragment: String, blend: Blend) -> MTLRenderPipelineState {
        let key = "\(vertex)|\(fragment)|\(blend)"
        lock.lock(); defer { lock.unlock() }
        if let p = renderCache[key] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: vertex)
        d.fragmentFunction = library.makeFunction(name: fragment)
        let ca = d.colorAttachments[0]!
        ca.pixelFormat = Self.pixelFormat
        ca.isBlendingEnabled = true
        ca.rgbBlendOperation = .add
        ca.alphaBlendOperation = .add
        ca.sourceRGBBlendFactor = .one
        ca.sourceAlphaBlendFactor = .one
        switch blend {
        case .premultipliedOver:
            ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
            ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .additive:
            ca.destinationRGBBlendFactor = .one
            ca.destinationAlphaBlendFactor = .one
        }
        guard let p = try? device.makeRenderPipelineState(descriptor: d) else {
            fatalError("Missing render functions \(vertex) / \(fragment)")
        }
        renderCache[key] = p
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

/// Tilt-derived view parameters shared by both wallpapers.
struct DisplayParams {
    var parallax: SIMD2<Float> = .zero
    var light: SIMD2<Float> = SIMD2(-0.35, -0.5)

    static func base(input: FrameInput, aspect: Float) -> DisplayParams {
        var d = DisplayParams()
        if input.parallax {
            d.parallax = input.tilt * 0.045
            d.light = SIMD2(-0.35, -0.5) + input.tilt * 1.4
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

/// Matches `Impulse` in Shaders.metal: a decaying touch disturbance in height-normalized
/// coordinates (x in 0...aspect, y in 0...1, origin top-left).
struct Impulse {
    var pos: SIMD2<Float>
    var vel: SIMD2<Float>
    var strength: Float
    var radius: Float
    var pad: SIMD2<Float> = .zero
}

/// Turns touch samples into a short trail of fading impulses.
struct ImpulseTrail {
    private(set) var items: [Impulse] = []
    var radius: Float = 0.08
    var decay: Float = 1.4
    var capacity = 32

    mutating func update(touches: [TouchSample], aspect: Float, dt: Float) {
        let k = expf(-dt * decay)
        items = items.compactMap { var i = $0; i.strength *= k; return i.strength > 0.03 ? i : nil }
        for t in touches {
            let pos = SIMD2(t.position.x * aspect, t.position.y)
            let vel = SIMD2(t.velocity.x * aspect, t.velocity.y)
            items.append(Impulse(pos: pos, vel: vel, strength: 1, radius: radius))
        }
        if items.count > capacity { items.removeFirst(items.count - capacity) }
    }

    /// Buffer contents for the shader (never empty, so `setVertexBytes` always has data).
    var bufferItems: [Impulse] { items.isEmpty ? [Impulse(pos: .zero, vel: .zero, strength: 0, radius: 1)] : items }
}

extension MTLRenderPassDescriptor {
    func clearing(to color: SIMD3<Float>) -> MTLRenderPassDescriptor {
        colorAttachments[0].loadAction = .clear
        colorAttachments[0].clearColor = MTLClearColor(red: Double(color.x), green: Double(color.y),
                                                       blue: Double(color.z), alpha: 1)
        return self
    }
}

func gridSize(aspect: Float, longSide: Int) -> (Int, Int) {
    aspect < 1
        ? (max(Int((Float(longSide) * aspect).rounded()), 8), longSide)
        : (longSide, max(Int((Float(longSide) / aspect).rounded()), 8))
}

