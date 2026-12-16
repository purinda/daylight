import Metal

/// A single full-screen pass at the drawable's resolution. Core Image has
/// already converted the decoded pixels into the display's sRGB encoding.
struct LumaSharpener {
    private let pipeline: MTLRenderPipelineState

    init?(device: MTLDevice) {
        guard let library = try? device.makeLibrary(source: Self.source, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "fullscreen")
        descriptor.fragmentFunction = library.makeFunction(name: "sharpen")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.pipeline = pipeline
    }

    func encode(source: MTLTexture, target: MTLTexture, amount: Float, command: MTLCommandBuffer) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(source, index: 0)
        var gain = amount
        encoder.setFragmentBytes(&gain, length: MemoryLayout<Float>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    vertex float4 fullscreen(uint i [[vertex_id]]) {
        const float2 vertices[] = { {-1, -1}, {3, -1}, {-1, 3} };
        return float4(vertices[i], 0, 1);
    }

    float luma(float3 rgb) {
        return dot(rgb, float3(0.2126, 0.7152, 0.0722));
    }

    fragment float4 sharpen(float4 position [[position]],
                            texture2d<float, access::read> image [[texture(0)]],
                            constant float &amount [[buffer(0)]]) {
        uint2 p = uint2(position.xy);
        uint2 end = uint2(image.get_width(), image.get_height()) - 1;
        float4 center = image.read(p);
        float y = luma(center.rgb);
        float n = luma(image.read(uint2(p.x, max(p.y, 1u) - 1)).rgb);
        float s = luma(image.read(uint2(p.x, min(p.y + 1, end.y))).rgb);
        float w = luma(image.read(uint2(max(p.x, 1u) - 1, p.y)).rgb);
        float e = luma(image.read(uint2(min(p.x + 1, end.x), p.y)).rgb);

        // Never introduce a new brightness extremum, even beside a hard edge.
        float low = min(y, min(min(n, s), min(w, e)));
        float high = max(y, max(max(n, s), max(w, e)));
        float detail = y - (n + s + w + e) * 0.25;
        float delta = clamp(2.0 * amount * detail, low - y, high - y);

        // Keep RGB differences intact by applying the same bounded luma
        // adjustment to all channels, including on saturated syntax colors.
        float darkest = min(center.r, min(center.g, center.b));
        float brightest = max(center.r, max(center.g, center.b));
        center.rgb += clamp(delta, -darkest, 1.0 - brightest);
        return center;
    }
    """
}
