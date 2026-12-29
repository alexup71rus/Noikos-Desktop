import Foundation
import CoreGraphics
import ImageIO
import llama
import OSLog

final class VisionProjector {
    fileprivate let pointer: OpaquePointer
    private let file: LocalGGUFFile
    private let threads: Int32

    var marker: String { String(cString: mtmd_get_marker(pointer)) }

    func matches(_ file: LocalGGUFFile, threads: Int32) -> Bool {
        self.file == file && self.threads == threads
    }

    init(file: LocalGGUFFile, model: OpaquePointer, family: ModelFamily, compute: DesktopCompute.Mode,
         metalDevice: ggml_backend_dev_t?, threads: Int32, cancellation: CancellationFlag,
         onLoad: () -> Void) throws {
        self.file = file
        self.threads = threads
        try cancellation.check()
        onLoad()
        localGGUFLog.debug("Loading GGUF image encoder weights")
        var parameters = mtmd_context_params_default()
        parameters.use_gpu = compute.usesGPU
        parameters.device = metalDevice
        parameters.warmup = false
        parameters.print_timings = false
        parameters.n_threads = threads
        parameters.progress_callback = { _, data in
            guard let data else { return true }
            return !Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }
        parameters.progress_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        let loaded = withExtendedLifetime(cancellation) {
            file.url.withUnsafeFileSystemRepresentation { path in
                path.flatMap { mtmd_init_from_file($0, model, parameters) }
            }
        }
        guard let loaded else {
            try cancellation.check()
            throw LocalEngineError.invalidProjector
        }
        let requiresMRoPE = family == .qwen3vl || family == .qwen35
        guard mtmd_support_vision(loaded), (!requiresMRoPE || mtmd_decode_use_mrope(loaded)),
              !cancellation.isCancelled else {
            mtmd_free(loaded)
            try cancellation.check()
            throw LocalEngineError.invalidProjector
        }
        pointer = loaded
    }

    deinit { mtmd_free(pointer) }
}

final class VisionInput {
    private let projector: VisionProjector
    private let chunks: OpaquePointer
    let tokens: Int
    let positions: Int

    init(prompt: String, images: [Data], projector: VisionProjector, pixelLimit: Int, cancellation: CancellationFlag) throws {
        self.projector = projector
        guard prompt.utf8.count <= LocalGeneration.maximumPromptBytes else { throw LocalEngineError.promptTooLong }
        guard images.count <= 12 else { throw LocalEngineError.promptTooLong }
        var bitmaps: [OpaquePointer?] = []
        defer { bitmaps.forEach { mtmd_bitmap_free($0) } }
        for image in images {
            try cancellation.check()
            bitmaps.append(try Self.bitmap(from: image, pixelLimit: pixelLimit))
        }
        guard let chunks = mtmd_input_chunks_init() else { throw LocalEngineError.context }
        let result = prompt.withCString { text in
            var input = mtmd_input_text(text: text, text_len: prompt.utf8.count, add_special: false, parse_special: true)
            return bitmaps.withUnsafeBufferPointer {
                mtmd_tokenize(projector.pointer, chunks, &input, $0.baseAddress, $0.count)
            }
        }
        guard result == 0 else {
            mtmd_input_chunks_free(chunks)
            throw LocalEngineError.invalidImage
        }
        self.chunks = chunks
        tokens = mtmd_helper_get_n_tokens(chunks)
        positions = Int(mtmd_helper_get_n_pos(chunks))
    }

    func evaluate(context: OpaquePointer, batchSize: Int, cancellation: CancellationFlag) throws -> Int {
        let count = mtmd_input_chunks_size(chunks)
        var position: llama_pos = 0
        for index in 0..<count {
            try cancellation.check()
            guard let chunk = mtmd_input_chunks_get(chunks, index) else { throw LocalEngineError.generation }
            let result = mtmd_helper_eval_chunk_single(
                projector.pointer, context, chunk, position, 0, Int32(batchSize), index == count - 1, &position
            )
            try cancellation.check()
            guard result == 0 else { throw LocalEngineError.generation }
        }
        return Int(position)
    }

    func acceptTextTokens(in sampler: UnsafeMutablePointer<llama_sampler>) {
        for index in 0..<mtmd_input_chunks_size(chunks) {
            var count = 0
            guard let chunk = mtmd_input_chunks_get(chunks, index),
                  let tokens = mtmd_input_chunk_get_tokens_text(chunk, &count) else { continue }
            for token in UnsafeBufferPointer(start: tokens, count: count) {
                llama_sampler_accept(sampler, token)
            }
        }
    }

    deinit { mtmd_input_chunks_free(chunks) }

    private static func bitmap(from data: Data, pixelLimit: Int) throws -> OpaquePointer {
        guard data.count <= 20 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelLimit
              ] as CFDictionary) else { throw LocalEngineError.invalidImage }
        let width = image.width
        let height = image.height
        guard let surface = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        ), let storage = surface.data else { throw LocalEngineError.invalidImage }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        surface.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        surface.fill(bounds)
        surface.draw(image, in: bounds)
        let rgba = storage.assumingMemoryBound(to: UInt8.self)
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for pixel in 0..<(width * height) {
            rgb[pixel * 3] = rgba[pixel * 4]
            rgb[pixel * 3 + 1] = rgba[pixel * 4 + 1]
            rgb[pixel * 3 + 2] = rgba[pixel * 4 + 2]
        }
        guard let result = rgb.withUnsafeBufferPointer({
            mtmd_bitmap_init(UInt32(width), UInt32(height), $0.baseAddress)
        }) else { throw LocalEngineError.invalidImage }
        return result
    }
}
