import ImageIO
@preconcurrency import MetalKit
import PurismCore

private let shader = """
#include <metal_stdlib>
using namespace metal;
struct Vertex { float4 position [[position]]; float2 uv; };
vertex Vertex project(uint i [[vertex_id]], const device float2 *xy [[buffer(0)]],
                      const device float2 *uv [[buffer(1)]], constant float4 &transform [[buffer(2)]]) {
    return { float4((xy[i] - transform.xy) * transform.zw, 0, 1), float2(uv[i].x, 1-uv[i].y) };
}
constexpr sampler s(filter::linear, address::clamp_to_edge);
fragment float4 coverage(Vertex v [[stage_in]], texture2d<float> atlas [[texture(0)]]) {
    return float4(atlas.sample(s, v.uv).a);
}
struct Material { float4 multiply, screen; float opacity, mask; };
fragment float4 shade(Vertex v [[stage_in]], texture2d<float> atlas [[texture(0)]],
                     texture2d<float> mask [[texture(1)]], constant Material &m [[buffer(0)]]) {
    float4 color = atlas.sample(s, v.uv);
    color.rgb *= m.multiply.rgb;
    color.rgb += (color.a - color.rgb) * m.screen.rgb;
    if (m.mask != 0) {
        float a = mask.read(uint2(v.position.xy)).r;
        color *= m.mask > 0 ? a : 1 - a;
    }
    return color * m.opacity;
}
kernel void silhouette(texture2d<float, access::read> image [[texture(0)]],
                       device uchar *alpha [[buffer(0)]], uint2 p [[thread_position_in_grid]],
                       uint2 size [[threads_per_grid]]) {
    float2 uv = (float2(p) + 0.5) / float2(size);
    uint2 pixel = uint2(uv * float2(image.get_width(), image.get_height()));
    alpha[p.y * size.x + p.x] = uchar(image.read(pixel).a * 255);
}
"""

private struct Material {
    var multiply, screen: SIMD4<Float>
    var opacity, mask: Float
}

private extension csmVector4 {
    var vector: SIMD4<Float> { SIMD4(X, Y, Z, W) }
}

@MainActor
final class LiveCharacterPainter {
    static let shared = Result { try LiveCharacterPainter() }
    let device: MTLDevice
    fileprivate let queue: MTLCommandQueue
    fileprivate let pipelines: [MTLRenderPipelineState]
    private let silhouette: MTLComputePipelineState?

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw LiveCharacterError("Для отрисовки требуется Metal.")
        }
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: shader, options: nil)
        silhouette = library.makeFunction(name: "silhouette").flatMap { try? device.makeComputePipelineState(function: $0) }
        pipelines = try (0...3).map { mode in
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = library.makeFunction(name: "project")
            p.fragmentFunction = library.makeFunction(name: mode == 3 ? "coverage" : "shade")
            let a = p.colorAttachments[0]!
            a.pixelFormat = mode == 3 ? .r8Unorm : .bgra8Unorm
            a.isBlendingEnabled = true
            a.sourceRGBBlendFactor = mode == 2 ? .destinationColor : .one
            a.destinationRGBBlendFactor = mode == 1 ? .one : .oneMinusSourceAlpha
            let keepAlpha = mode == 1 || mode == 2
            a.sourceAlphaBlendFactor = keepAlpha ? .zero : .one
            a.destinationAlphaBlendFactor = keepAlpha ? .one : .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: p)
        }
    }

    // Sample the composited alpha, including cut-outs and masks. The CPU never
    // waits for a Metal frame, and no colour data leaves the GPU.
    func encodeSilhouette(of image: MTLTexture, into command: MTLCommandBuffer,
                          region: CompanionHitRegion) {
        let w = min(192, image.width), h = min(256, image.height)
        guard let silhouette, let output = device.makeBuffer(length: w * h, options: .storageModeShared),
              let encoder = command.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(silhouette)
        encoder.setTexture(image, index: 0)
        encoder.setBuffer(output, offset: 0, index: 0)
        encoder.dispatchThreads(.init(width: w, height: h, depth: 1),
                                threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        command.addCompletedHandler { command in
            guard command.status == .completed else { return }
            let alpha = Data(bytes: output.contents(), count: w * h)
            region.update { unit in
                let x = min(w - 1, max(0, Int(unit.x * CGFloat(w))))
                let y = min(h - 1, max(0, Int(unit.y * CGFloat(h))))
                return alpha[y * w + x] > 20
            }
        }
    }

    fileprivate func texture(_ url: URL, remainingBytes: inout Int) throws -> MTLTexture {
        guard let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...128 * 1024 * 1024).contains(fileSize),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height),
              width * height * 4 <= remainingBytes,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == width, image.height == height,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = context.data else { throw LiveCharacterError("Не удалось прочитать \(url.lastPathComponent).") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: image.width,
                                                            height: image.height, mipmapped: false)
        spec.usage = .shaderRead
        spec.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: spec) else { throw LiveCharacterError("Недостаточно памяти для текстуры.") }
        texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: context.bytesPerRow)
        remainingBytes -= width * height * 4
        return texture
    }
}

