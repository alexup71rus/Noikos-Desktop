import ImageIO
import SwiftUI

struct CompanionSprite {
    enum Track: Int, CaseIterable {
        case idle = 0, wave = 3, jump = 4, wait = 6, run = 7, review = 8

        var frameCount: Int {
            switch self {
            case .idle, .wait, .run, .review: 6
            case .wave: 4
            case .jump: 5
            }
        }

        var frameDuration: TimeInterval {
            switch self {
            case .idle, .wait, .review: 0.5
            case .run, .wave: 0.28
            case .jump: 0.25
            }
        }
    }

    private static let width = 192
    private static let height = 208
    private static let columns = 8
    let name: String
    let aspect = Double(width) / Double(height)
    private let frames: [Track: [CGImage]]

    init(pack: CompanionModelPack, url: URL, rows: Int) throws {
        name = pack.name
        let image = try Self.atlas(at: url, rows: rows)
        frames = try Dictionary(uniqueKeysWithValues: Track.allCases.map { track in
            let images = try (0..<track.frameCount).map { frame in
                let rect = CGRect(x: frame * Self.width, y: track.rawValue * Self.height,
                                  width: Self.width, height: Self.height)
                guard let image = image.cropping(to: rect) else { throw Self.invalidAtlas }
                return image
            }
            return (track, images)
        })
    }

    func frame(phase: CompanionPhase, elapsed: TimeInterval, animated: Bool) -> CGImage? {
        let track: Track = switch phase {
        case .idle: .idle
        case .ready, .listening: .wait
        case .thinking: .review
        case .attention: .wave
        case .speaking: .run
        case .happy: .jump
        }
        guard let images = frames[track], !images.isEmpty else { return nil }
        guard animated else { return images.first }
        let frame = Int(max(0, elapsed) / track.frameDuration)
        return images[track == .jump ? min(frame, images.count - 1) : frame % images.count]
    }

    static func atlas(at url: URL, rows: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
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

struct CompanionSpriteView: View {
    let sprite: CompanionSprite
    let phase: CompanionPhase
    let frameInterval: TimeInterval
    let animateIdle: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var started = Date.now

    var body: some View {
        let animated = !reduceMotion && (animateIdle || phase != .idle)
        TimelineView(.animation(minimumInterval: frameInterval, paused: !animated)) { timeline in
            if let frame = sprite.frame(phase: phase, elapsed: timeline.date.timeIntervalSince(started), animated: animated) {
                Image(decorative: frame, scale: 1)
                    .resizable()
                    .scaledToFit()
            }
        }
        .onChange(of: phase) { started = .now }
        .accessibilityLabel(sprite.name)
        .accessibilityValue(phase.accessibilityValue)
    }
}
