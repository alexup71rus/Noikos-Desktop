import Foundation
import ImageIO

/// The animation-only subset of the dsh-pet v2 format. No scripts or gameplay are loaded.
struct CompanionFrames {
    private struct Manifest: Decodable {
        let renderer: String
        let petManifestVersion: Int
        let frames2d: Definition

        struct Definition: Decodable {
            let dir: String?
            let defaultFrameMs: Int?
            let tracks: [String: Track]
            let phases: [String: String]
        }
        struct Track: Decodable {
            let frames: [String]?
            let frameMs: [Int]?
            let loop: Bool?
            let fallback: String?
        }
    }

    struct Clip {
        let files: [URL]
        let ends: [Int]
        let loop: Bool
        let fallback: String?
        var duration: Int { ends.last ?? 0 }

        func index(at milliseconds: Int) -> Int {
            let t = loop ? milliseconds % duration : min(milliseconds, duration - 1)
            var lo = 0, hi = ends.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if ends[mid] > t { hi = mid } else { lo = mid + 1 }
            }
            return lo
        }
    }

    let idle: String
    let clips: [String: Clip]
    let missingTrackCount: Int
    private let phases: [String: String]
    let first: CGImage
    private let buffer = FrameBuffer()

    static func preview(at url: URL, pack: CompanionModelPack) -> CGImage? {
        FrameBuffer.decode(url.deletingLastPathComponent().appending(path: pack.frameFiles[1]), limit: 240)
    }

    static func validateInstalled(_ pack: CompanionModelPack, manifest: URL) throws {
        let root = manifest.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: manifest.path) else { throw invalid }
        // Check directories once rather than decoding hundreds of frames on each settings visit.
        let files = Dictionary(grouping: pack.frameFiles.dropFirst()) { ($0 as NSString).deletingLastPathComponent }
        for (dir, expected) in files {
            let names = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: dir).path)
            guard Set(names.filter { !$0.hasPrefix(".") }) == Set(expected.map { ($0 as NSString).lastPathComponent }) else { throw invalid }
        }
        _ = try definition(at: manifest)
    }

    private static func definition(at url: URL) throws -> Manifest.Definition {
        guard url.isFileURL, let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...1_000_000).contains(size),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)),
              manifest.petManifestVersion == 2, manifest.renderer == "frames2d",
              (1...128).contains(manifest.frames2d.tracks.count) else { throw invalid }
        return manifest.frames2d
    }

    private static func directory(_ path: String, in root: URL) throws -> URL {
        var current = root
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            guard !component.isEmpty, component != ".", component != "..", !component.contains("\\") else { throw invalid }
            current.append(path: String(component), directoryHint: .isDirectory)
            guard current.resolvingSymlinksInPath().path == current.path else { throw invalid }
        }
        return current
    }

    init(url: URL) throws {
        let url = url.resolvingSymlinksInPath()
        let spec = try Self.definition(at: url)
        let root = url.deletingLastPathComponent()
        let path = spec.dir ?? "."
        let base = try path == "." ? root : Self.directory(path, in: root)
        let dirs = Set(try FileManager.default.contentsOfDirectory(atPath: base.path))
        var clips = [String: Clip]()
        var total = 0
        for (name, track) in spec.tracks where dirs.contains(name) {
            let dir = try Self.directory(name, in: base)
            let extensions: Set<String> = ["webp", "png", "jpg", "jpeg", "gif"]
            let contents = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
                .filter { extensions.contains($0.pathExtension.lowercased()) }
            let files: [URL]
            if let order = track.frames {
                let indexed = Dictionary(contents.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
                files = try order.map {
                    guard let file = indexed[$0] else { throw Self.invalid }
                    return file
                }
            } else {
                files = contents.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedAscending }
            }
            total += files.count
            guard !files.isEmpty, total <= 5000 else { throw Self.invalid }
            var ends = [Int]()
            for (index, file) in files.enumerated() {
                let flags = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw Self.invalid }
                let stem = file.deletingPathExtension().lastPathComponent
                let suffix = stem.lastIndex(of: "_").flatMap { Int(stem[stem.index(after: $0)...]) }
                let explicit = track.frameMs.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                let fromName = suffix.flatMap { (16...5000).contains($0) ? $0 : nil }
                let ms = explicit ?? (track.frameMs == nil ? fromName : nil) ?? spec.defaultFrameMs ?? 200
                guard (16...5000).contains(ms) else { throw Self.invalid }
                ends.append((ends.last ?? 0) + ms)
            }
            clips[name] = Clip(files: files, ends: ends, loop: track.loop ?? true, fallback: track.fallback)
        }
        guard let idle = spec.phases["idle"], let url = clips[idle]?.files.first,
              let first = FrameBuffer.decode(url) else { throw Self.invalid }
        self.idle = idle
        self.clips = clips
        missingTrackCount = spec.tracks.count - clips.count
        self.phases = spec.phases
        self.first = first
    }

    var dragTrack: String? { ["drag", "move"].first { clips[$0] != nil } }

    func track(for phase: CompanionPhase, dragging: Bool) -> String {
        if dragging, let dragTrack { return dragTrack }
        let choices: [String]
        switch phase {
        case .idle: return idle
        case .ready: choices = ["ready", "waiting"]
        case .listening: choices = ["listening", "listen", "waiting"]
        case .thinking: choices = ["thinking", "work", "running"]
        case .speaking: choices = ["speaking", "talking", "talk", "speak", "speech"]
        case .attention: choices = ["attention", "waiting", "scratch-head", "tease", "shy"]
        case .happy: choices = ["happy", "heart", "dance-sway", "shy", "tongue", "done"]
        case .dance: return emotionTracks(for: .joy).first ?? idle
        case .sad: return emotionTracks(for: .sad).first ?? idle
        }
        for key in choices {
            if let name = phases[key], clips[name] != nil { return name }
            if clips[key] != nil { return key }
        }
        return idle
    }

    func emotionTracks(for event: CompanionEvent) -> [String] {
        let keys = event == .joy
            ? ["happy", "joy", "smile", "heart", "dance", "dance-sway", "cheer", "celebrate", "jump"]
            : ["sad", "sadness", "cry", "crying", "unhappy", "failed"]
        var seen: Set<String> = [idle]
        return keys.compactMap { key in
            let name = phases[key] ?? key
            guard clips[name] != nil, seen.insert(name).inserted else { return nil }
            return name
        }
    }

    func fallback(for clip: Clip) -> String? {
        guard !clip.loop else { return nil }
        return clip.fallback.flatMap { clips[$0] != nil ? $0 : nil } ?? idle
    }

    func stillFrame(track: String) -> CGImage {
        firstFrame(track: track) ?? first
    }

    func firstFrame(track: String) -> CGImage? {
        if track == idle { return first }
        guard let url = clips[track]?.files.first else { return nil }
        if let image = buffer.image(at: url) { return image }
        // A paused timeline must be able to display a newly selected still immediately.
        guard let image = FrameBuffer.decode(url) else { return nil }
        buffer.remember(image, at: url)
        return image
    }

    func sample(track: String, elapsed: Double, preview: Bool = false,
                holdLastFrame: Bool = false) -> (String, CGImage?) {
        guard var clip = clips[track] else { return (idle, first) }
        var name = track
        var ms = Int(max(0, elapsed) * 1000)
        if preview || holdLastFrame {
            ms = min(ms, clip.duration - 1)
        } else if ms >= clip.duration, let fallback = fallback(for: clip) {
            ms -= clip.duration
            name = fallback
            clip = clips[name] ?? clip
        }
        let index = clip.index(at: ms)
        let url = clip.files[index]
        // The idle pose stays available even if the frame cache is empty.
        let image = name == idle && index == 0 ? first : buffer.image(at: url)
        for step in (image == nil ? 0 : 1)...3 {
            let next = index + step
            if !clip.loop && next >= clip.files.count { break }
            let nextIndex = next % clip.files.count
            if name == idle && nextIndex == 0 { continue }
            buffer.prefetch(clip.files[nextIndex])
        }
        return (name, image)
    }

    private static var invalid: LiveCharacterError {
        LiveCharacterError("Не удалось открыть анимацию. Проверьте pet.json и папки с кадрами.")
    }
}

/// The desktop and settings preview share a bounded cache. Decode ahead off the UI thread.
private final class FrameBuffer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Noikos.frames", qos: .userInitiated)
    private let cache = NSCache<NSURL, CGImage>()
    private let lock = NSLock()
    private var pending = Set<URL>()

    init() { cache.totalCostLimit = 48 * 1024 * 1024 }

    func image(at url: URL) -> CGImage? { cache.object(forKey: url as NSURL) }

    func remember(_ image: CGImage, at url: URL) {
        cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
    }

    func prefetch(_ url: URL) {
        guard image(at: url) == nil,
              lock.withLock({ pending.count < 8 && pending.insert(url).inserted }) else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if let image = Self.decode(url) { remember(image, at: url) }
            _ = lock.withLock { self.pending.remove(url) }
        }
    }

    static func decode(_ url: URL, limit: Int = 1600) -> CGImage? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 12_000_000,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(w), (1...4096).contains(h), w * h <= 8_000_000 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}
