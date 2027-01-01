import ImageIO
import SwiftUI

struct SpriteMotionEntry: Identifiable {
    let id: String
    var name: String { id }
    let duration: TimeInterval
    let phases: [CompanionPhase]
    let dragging: Bool
    let fallback: String?
    var emotions: Set<CompanionEvent> = []
}

struct CompanionSprite {
    enum Track: Int, CaseIterable {
        // Row order and preview timing follow dsh-pet's pinned state.ts and registry.ts.
        case idle, runRight, runLeft, wave, jump, failed, wait, run, review

        var id: String {
            switch self {
            case .idle: "idle"
            case .runRight: "running-right"
            case .runLeft: "running-left"
            case .wave: "waving"
            case .jump: "jumping"
            case .failed: "failed"
            case .wait: "waiting"
            case .run: "running"
            case .review: "review"
            }
        }

        func previewFrameMilliseconds(for pack: CompanionModelPack) -> [Int] {
            switch (self, pack) {
            case (.idle, .deepChan): [520, 500, 560, 620, 520, 500]
            case (.wave, .deepChan): [420, 420, 420, 480]
            case (.jump, .deepChan): [380, 360, 420, 400, 460]
            case (.failed, .deepChan): [560, 560, 600, 560, 600, 620, 560, 600]
            case (.wait, .deepChan): [560, 560, 600, 560, 560, 620]
            case (.run, .deepChan): [320, 320, 320, 320, 320, 400]
            case (.review, .deepChan): [600, 600, 620, 600, 600, 640]
            case (.idle, _): [500, 500, 600, 500, 500, 600]
            case (.runRight, _), (.runLeft, _): Array(repeating: 300, count: 7) + [400]
            case (.wave, _): Array(repeating: 450, count: 4)
            case (.jump, _): [400, 400, 400, 450, 450]
            case (.failed, _): [550, 550, 550, 600, 650, 700, 550, 550]
            case (.wait, _): [550, 550, 600, 550, 550, 600]
            case (.run, _): [330, 330, 330, 330, 330, 400]
            case (.review, _): Array(repeating: 650, count: 6)
            }
        }

        var desktopFrameDuration: TimeInterval? {
            switch self {
            case .idle, .wait, .review: 0.5
            case .wave: 0.28
            case .jump: 0.25
            case .runRight, .runLeft, .failed, .run: nil
            }
        }
    }

    static let columns = 8
    let name: String
    let aspect: Double
    private let frames: [Track: [CGImage]]
    private let atlasPack: CompanionModelPack?
    let sequence: CompanionFrames?
    fileprivate let identity = UUID()
    fileprivate private(set) var animationRevision: UInt64 = 0
    private var animations: [CompanionEvent: [String]]?

    init(manifest: URL, name: String) throws {
        let sequence = try CompanionFrames(url: manifest)
        self.sequence = sequence
        self.name = name
        aspect = Double(sequence.first.width) / Double(sequence.first.height)
        frames = [:]
        atlasPack = nil
    }

