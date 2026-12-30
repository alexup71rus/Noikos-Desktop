import CoreGraphics
import Foundation
@preconcurrency import Metal
import os

/// Inverse texture coordinates in the 1254-point illustration. The face and
/// ear socket stay rigid. Each tuft bends progressively from root to tip.
struct CatCoatMesh {
    static let artworkSide: CGFloat = 1254
    static let bounds = CGRect(x: 0, y: 0, width: artworkSide, height: artworkSide).insetBy(dx: -60, dy: -60)
    static let count = 41
    private static let nodes = (0..<(count * count)).map { i in
        let step = bounds.width / CGFloat(count - 1)
        return Node(x: bounds.minX + CGFloat(i % count) * step,
                    y: bounds.minY + CGFloat(i / count) * step)
    }

    private struct Node {
        let base, lean, bulge, wave: SIMD2<Float>
        let crown, side: Float

        init(x: CGFloat, y: CGFloat) {
            let dx = x - bounds.midX, dy = y - bounds.midY
            let foot = CompanionPointer.smoothstep((y - 730) / 490)
            // Counter-rotate the grounded part of the coat around the face.
            base = SIMD2(Float(-dy * foot), Float(dx * foot))
            lean = SIMD2(Float(foot), 0)
            let belly = max(0, 1 - pow((y - 988) / 246, 2))
            bulge = SIMD2(Float(-0.31 * dx * belly), Float(0.13 * dy * belly))
            func tuft(_ cx: CGFloat, _ cy: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Float {
                let r2 = pow((x - cx) / width, 2) + pow((y - cy) / height, 2)
                return Float(CompanionPointer.smoothstep(1 - r2))
            }
            // Stagger the locks from left to right. A continuous weight across
            // the tips keeps fine strands from pinching during a wide swing.
            let phase = (615 - x) / 265
            wave = SIMD2(Float(cos(phase)), Float(sin(phase)))
            crown = Float(CompanionPointer.smoothstep((345 - y) / 305)
                          * CompanionPointer.smoothstep((x - 110) / 175)
                          * CompanionPointer.smoothstep((1050 - x) / 185))
            side = tuft(1115, 419, 188, 109) - tuft(100, 643, 141, 199)
        }
    }

    let offsets: [SIMD2<Float>]

    init?(gesture g: CatGesture, lean: Double, tilt: Double, compression: Double, airborne: Double) {
        // Ignore the last subpixel spring tail when idle motion is off.
        guard abs(lean) > 0.05 || abs(tilt) > 0.005 || abs(compression) > 0.0001 ||
              hypot(g.breeze.x, g.breeze.y) > 0.05 || hypot(g.followThrough.x, g.followThrough.y) > 0.05 else { return nil }
        let contact = Float(1 - 0.85 * airborne)
        let rotation = Float(tilt * .pi / 180) * 0.78 * contact
        let translation = Float(lean) * contact
        let squeeze = Float(compression)
        let a = Float(g.breeze.x), b = Float(g.breeze.y)
        let lag = SIMD2(Float(g.followThrough.x), Float(g.followThrough.y))
        let side = SIMD2(lag.x * 0.16, b * 0.53 - a * 0.29 + lag.y * 0.52)
        offsets = Self.nodes.map { node in
            let body = node.base * rotation + node.lean * translation + node.bulge * squeeze
            let sway = a * node.wave.x + b * node.wave.y
            let crown = (lag + SIMD2(sway, -0.12 * sway * node.wave.y)) * node.crown
            return body - crown - side * node.side
        }
    }
}

/// Sample the grid once per pixel, with mipmaps for small desktop companions.
/// The resulting alpha also drives hit testing, including the moving flyaways.
final class CatCoatRenderer {
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let coat: MTLTexture
    private let spare = OSAllocatedUnfairLock<MTLBuffer?>(initialState: nil)

    init?(_ image: CGImage) {
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void coatMesh(texture2d<float> coat [[texture(0)]], texture2d<float> grid [[texture(1)]],
                             device uchar4 *out [[buffer(0)]], uint2 p [[thread_position_in_grid]],
                             uint2 size [[threads_per_grid]]) {
            constexpr sampler linearGrid(filter::linear, address::clamp_to_edge);
            constexpr sampler fur(filter::linear, mip_filter::linear, address::clamp_to_zero);
            float2 uv = (float2(p) + 0.5f) / float2(size);
            float n = float(grid.get_width());
            float2 shift = grid.sample(linearGrid, (uv * (n - 1) + 0.5f) / n).xy;
            constexpr float extent = \(CatCoatMesh.bounds.width)f;
            float2 src = (uv * extent + shift + (\(CatCoatMesh.bounds.minX)f)) / float(coat.get_width());
            float lod = max(0.f, log2(extent / float(size.x)) - 0.35f);
            float4 color = coat.sample(fur, src, level(lod));
            out[p.y * size.x + p.x] = uchar4(round(color * 255.f));
        }
        """
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: source, options: nil),
              let function = library.makeFunction(name: "coatMesh"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let coat = Self.texture(image, queue: queue) else { return nil }
        self.queue = queue
        self.pipeline = pipeline
        self.coat = coat
    }

    private static func texture(_ image: CGImage, queue: MTLCommandQueue) -> MTLTexture? {
        // Premultiply before filtering so RGB in transparent PNG pixels never
        // bleeds into the tips of the fur, even at the smallest mip levels.
        let w = image.width, h = image.height
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: true)
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = context.data, let texture = queue.device.makeTexture(descriptor: spec),
              let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * 4)
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        buffer.commit()
        return texture
    }

    func render(_ mesh: CatCoatMesh, pixels: Int) -> CGImage? {
        let n = CatCoatMesh.count
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: n, height: n, mipmapped: false)
        let row = pixels * 4
        let recycled = spare.withLock { slot -> MTLBuffer? in
            defer { slot = nil }
            return slot?.length == pixels * row ? slot : nil
        }
        guard let grid = queue.device.makeTexture(descriptor: spec),
              let output = recycled ?? queue.device.makeBuffer(length: pixels * row, options: .storageModeShared),
              let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else { return nil }
        grid.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: mesh.offsets,
                     bytesPerRow: n * MemoryLayout<SIMD2<Float>>.stride)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(coat, index: 0)
        encoder.setTexture(grid, index: 1)
        encoder.setBuffer(output, offset: 0, index: 0)
        encoder.dispatchThreads(.init(width: pixels, height: pixels, depth: 1),
                                threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        guard buffer.status == .completed else { return nil }
        // Canvas and the click mask may retain a frame independently.
        let bytes = Data(bytesNoCopy: output.contents(), count: output.length,
                         deallocator: .custom { [spare] _, _ in spare.withLock { $0 = output } })
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: pixels, height: pixels, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row,
                       space: Self.colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