@MainActor
final class LiveCharacterScene {
    private struct Mesh {
        let atlas: MTLTexture
        let uv, indices: MTLBuffer
        let byteOffset, byteCount, indexCount, blend: Int
        let masks: [Int]
        let inverted: Bool
    }

    private let rig: LiveCharacterRig
    let painter: LiveCharacterPainter
    private let meshes: [Mesh]
    private let vertexBytes: Int
    private let center, extent: SIMD2<Float>
    private let eyeOffset: SIMD2<Float>
    private static let fit: Float = 0.88
    var aspect: Double { Double(extent.x / extent.y) }

    init(rig: LiveCharacterRig, textures urls: [URL], painter: LiveCharacterPainter, blinkIDs: [String]) throws {
        self.rig = rig
        self.painter = painter
        var textureBytes = 256 * 1024 * 1024
        let textures = try urls.map { try painter.texture($0, remainingBytes: &textureBytes) }
        let model = rig.model
        let count = Int(csmGetDrawableCount(model))
        var bytes = 0, parts = [Mesh]()
        var low = SIMD2<Float>(repeating: .infinity), high = -low
        for i in 0..<count {
            let index = Int(csmGetDrawableTextureIndices(model)[i])
            let vertices = Int(csmGetDrawableVertexCounts(model)[i])
            let length = vertices * MemoryLayout<csmVector2>.stride
            let n = Int(csmGetDrawableIndexCounts(model)[i])
            let maskCount = Int(csmGetDrawableMaskCounts(model)[i])
            guard textures.indices.contains(index), (1...65536).contains(vertices),
                  n > 0, n <= 1024 * 1024, n.isMultiple(of: 3),
                  bytes + length <= 32 * 1024 * 1024,
                  (0...count).contains(maskCount),
                  let positions = csmGetDrawableVertexPositions(model)[i],
                  let uv = csmGetDrawableVertexUvs(model)[i], let indices = csmGetDrawableIndices(model)[i],
                  UnsafeBufferPointer(start: indices, count: n).allSatisfy({ Int($0) < vertices }),
                  let uvBuffer = painter.device.makeBuffer(bytes: uv, length: length),
                  let indexBuffer = painter.device.makeBuffer(bytes: indices, length: 2 * n) else {
                throw LiveCharacterError("Не удалось загрузить геометрию слоя \(i + 1).")
            }
            if csmGetDrawableOpacities(model)[i] > 0 {
                for j in 0..<vertices {
                    let p = SIMD2(positions[j].X, positions[j].Y)
                    guard p.x.isFinite, p.y.isFinite else {
                        throw LiveCharacterError("В слое Live2D обнаружены недопустимые координаты.")
                    }
                    low = simd_min(low, p)
                    high = simd_max(high, p)
                }
            }
            var masks: [Int] = []
            if let mask = csmGetDrawableMasks(model)[i] {
                masks = (0..<maskCount).map { Int(mask[$0]) }
                guard masks.allSatisfy({ (0..<count).contains($0) }) else {
                    throw LiveCharacterError("В модели Live2D обнаружена недопустимая маска.")
                }
            }
            let flags = Int(csmGetDrawableConstantFlags(model)[i])
            let blend = Int(csmGetDrawableBlendModes(model)[i])
            guard (0...2).contains(blend) else {
                throw LiveCharacterError("В модели используется расширенный режим смешивания Cubism.")
            }
            parts.append(Mesh(atlas: textures[index], uv: uvBuffer, indices: indexBuffer, byteOffset: bytes,
                              byteCount: length, indexCount: n, blend: blend,
                              masks: masks, inverted: flags & Int(csmIsInvertedMask) != 0))
            bytes += length
        }
        guard low.x < high.x, low.y < high.y, (high - low).max().isFinite else {
            throw LiveCharacterError("В начальной позе нет видимых слоёв.")
        }
        center = (high + low) * 0.5
        extent = high - low
        eyeOffset = Self.eyeOffset(rig: rig, blinkIDs: blinkIDs, center: center, extent: extent)
        meshes = parts
        vertexBytes = bytes
    }

    func eyePosition(in frame: CGRect) -> CGPoint {
        let scale = min(Float(frame.width) / extent.x, Float(frame.height) / extent.y) * Self.fit
        return CGPoint(x: frame.midX + CGFloat(eyeOffset.x * scale), y: frame.midY + CGFloat(eyeOffset.y * scale))
    }

