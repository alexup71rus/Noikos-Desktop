import ImageIO
import SwiftUI

struct CompanionSprite {
    enum Track: Int, CaseIterable {
        case idle = 0, wave = 3, jump = 4, wait = 6, review = 8

        var frameCount: Int {
            switch self {
            case .idle, .wait, .review: 6
            case .wave: 4
            case .jump: 5
            }
        }

        var frameDuration: TimeInterval {
            switch self {
            case .idle, .wait, .review: 0.5
            case .wave: 0.28
            case .jump: 0.25
            }
        }
    }

    static let columns = 8
    let name: String
    let aspect: Double
    private let frames: [Track: [CGImage]]
    let sequence: CompanionFrames?

    init(manifest: URL, name: String) throws {
        let sequence = try CompanionFrames(url: manifest)
        self.sequence = sequence
        self.name = name
        aspect = Double(sequence.first.width) / Double(sequence.first.height)
        frames = [:]
    }

    init(pack: CompanionModelPack, url: URL) throws {
        sequence = nil
        name = pack.name
        let image = try Self.atlas(at: url, pack: pack)
        let (width, height) = Self.cell(for: pack)
        aspect = Double(width) / Double(height)
        frames = try Dictionary(uniqueKeysWithValues: Track.allCases.map { track in
            let images = try (0..<track.frameCount).map { frame in
                let rect = CGRect(x: frame * width, y: track.rawValue * height, width: width, height: height)
                guard let image = image.cropping(to: rect) else { throw Self.invalidAtlas }
                return image
            }
            return (track, images)
        })
    }

    func track(for phase: CompanionPhase) -> Track {
        switch phase {
        case .idle, .speaking: .idle
        case .ready, .listening: .wait
        case .thinking: .review
        case .attention: .wave
        case .happy: .jump
        }
    }

    func frame(phase: CompanionPhase, elapsed: TimeInterval, animated: Bool) -> CGImage? {
        if let sequence {
            let key = sequence.track(for: phase, dragging: false)
            return animated ? sequence.sample(track: key, elapsed: elapsed).1 ?? sequence.first : sequence.first
        }
        let track = track(for: phase)
        guard let images = frames[track], !images.isEmpty else { return nil }
        guard animated else { return images.first }
        let frame = Int(max(0, elapsed) / track.frameDuration)
        return images[track == .jump ? min(frame, images.count - 1) : frame % images.count]
    }

    static func cell(for pack: CompanionModelPack) -> (Int, Int) {
        pack == .deepChan ? (256, 288) : (192, 208)
    }

    static func preview(at url: URL, pack: CompanionModelPack) async -> CGImage? {
        if pack.isFrames { return CompanionFrames.preview(at: url, pack: pack) }
        // A cropped CGImage alone would keep the entire decoded atlas alive in the gallery.
        let (width, height) = cell(for: pack)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let image = try? atlas(at: url, pack: pack).cropping(to: rect),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: rect)
        return context.makeImage()
    }

    static func atlas(at url: URL, pack: CompanionModelPack) throws -> CGImage {
        let (width, height) = cell(for: pack)
        guard let rows = pack.spriteRows,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == columns * width,
              properties[kCGImagePropertyPixelHeight] as? Int == rows * height,
              let atlas = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw invalidAtlas
        }
        return atlas
    }

    private static var invalidAtlas: LiveCharacterError {
        LiveCharacterError("Не удалось прочитать кадры этой модели. Скачайте её заново.")
    }
}

/// Retain the currently visible mix on a new transition, including mid-fade reversals.
final class SpriteMotion {
    struct Layer {
        let image: CGImage
        let opacity: Double
    }

    private var requested = ""
    private var displayed = ""
    private var started = 0.0
    private var changed = 0.0
    private var previous: [Layer] = []
    private var visible: [Layer] = []
    private var current: CGImage?
    private var lastTime: Double?
    private(set) var emphasis = 0.0

    func advance(sprite: CompanionSprite, time: TimeInterval, phase: CompanionPhase, level: Double,
                 dragging: Bool, animateIdle: Bool, reduceMotion: Bool) -> [Layer] {
        let dt = min(0.1, max(0, time - (lastTime ?? time)))
        lastTime = time
        let sequence = sprite.sequence
        let track = sequence?.track(for: phase, dragging: dragging) ?? String(sprite.track(for: phase).rawValue)
        let sound = !reduceMotion && phase == .speaking && level.isFinite ? min(1, max(0, level)) : 0
        emphasis += (sound - emphasis) * (1 - exp(-dt * (sound > emphasis ? 24 : 10)))
        if reduceMotion { emphasis = 0 }
        let animated = !reduceMotion && (animateIdle || phase != .idle || dragging)
        let key = animated ? track : ""
        if requested != key {
            requested = key
            started = time
        }
        let elapsed = max(0, time - started)
        let sample: (String, CGImage?)
        if let sequence {
            sample = animated ? sequence.sample(track: track, elapsed: elapsed) : ("", sequence.first)
        } else {
            sample = (key, sprite.frame(phase: phase, elapsed: elapsed, animated: animated))
        }

        if let image = sample.1 {
            return blend(image: image, track: sample.0, time: time, immediate: reduceMotion)
        }
        guard let image = current ?? sequence?.first else { return [] }
        return blend(image: image, track: displayed, time: time, immediate: reduceMotion)
    }

    func blend(image: CGImage, track: String, time: Double, immediate: Bool) -> [Layer] {
        if displayed != track {
            previous = visible
            changed = time
            displayed = track
        }
        current = image
        let weight = immediate || previous.isEmpty ? 1 : CloudPointer.smoothstep((time - changed) / 0.24)
        if weight >= 1 { previous = [] }
        visible = previous.compactMap { layer in
            let opacity = layer.opacity * (1 - weight)
            return opacity > 0.002 ? Layer(image: layer.image, opacity: opacity) : nil
        }
        if weight > 0 { visible.append(Layer(image: image, opacity: weight)) }
        return visible
    }
}

struct CompanionSpriteView: View {
    let sprite: CompanionSprite
    let phase: CompanionPhase
    let level: () -> Double
    let dragging: Bool
    let frameInterval: TimeInterval
    let animateIdle: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = SpriteMotion()
    @State private var settled = true

    var body: some View {
        let resting = !animateIdle && phase == .idle && !dragging
        TimelineView(.animation(minimumInterval: frameInterval, paused: reduceMotion || (resting && settled))) { _ in
            let layers = motion.advance(sprite: sprite, time: ProcessInfo.processInfo.systemUptime,
                                        phase: phase, level: level(), dragging: dragging,
                                        animateIdle: animateIdle, reduceMotion: reduceMotion)
            let emphasis = motion.emphasis
            Canvas { context, size in
                let rect = CGRect(origin: .zero, size: size)
                // Add premultiplied layers on transparent backing so overlapping pixels stay opaque.
                context.blendMode = .plusLighter
                context.translateBy(x: 0, y: -size.height * 0.015 * emphasis)
                for layer in layers {
                    let image = Image(decorative: layer.image, scale: 1)
                    let scale = min(size.width / CGFloat(layer.image.width), size.height / CGFloat(layer.image.height))
                    let w = CGFloat(layer.image.width) * scale, h = CGFloat(layer.image.height) * scale
                    context.opacity = layer.opacity
                    context.draw(image, in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
                }
            }
        }
        .task(id: resting) {
            if resting && !settled {
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            }
            settled = resting
        }
        .accessibilityLabel(sprite.name)
        .accessibilityValue(phase.accessibilityValue)
    }
}
