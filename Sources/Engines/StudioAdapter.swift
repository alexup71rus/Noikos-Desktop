import Foundation
import CryptoKit
import llama

// External imports and Studio transfers share the validated on-device representation.
enum StudioAdapter {
    static let maximumFileBytes = 256 * 1024 * 1024
    static let maximumTargets = 4096

    struct Target: Codable, Hashable, Sendable {
        let layer: Int
        let projection: String
        let input: Int
        let output: Int

        var key: String { "blk.\(layer).\(projection).weight" }
    }

    static func projections(for architecture: String) -> [String] {
        let dense = ["ffn_down", "ffn_gate", "ffn_up", "attn_q", "attn_k", "attn_v", "attn_output"]
        switch architecture {
        case "lfm2", "lfm3": return dense + ["shortconv.in_proj", "shortconv.out_proj"]
        case "qwen3": return dense
        case "qwen35": return dense + ["attn_qkv", "ssm_out"]
        case "gemma4": return dense + ["proj"]
        case "gemma3": return dense
        default: return ["ffn_down"]
        }
    }

    static func supportsMultipleTargets(architecture: String) -> Bool {
        ["lfm2", "lfm3", "qwen3", "qwen35"].contains(architecture)
    }

    struct Base: Sendable {
        let checksum: String
        let architecture: String
        let layer: Int
        let input: Int
        let output: Int
        let projection: String
        let previousInput: Int?
        let targetsByKey: [String: Target]

        init(checksum: String, architecture: String, layer: Int, input: Int, output: Int,
             projection: String = "ffn_down", previousInput: Int? = nil, targets: [Target]? = nil) {
            self.checksum = checksum
            self.architecture = architecture
            self.layer = layer
            self.input = input
            self.output = output
            self.projection = projection
            self.previousInput = previousInput
            let final = Target(layer: layer, projection: projection, input: input, output: output)
            let previous = previousInput.map { Target(layer: layer - 1, projection: projection, input: $0, output: output) }
            self.targetsByKey = (targets ?? ([final] + [previous].compactMap { $0 })).reduce(into: [:]) {
                $0[$1.key] = $1
            }
        }
    }

    struct Identity: Equatable {
        let size: Int
        let modified: Date?
        let inode: UInt64?
    }

    enum Failure: LocalizedError {
        case invalid, incompatible, invalidScale, load

        var errorDescription: String? {
            switch self {
            case .invalid: "Файл повреждён или формат LoRA не поддерживается."
            case .incompatible: "Адаптер не подходит выбранному файлу модели."
            case .invalidScale: "Сила адаптера должна быть от 0 до 2."
            case .load: "Не удалось подключить LoRA-адаптер."
            }
        }
    }