    // Locate the eye meshes once before first draw. Their names and the height of
    // the face vary by model. No textures are read back and no probe pose is drawn.
    private static func eyeOffset(rig: LiveCharacterRig, blinkIDs: [String],
                                  center: SIMD2<Float>, extent: SIMD2<Float>) -> SIMD2<Float> {
        let pupils = ["ParamEyeBallX", "ParamEyeBallY"].filter { rig.ranges[$0] != nil }
        let ids = pupils.isEmpty ? blinkIDs : pupils
        guard !ids.isEmpty else { return .zero }
        var probe = rig.defaults
        for id in ids {
            guard let range = rig.ranges[id], let value = rig.defaults[id] else { continue }
            probe[id] = value - range.lowerBound > range.upperBound - value ? range.lowerBound : range.upperBound
        }
        let model = rig.model
        // Bound the temporary sample count even on very dense meshes.
        let visible = (0..<Int(csmGetDrawableCount(model))).filter { csmGetDrawableOpacities(model)[$0] > 0 }
        func samples(_ i: Int) -> [SIMD2<Float>] {
            guard let vertices = csmGetDrawableVertexPositions(model)[i] else { return [] }
            let count = Int(csmGetDrawableVertexCounts(model)[i])
            return stride(from: 0, to: count, by: max(1, (count + 31) / 32)).map {
                SIMD2(vertices[$0].X, vertices[$0].Y)
            }
        }
        let original = visible.map(samples)
        rig.update(probe)
        defer { rig.update(rig.defaults) }
        var low = SIMD2<Float>(repeating: .infinity), high = -low
        let threshold = extent.max() * 0.0001
        for (index, before) in zip(visible, original) {
            for (p, q) in zip(before, samples(index)) where simd_distance(p, q) > threshold {
                low = simd_min(low, p)
                high = simd_max(high, p)
            }
        }
        guard low.x <= high.x, low.y <= high.y else { return .zero }
        return (low + high) * 0.5 - center
    }

    func makeMask(width: Int, height: Int) -> MTLTexture? {
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width,
                                                            height: height, mipmapped: false)
        spec.storageMode = .private
        spec.usage = [.renderTarget, .shaderRead]
        return painter.device.makeTexture(descriptor: spec)
    }

    func makeVertexBuffer() -> MTLBuffer? { painter.device.makeBuffer(length: vertexBytes) }

    func encode(to target: MTLTexture, mask: MTLTexture, buffer: MTLBuffer? = nil) -> MTLCommandBuffer? {
        let model = rig.model
        let w = Float(target.width), h = Float(target.height)
        let scale = min(w / extent.x, h / extent.y) * Self.fit
        var transform = SIMD4(center.x, center.y, 2 * scale / w, 2 * scale / h)
        guard let command = painter.queue.makeCommandBuffer(),
              let vertices = buffer ?? makeVertexBuffer(), vertices.length >= vertexBytes else { return nil }
        let positions = csmGetDrawableVertexPositions(model)!
        for (i, mesh) in meshes.enumerated() {
            memcpy(vertices.contents() + mesh.byteOffset, positions[i]!, mesh.byteCount)
        }
        func pass(_ texture: MTLTexture, clear: Bool) -> MTLRenderCommandEncoder? {
            let descriptor = MTLRenderPassDescriptor()
            let color = descriptor.colorAttachments[0]!
            color.texture = texture
            color.loadAction = clear ? .clear : .load
            color.storeAction = .store
            color.clearColor = MTLClearColorMake(0, 0, 0, 0)
            let encoder = command.makeRenderCommandEncoder(descriptor: descriptor)
            encoder?.setVertexBytes(&transform, length: MemoryLayout.size(ofValue: transform), index: 2)
            return encoder
        }
        func draw(_ part: Mesh, encoder: MTLRenderCommandEncoder, mode: Int) {
            encoder.setRenderPipelineState(painter.pipelines[mode])
            encoder.setVertexBuffer(vertices, offset: part.byteOffset, index: 0)
            encoder.setVertexBuffer(part.uv, offset: 0, index: 1)
            encoder.setFragmentTexture(part.atlas, index: 0)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: part.indexCount, indexType: .uint16,
                                          indexBuffer: part.indices, indexBufferOffset: 0)
        }

        let orders = csmGetRenderOrders(model)!
        let opacity = csmGetDrawableOpacities(model)!
        let multiply = csmGetDrawableMultiplyColors(model)!
        let screen = csmGetDrawableScreenColors(model)!
        var activeMask: [Int] = []
        guard var main = pass(target, clear: true) else { return nil }
        main.setFragmentTexture(mask, index: 1)
        for i in meshes.indices.sorted(by: { orders[$0] < orders[$1] }) where opacity[i] > 0 {
            let part = meshes[i]
            if !part.masks.isEmpty, part.masks != activeMask {
                main.endEncoding()
                guard let clipping = pass(mask, clear: true) else { return nil }
                for j in part.masks { draw(meshes[j], encoder: clipping, mode: 3) }
                clipping.endEncoding()
                activeMask = part.masks
                guard let next = pass(target, clear: false) else { return nil }
                main = next
                main.setFragmentTexture(mask, index: 1)
            }
            var params = Material(multiply: multiply[i].vector, screen: screen[i].vector,
                                  opacity: opacity[i], mask: part.masks.isEmpty ? 0 : (part.inverted ? -1 : 1))
            main.setFragmentBytes(&params, length: MemoryLayout<Material>.stride, index: 0)
            draw(part, encoder: main, mode: part.blend)
        }
        main.endEncoding()
        return command
    }
}
