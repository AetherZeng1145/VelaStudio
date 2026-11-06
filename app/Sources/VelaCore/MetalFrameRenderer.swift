import Foundation
import Metal
import QuartzCore

/// GPU path for the panel framebuffer.
///
/// Uploads the 336x480 BGRA frame once per update and draws a full-screen quad.
/// Kept separate from the view so the pipeline can be exercised offscreen in
/// tests (the GUI itself is not capturable on this host).
public final class MetalFrameRenderer {
    public enum RenderError: Error { case noDevice, pipeline(String), texture }

    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float2 uv; };
    vertex VOut v_main(uint vid [[vertex_id]]) {
        float2 p[3] = { float2(-1.0, -3.0), float2(-1.0, 1.0), float2(3.0, 1.0) };
        float2 t[3] = { float2(0.0, 2.0), float2(0.0, 0.0), float2(2.0, 0.0) };
        VOut o; o.pos = float4(p[vid], 0.0, 1.0); o.uv = t[vid]; return o;
    }
    fragment float4 f_main(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(filter::nearest, address::clamp_to_edge);
        return tex.sample(s, in.uv);
    }
    """

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.noDevice }
        guard let queue = device.makeCommandQueue() else { throw RenderError.pipeline("queue") }
        let library = try device.makeLibrary(source: Self.source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "v_main")
        descriptor.fragmentFunction = library.makeFunction(name: "f_main")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.device = device
        self.queue = queue
        self.pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    public func makeTexture(width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: width, height: height,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .managed
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.texture }
        return texture
    }

    public func upload(_ pixels: [UInt8], to texture: MTLTexture) {
        pixels.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, texture.width, texture.height),
                            mipmapLevel: 0,
                            withBytes: raw.baseAddress!,
                            bytesPerRow: texture.width * 4)
        }
    }

    /// Draws the texture into a drawable (the on-screen layer).
    public func draw(_ texture: MTLTexture, in drawable: CAMetalDrawable) {
        guard let buffer = queue.makeCommandBuffer() else { return }
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        descriptor.colorAttachments[0].storeAction = .store
        encode(buffer: buffer, pass: descriptor, texture: texture)
        buffer.present(drawable)
        buffer.commit()
    }

    /// Fills the drawable with opaque black.
    ///
    /// A CAMetalLayer with no drawable presents whatever the compositor had
    /// before, which shows up as garbage on the panel before the first frame
    /// arrives.  Clearing explicitly gives a deterministic black screen.
    public func clear(in drawable: CAMetalDrawable) {
        guard let buffer = queue.makeCommandBuffer() else { return }
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            buffer.commit()
            return
        }
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    /// Offscreen render used by tests: returns BGRA bytes of the drawn quad.
    public func renderOffscreen(_ texture: MTLTexture, width: Int, height: Int) throws -> [UInt8] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: width, height: height,
                                                                  mipmapped: false)
        descriptor.usage = [.renderTarget]
        descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor),
              let buffer = queue.makeCommandBuffer() else { throw RenderError.texture }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        pass.colorAttachments[0].storeAction = .store
        encode(buffer: buffer, pass: pass, texture: texture)
        buffer.commit()
        buffer.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            target.getBytes(raw.baseAddress!, bytesPerRow: width * 4,
                            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return bytes
    }

    private func encode(buffer: MTLCommandBuffer, pass: MTLRenderPassDescriptor, texture: MTLTexture) {
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }
}