    init(pack: CompanionModelPack, url: URL) throws {
        sequence = nil
        name = pack.name
        atlasPack = pack
        let image = try Self.atlas(at: url, pack: pack)
        let (width, height) = Self.cell(for: pack)
        aspect = Double(width) / Double(height)
        frames = try Dictionary(uniqueKeysWithValues: Track.allCases.map { track in
            let images = try track.previewFrameMilliseconds(for: pack).indices.map { frame in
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
        case .happy, .dance: .jump
        case .sad: .failed
        }
    }

    var motionLibrary: [SpriteMotionEntry] {
        let phases: [CompanionPhase] = [.idle, .ready, .listening, .thinking, .attention, .speaking, .happy]
        let joy = Set(defaultEmotionTracks(for: .joy))
        let sad = Set(defaultEmotionTracks(for: .sad))
        func emotions(for track: String) -> Set<CompanionEvent> {
            var events: Set<CompanionEvent> = []
            if joy.contains(track) { events.insert(.joy) }
            if sad.contains(track) { events.insert(.sad) }
            return events
        }
        if let sequence {
            return sequence.clips.sorted { left, right in
                if left.key == sequence.idle { return right.key != sequence.idle }
                if right.key == sequence.idle { return false }
                return left.key < right.key
            }.map { name, clip in
                SpriteMotionEntry(id: name, duration: Double(clip.duration) / 1000,
                                  phases: phases.filter { phase in
                                      (name != sequence.idle || phase == .idle) &&
                                          sequence.track(for: phase, dragging: false) == name
                                  }, dragging: sequence.dragTrack == name, fallback: sequence.fallback(for: clip), emotions: emotions(for: name))
            }
        }
        guard let atlasPack else { return [] }
        return Track.allCases.map { track in
            SpriteMotionEntry(id: track.id,
                              duration: Double(track.previewFrameMilliseconds(for: atlasPack).reduce(0, +)) / 1000,
                              phases: phases.filter { $0 != .speaking && self.track(for: $0) == track },
                              dragging: false, fallback: nil, emotions: emotions(for: track.id))
        }
    }

    mutating func configureAnimations(_ assignments: [String: Set<CompanionEvent>]) {
        var choices: [CompanionEvent: [String]] = [:]
        var usesDefaults = true
        for track in motionLibrary {
            let events = assignments["track-" + track.id] ?? []
            if events != CompanionAnimation.track(track).defaultEvents { usesDefaults = false }
            for event in events {
                choices[event, default: []].append(track.id)
            }
        }
        let animations = usesDefaults ? nil : choices
        if self.animations != animations {
            self.animations = animations
            animationRevision &+= 1
        }
    }

    fileprivate var usesCustomAnimations: Bool { animations != nil }

    func reactionDuration(for event: CompanionEvent) -> TimeInterval {
        let tracks = animationTracks(for: event, phase: .idle)
        if animations == nil, event != .idle, tracks == [sequence?.idle ?? Track.idle.id] {
            return 0
        }
        return tracks.compactMap { id -> TimeInterval? in
            if let clip = sequence?.clips[id] { return Double(clip.duration) / 1000 }
            guard let atlasPack, let track = Track.allCases.first(where: { $0.id == id }),
                  let images = frames[track] else { return nil }
            if animations == nil, !event.isReplyEmotion { return (track.desktopFrameDuration ?? 0) * Double(images.count) }
            return Double(track.previewFrameMilliseconds(for: atlasPack).reduce(0, +)) / 1000
        }.max() ?? 0
    }

    fileprivate func animationTracks(for event: CompanionEvent, phase: CompanionPhase) -> [String] {
        if let animations { return animations[event] ?? [] }
        if event.isReplyEmotion { return defaultEmotionTracks(for: event) }
        let animationPhase: CompanionPhase
        switch event {
        case .idle: animationPhase = .idle
        case .ready: animationPhase = .ready
        case .listening: animationPhase = .listening
        case .thinking: animationPhase = .thinking
        case .speaking: animationPhase = .speaking
        case .happy, .click: animationPhase = .happy
        case .attention: animationPhase = .attention
        case .dragging: animationPhase = phase
        case .joy, .sad: return []
        }
        if let sequence {
            return [sequence.track(for: animationPhase, dragging: event == .dragging)]
        }
        return [track(for: animationPhase).id]
    }

    private func defaultEmotionTracks(for event: CompanionEvent) -> [String] {
        if let sequence {
            var tracks = sequence.emotionTracks(for: event)
            if event == .joy {
                let happy = sequence.track(for: .happy, dragging: false)
                if happy != sequence.idle && !tracks.contains(happy) { tracks.append(happy) }
            }
            return tracks
        }
        guard atlasPack != nil else { return [] }
        return event == .joy ? [Track.jump.id, Track.wave.id] : [Track.failed.id]
    }

    fileprivate var stillFrame: CGImage? {
        sequence?.first ?? frames[.idle]?.first
    }

    fileprivate func animationSample(track id: String, elapsed: TimeInterval, animated: Bool,
                                     oneShot: Bool, replyEmotion: Bool) -> (String, CGImage?) {
        if let sequence {
            if animations == nil && !animated { return ("", sequence.first) }
            if !animated { return (id, sequence.stillFrame(track: id)) }
            let holdLastFrame = replyEmotion || (animations != nil && oneShot && sequence.clips[id]?.loop == true)
            return sequence.sample(track: id, elapsed: elapsed, holdLastFrame: holdLastFrame)
        }
        guard let atlasPack, let track = Track.allCases.first(where: { $0.id == id }),
              let images = frames[track], !images.isEmpty else { return ("", stillFrame) }
        if !animated { return (id, images.first) }
        if animations == nil, !replyEmotion {
            return (id, atlasFrame(track: track, images: images, elapsed: elapsed))
        }
        let durations = track.previewFrameMilliseconds(for: atlasPack)
        let duration = Double(durations.reduce(0, +)) / 1000
        let position = oneShot ? elapsed : elapsed.truncatingRemainder(dividingBy: duration)
        return (id, atlasPreviewFrame(images: images, durations: durations, elapsed: position))
    }

    func previewFrame(track id: String, elapsed: TimeInterval) -> CGImage? {
        if let sequence {
            return sequence.sample(track: id, elapsed: elapsed, preview: true).1
        }
        guard let atlasPack, let track = Track.allCases.first(where: { $0.id == id }),
              let images = frames[track] else { return nil }
        return atlasPreviewFrame(images: images, durations: track.previewFrameMilliseconds(for: atlasPack),
                                 elapsed: elapsed)
    }

    private func atlasPreviewFrame(images: [CGImage], durations: [Int], elapsed: TimeInterval) -> CGImage? {
        var milliseconds = max(0, elapsed) * 1000
        for (index, duration) in durations.enumerated() {
            milliseconds -= Double(duration)
            if milliseconds < 0 { return images[index] }
        }
        return images.last
    }

    func frame(phase: CompanionPhase, elapsed: TimeInterval, animated: Bool) -> CGImage? {
        if let sequence {
            let key = sequence.track(for: phase, dragging: false)
            return animated ? sequence.sample(track: key, elapsed: elapsed).1 ?? sequence.first : sequence.first
        }
        let track = track(for: phase)
        guard let images = frames[track], !images.isEmpty else { return nil }
        return animated ? atlasFrame(track: track, images: images, elapsed: elapsed) : images.first
    }

    private func atlasFrame(track: Track, images: [CGImage], elapsed: TimeInterval) -> CGImage? {
        guard let duration = track.desktopFrameDuration else { return images.first }
        let frame = Int(max(0, elapsed) / duration)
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

private extension CompanionEvent {
    var isSpriteReaction: Bool {
        self == .click || self == .happy || self == .attention || isReplyEmotion
    }
}

/// Retain the currently visible mix on a new transition, including mid-fade reversals.
final class SpriteMotion {
    struct Layer {
        let image: CGImage
        let opacity: Double
    }

    private struct Request: Equatable {
        let event: CompanionEvent
        let revision: UInt64
        let candidates: [String]
        let animated: Bool
        let usesCustomAnimations: Bool
    }

    private var spriteIdentity: UUID?
    private var request: Request?
    private var activeTrack: String?
    private var variations: [CompanionEvent: CompanionVariation] = [:]
    private var lastTrack: [CompanionEvent: String] = [:]
    private var restartFade = false
    private var displayed = ""
    private var started = 0.0
    private var changed = 0.0
    private var previous: [Layer] = []
    private var visible: [Layer] = []
    private var current: CGImage?
    private var lastTime: Double?
    private var explicitActivation: TimeInterval?
    private var explicitStarted: TimeInterval?
    private var explicitImage: CGImage?
    private(set) var emphasis = 0.0

    func advance(sprite: CompanionSprite, time: TimeInterval, phase: CompanionPhase, level: Double,
                 dragging: Bool, animateIdle: Bool, reduceMotion: Bool,
                 eventRevision: UInt64 = 0, event: CompanionEvent? = nil, speechActive: Bool = false,
                 playback: CompanionPlayback? = nil) -> [Layer] {
        if spriteIdentity != sprite.identity {
            spriteIdentity = sprite.identity
            request = nil
            activeTrack = nil
            variations = [:]
            lastTrack = [:]
            restartFade = false
            displayed = ""
            previous = []
            visible = []
            current = nil
            lastTime = nil
            explicitActivation = nil
            emphasis = 0
        }
        if let playback, case .track(let track, let firstFrame) = playback.content {
            return playExplicitTrack(sprite: sprite, track: track, firstFrame: firstFrame, playback: playback, time: time)
        }
        explicitActivation = nil
        explicitImage = nil
        let dt = min(0.1, max(0, time - (lastTime ?? time)))
        lastTime = time
        let sound = !reduceMotion && (phase == .speaking || speechActive) && level.isFinite ? min(1, max(0, level)) : 0
        emphasis += (sound - emphasis) * (1 - exp(-dt * (sound > emphasis ? 24 : 10)))
        if reduceMotion { emphasis = 0 }
        let event = event ?? (dragging ? .dragging : CompanionEvent(phase))
        let next = Request(event: event, revision: event.isSpriteReaction ? eventRevision : 0,
                           candidates: sprite.animationTracks(for: event, phase: phase),
                           animated: !reduceMotion && (animateIdle || event != .idle),
                           usesCustomAnimations: sprite.usesCustomAnimations)
        if request != next { begin(next, at: time) }

        let sample = activeTrack.map {
            sprite.animationSample(track: $0, elapsed: max(0, time - started), animated: next.animated,
                                   oneShot: event.isSpriteReaction, replyEmotion: event.isReplyEmotion)
        } ?? ("", sprite.stillFrame)
        if let image = sample.1 {
            let layers = blend(image: image, track: sample.0, time: time, immediate: reduceMotion,
                               restart: restartFade)
            restartFade = false
            return layers
        }
        guard let image = current ?? sprite.stillFrame else { return [] }
        return blend(image: image, track: displayed, time: time, immediate: reduceMotion)
    }

    private func begin(_ next: Request, at time: TimeInterval) {
        let triggered = request?.event != next.event || request?.revision != next.revision ||
            request?.candidates != next.candidates
        let selected = triggered ? chooseTrack(for: next) : activeTrack
        let replay = next.event.isSpriteReaction && triggered && selected != nil
        if selected != activeTrack || request?.animated != next.animated ||
            request?.usesCustomAnimations != next.usesCustomAnimations || replay {
            restartFade = replay && selected == activeTrack
            started = time
        }
        activeTrack = selected
        request = next
    }

    private func chooseTrack(for request: Request) -> String? {
        let candidates = request.candidates
        guard !candidates.isEmpty else { return nil }
        let event = request.event
        let index = variations[event, default: CompanionVariation()].next(count: candidates.count)
        // Candidate indices may have shifted after an edit. Compare IDs as well.
        let track = candidates.count > 1 && candidates[index] == lastTrack[event]
            ? candidates[(index + 1) % candidates.count] : candidates[index]
        lastTrack[event] = track
        return track
    }

    private func playExplicitTrack(sprite: CompanionSprite, track: String, firstFrame: CGImage?,
                                   playback: CompanionPlayback, time: TimeInterval) -> [Layer] {
        emphasis = 0
        if explicitActivation != playback.start {
            explicitActivation = playback.start
            explicitStarted = nil
            explicitImage = nil
        }
        let elapsed = max(0, time - (explicitStarted ?? time))
        let position = playback.loops && playback.duration > 0
            ? elapsed.truncatingRemainder(dividingBy: playback.duration)
            : elapsed
        let startingFrame = explicitStarted == nil ? firstFrame : nil
        if let image = sprite.previewFrame(track: track, elapsed: position) ?? startingFrame {
            explicitStarted = explicitStarted ?? time
            explicitImage = image
        }
        let image = explicitImage ?? sprite.frame(phase: .idle, elapsed: 0, animated: false)
        return image.map { [Layer(image: $0, opacity: 1)] } ?? []
    }

    func blend(image: CGImage, track: String, time: Double, immediate: Bool, restart: Bool = false) -> [Layer] {
        if displayed != track || restart {
            previous = visible
            changed = time
            displayed = track
        }
        current = image
        let weight = immediate || previous.isEmpty ? 1 : CompanionPointer.smoothstep((time - changed) / 0.24)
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
    private struct RestState: Equatable {
        let sprite: UUID
        let animationRevision: UInt64
    }

    let sprite: CompanionSprite
    let phase: CompanionPhase
    let level: () -> Double
    let dragging: Bool
    let frameInterval: TimeInterval
    let animateIdle: Bool
    var playback: CompanionPlayback? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = SpriteMotion()
    @State private var settled: RestState?
    var eventRevision: UInt64 = 0
    var event: CompanionEvent? = nil
    var speechActive = false
    var hitRegion: CompanionHitRegion? = nil

    var body: some View {
        let reduceMotion = self.reduceMotion && playback == nil
        let event = event ?? (dragging ? .dragging : CompanionEvent(phase))
        let resting = playback == nil && !animateIdle && event == .idle
        let rest = resting ? RestState(sprite: sprite.identity, animationRevision: sprite.animationRevision) : nil
        let paused = reduceMotion || (rest != nil && settled == rest)
        TimelineView(.animation(minimumInterval: frameInterval, paused: paused)) { _ in
            let layers = motion.advance(sprite: sprite, time: ProcessInfo.processInfo.systemUptime,
                                        phase: phase, level: level(), dragging: dragging,
                                        animateIdle: animateIdle, reduceMotion: reduceMotion,
                                        eventRevision: eventRevision, event: event, speechActive: speechActive,
                                        playback: playback)
            let emphasis = motion.emphasis
            Canvas { context, size in
                let rect = CGRect(origin: .zero, size: size)
                // Add premultiplied layers on transparent backing so overlapping pixels stay opaque.
                context.blendMode = .plusLighter
                let lift = size.height * 0.015 * emphasis
                var targets = [(CGImage, CGRect)]()
                for layer in layers {
                    let image = Image(decorative: layer.image, scale: 1)
                    let scale = min(size.width / CGFloat(layer.image.width), size.height / CGFloat(layer.image.height))
                    let w = CGFloat(layer.image.width) * scale, h = CGFloat(layer.image.height) * scale
                    context.opacity = layer.opacity
                    let frame = CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2 - lift, width: w, height: h)
                    context.draw(image, in: frame)
                    if hitRegion != nil, layer.opacity > 0.08 { targets.append((layer.image, frame)) }
                }
                hitRegion?.update { [targets] unit in
                    let point = CGPoint(x: unit.x * size.width, y: unit.y * size.height)
                    return targets.contains { CompanionHitRegion.covers(point, in: $0.1, image: $0.0) }
                }
            }
        }
        .task(id: rest) {
            if rest != nil {
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            }
            settled = rest
        }
        .accessibilityLabel(sprite.name)
        .accessibilityValue((speechActive ? CompanionPhase.speaking : phase).accessibilityValue)
    }
}