    static func identity(of url: URL) throws -> Identity {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              let size = info[.size] as? Int, (1...maximumFileBytes).contains(size) else {
            throw Failure.invalid
        }
        return Identity(size: size, modified: info[.modificationDate] as? Date,
                        inode: (info[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    static func read(from url: URL) throws -> Data {
        _ = try identity(of: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try read(file)
    }

    static func read(_ file: FileHandle) throws -> Data {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...Int64(maximumFileBytes)).contains(info.st_size),
              let data = try file.read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { throw Failure.invalid }
        return data
    }

    static func checksum(of url: URL, checkCancellation: () throws -> Void) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            try checkCancellation()
            let finished = try autoreleasepool {
                guard let block = try file.read(upToCount: 2 * 1024 * 1024), !block.isEmpty else { return true }
                hash.update(data: block)
                return false
            }
            if finished { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func inspectBase(at url: URL, checksum: String) throws -> Base {
        let header = url.withUnsafeFileSystemRepresentation { path in
            path.flatMap { gguf_init_from_file($0, gguf_init_params(no_alloc: true, ctx: nil)) }
        }
        guard let header else { throw Failure.incompatible }
        defer { gguf_free(header) }
        let architectureKey = gguf_find_key(header, "general.architecture")
        guard architectureKey >= 0, gguf_get_kv_type(header, architectureKey) == GGUF_TYPE_STRING else {
            throw Failure.incompatible
        }
        let architecture = String(cString: gguf_get_val_str(header, architectureKey))
        let layerKey = gguf_find_key(header, architecture + ".block_count")
        guard ModelFamily.studioFamily(architecture: architecture) != nil, layerKey >= 0,
              gguf_get_kv_type(header, layerKey) == GGUF_TYPE_UINT32 else { throw Failure.incompatible }
        func optionalCount(_ suffix: String) throws -> Int {
            let key = gguf_find_key(header, architecture + "." + suffix)
            if key < 0 { return 0 }
            guard gguf_get_kv_type(header, key) == GGUF_TYPE_UINT32 else { throw Failure.incompatible }
            return Int(gguf_get_val_u32(header, key))
        }
        // MTP blocks predict extra tokens. They are outside the normal decoding graph.
        let layer = try Int(gguf_get_val_u32(header, layerKey)) - optionalCount("nextn_predict_layers") - 1
        let perLayerWidth = try architecture == "gemma4" ? optionalCount("embedding_length_per_layer_input") : 0
        let projection = perLayerWidth > 0 ? "proj" : "ffn_down"
        let allowed = Set(projections(for: architecture))
        let count = gguf_get_n_tensors(header)
        guard layer >= 0, count > 0 else { throw Failure.incompatible }
        // Enumerate the actual matrices. A decoder can apply adapters to early
        // or sparse layers even when Studio only trains a short suffix.
        var targets = [Target]()
        for index in 0..<count {
            let name = String(cString: gguf_get_tensor_name(header, index))
            guard name.hasPrefix("blk."), name.hasSuffix(".weight") else { continue }
            let parts = name.split(separator: ".", maxSplits: 2)
            guard parts.count == 3, let block = Int(parts[1]), (0...layer).contains(block) else { continue }
            let label = String(parts[2].dropLast(".weight".count))
            guard allowed.contains(label), let shape = gguf_get_tensor_ne(header, index),
                  (1...65_536).contains(shape[0]), (1...65_536).contains(shape[1]),
                  shape[2] == 1, shape[3] == 1 else { continue }
            let target = Target(layer: block, projection: label, input: Int(shape[0]), output: Int(shape[1]))
            if name == target.key { targets.append(target) }
        }
        guard let final = targets.first(where: { $0.layer == layer && $0.projection == projection }),
              perLayerWidth == 0 || perLayerWidth == final.input else { throw Failure.incompatible }
        let previous = targets.first { $0.layer == layer - 1 && $0.projection == projection }
        return Base(checksum: checksum, architecture: architecture, layer: layer, input: final.input, output: final.output,
                    projection: projection, previousInput: previous?.output == final.output ? previous?.input : nil,
                    targets: targets)
    }

    static func validate(_ data: Data, against base: Base) throws -> String {
        try inspect(data, baseChecksum: base.checksum, base: base)
    }

    // Studio can transfer a saved version even if the original base was moved.
    // The runtime additionally checks the actual base dimensions before use.
    static func inspect(_ data: Data, baseChecksum: String) throws -> String {
        try inspect(data, baseChecksum: baseChecksum, base: nil)
    }

    private static func inspect(_ data: Data, baseChecksum: String, base: Base?) throws -> String {
        guard data.count <= maximumFileBytes else { throw Failure.invalid }
        return try data.withUnsafeBytes { bytes in
            var reader = Reader(bytes: bytes)
            guard try reader.integer(UInt32.self) == 0x4655_4747,
                  try reader.integer(UInt32.self) == 3 else { throw Failure.invalid }
            let tensorCount = try reader.integer(UInt64.self)
            guard (2...UInt64(maximumTargets * 2)).contains(tensorCount), tensorCount.isMultiple(of: 2) else {
                throw Failure.invalid
            }
            let entries = try reader.integer(UInt64.self)
            guard (6...8).contains(entries) else { throw Failure.invalid }
            var seen = Set<String>()
            var strings: [String: String] = [:]
            for _ in 0..<entries {
                let key = try reader.string(maximum: 64)
                guard seen.insert(key).inserted else { throw Failure.invalid }
                let type = try reader.integer(UInt32.self)
                switch key {
                case "general.type", "general.architecture", "adapter.type", "supergem.base_sha256",
                     "general.name", "general.description":
                    guard type == 8 else { throw Failure.invalid }
                    strings[key] = try reader.string(maximum: key == "general.description" ? 1024 : 256)
                case "adapter.lora.alpha":
                    guard type == 6 else { throw Failure.invalid }
                    let alpha = Float(bitPattern: try reader.integer(UInt32.self))
                    guard alpha.isFinite, alpha > 0 else { throw Failure.invalid }
                case "general.alignment":
                    guard type == 4, try reader.integer(UInt32.self) == 32 else { throw Failure.invalid }
                default: throw Failure.invalid
                }
            }
            guard strings["general.type"] == "adapter", strings["adapter.type"] == "lora",
                  seen.contains("adapter.lora.alpha"), let architecture = strings["general.architecture"],
                  ModelFamily.studioFamily(architecture: architecture) != nil,
                  let checksum = strings["supergem.base_sha256"], checksum.utf8.count == 64,
                  checksum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let name = strings["general.name"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw Failure.invalid
            }
            guard checksum == baseChecksum, base == nil || architecture == base?.architecture else { throw Failure.incompatible }
            var tensors: [Tensor] = []
            var payloadEnd = 0
            var rank: Int?
            var targetKeys = Set<String>()
            let allowedProjections = projections(for: architecture)
            for _ in 0..<(Int(tensorCount) / 2) {
                let a = try reader.tensor()
                let b = try reader.tensor()
                let parts = a.name.split(separator: ".", maxSplits: 2)
                let suffix = ".weight.lora_a"
                guard parts.count == 3, let layer = Int(parts[1]), (0...Int(Int32.max)).contains(layer),
                      parts[2].hasSuffix(suffix) else { throw Failure.invalid }
                let projection = String(parts[2].dropLast(suffix.count))
                let target = Target(layer: layer, projection: projection, input: a.first, output: b.second)
                guard allowedProjections.contains(projection), targetKeys.insert(target.key).inserted,
                      a.name == target.key + ".lora_a", b.name == target.key + ".lora_b" else { throw Failure.invalid }
                if let base {
                    guard base.targetsByKey[target.key] == target else { throw Failure.incompatible }
                }
                guard (1...1024).contains(a.second), b.first == a.second, rank == nil || rank == a.second,
                      a.offset == aligned(payloadEnd), b.offset == aligned(a.offset + a.byteCount),
                      b.byteCount <= maximumFileBytes - b.offset else {
                    throw Failure.invalid
                }
                rank = a.second
                payloadEnd = b.offset + b.byteCount
                tensors.append(contentsOf: [a, b])
            }
            let start = aligned(reader.offset)
            let end = start + payloadEnd
            guard bytes.count == end || bytes.count == aligned(end) else { throw Failure.invalid }
            for tensor in tensors {
                let lower = start + tensor.offset
                for position in stride(from: lower, to: lower + tensor.byteCount, by: 2) {
                    let bits = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: position, as: UInt16.self))
                    guard bits & 0x7c00 != 0x7c00 else { throw Failure.invalid }
                }
            }
            return name
        }
    }

    private static func aligned(_ value: Int) -> Int { (value + 31) & ~31 }

    fileprivate struct Tensor {
        let name: String
        let first: Int
        let second: Int
        let offset: Int

        var byteCount: Int { first * second * 2 }
    }

    struct Reader {
        let bytes: UnsafeRawBufferPointer
        private(set) var offset = 0

        mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let width = MemoryLayout<T>.size
            guard width <= bytes.count - offset else { throw Failure.invalid }
            let value = bytes.loadUnaligned(fromByteOffset: offset, as: T.self)
            offset += width
            return T(littleEndian: value)
        }

        mutating func string(maximum: Int) throws -> String {
            let count = try integer(UInt64.self)
            guard count <= maximum, count <= bytes.count - offset else { throw Failure.invalid }
            let end = offset + Int(count)
            let content = bytes[offset..<end]
            guard !content.contains(0), let value = String(bytes: content, encoding: .utf8) else { throw Failure.invalid }
            offset = end
            return value
        }

        mutating func skipMetadata(_ type: UInt32) throws {
            if type == 9 {
                let element = try integer(UInt32.self), count = try integer(UInt64.self)
                guard element != 9, count <= 65_536 else { throw Failure.invalid }
                for _ in 0..<count { try skipMetadata(element) }
                return
            }
            let size: Int
            switch type {
            case 0, 1, 7: size = 1
            case 2, 3: size = 2
            case 4, 5, 6: size = 4
            case 8:
                let length = try integer(UInt64.self)
                guard length <= 4_194_304 else { throw Failure.invalid }
                size = Int(length)
            case 10, 11, 12: size = 8
            default: throw Failure.invalid
            }
            guard size <= bytes.count - offset else { throw Failure.invalid }
            offset += size
        }

        fileprivate mutating func tensor() throws -> Tensor {
            let name = try string(maximum: 64)
            guard try integer(UInt32.self) == 2 else { throw Failure.invalid }
            let first = try integer(UInt64.self)
            let second = try integer(UInt64.self)
            guard (1...65_536).contains(first), (1...65_536).contains(second),
                  try integer(UInt32.self) == 1 else { throw Failure.invalid }
            let offset = try integer(UInt64.self)
            guard offset <= maximumFileBytes else { throw Failure.invalid }
            return Tensor(name: name, first: Int(first), second: Int(second), offset: Int(offset))
        }
    }
}
