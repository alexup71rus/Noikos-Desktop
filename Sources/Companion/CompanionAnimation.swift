import Foundation

enum CompanionModel {
    case cloud
    case live(LiveCharacter)
    case sprite(CompanionSprite)

    @MainActor var name: String {
        switch self {
        case .cloud: "Облако"
        case .live(let character): character.name
        case .sprite(let sprite): sprite.name
        }
    }

    @MainActor var animationSections: [CompanionAnimationSection] {
        var sections = [CompanionAnimationSection]()
        func append(_ title: String, _ rows: [CompanionAnimation]) {
            if !rows.isEmpty { sections.append(.init(title: title, rows: rows)) }
        }
        let phases: [CompanionPhase] = [.idle, .listening, .thinking, .speaking, .happy, .dance, .sad, .attention, .ready]
        switch self {
        case .cloud:
            append("Реакции SuperGem", phases.map(CompanionAnimation.reaction))
        case .live(let character):
            let library = character.motionLibrary
            let automatic = phases.flatMap { phase in library.filter { $0.phase == phase } }
            append("Движения модели", automatic.map(CompanionAnimation.motion))
            append("Другие движения", library.filter { $0.phase == nil }.map(CompanionAnimation.motion))
            append("Выражения и эффекты", character.expressionLibrary.map(CompanionAnimation.expression))
            let reactions = phases.filter { character.canAnimate($0) }
            append("Реакции SuperGem", reactions.map(CompanionAnimation.reaction))
        case .sprite(let sprite):
            let tracks = sprite.motionLibrary
            append("Движения модели", tracks.map(CompanionAnimation.track))
            append("Реакции SuperGem", [.reaction(.speaking)])
        }
        return sections
    }
}

struct CompanionAnimationSection {
    let title: String
    let rows: [CompanionAnimation]
}

enum CompanionAnimation: Identifiable {
    case motion(LiveMotionEntry)
    case expression(LiveExpressionEntry)
    case track(SpriteMotionEntry)
    case reaction(CompanionPhase)

    var id: String {
        switch self {
        case .motion(let entry): "motion-\(entry.id)"
        case .expression(let entry): "expression-\(entry.id)"
        case .track(let entry): "track-\(entry.id)"
        case .reaction(let phase): "reaction-\(phase)"
        }
    }

    var name: String {
        switch self {
        case .motion(let entry): entry.name
        case .expression(let entry): entry.name
        case .track(let entry): entry.name
        case .reaction(let phase):
            switch phase {
            case .idle: "В покое"
            case .ready: "Готовность"
            case .listening: "Внимание"
            case .thinking: "Размышление"
            case .speaking: "Речь"
            case .happy: "Радость"
            case .dance: "Танец"
            case .sad: "Грусть"
            case .attention: "Вопрос"
            }
        }
    }

    var duration: TimeInterval? {
        switch self {
        case .motion(let entry): entry.clip?.duration
        case .track(let entry): entry.duration
        case .expression, .reaction: nil
        }
    }

    var problem: String? {
        switch self {
        case .motion(let entry): entry.unavailableReason
        case .expression(let entry): entry.unavailableReason
        case .reaction, .track: nil
        }
    }

    @MainActor func play(on model: CompanionModel) throws -> CompanionPlayback {
        switch (self, model) {
        case (.motion(let entry), .live(let character)):
            let clip = try character.loadMotion(entry)
            return CompanionPlayback(item: self, duration: clip.duration, content: .motion(clip))
        case (.expression(let entry), .live(let character)):
            let clip = try character.loadExpression(entry)
            return CompanionPlayback(item: self, duration: 3, content: .expression(clip))
        case (.track(let track), .sprite):
            return CompanionPlayback(item: self, duration: track.duration, content: .track(track.id))
        case (.reaction(let phase), _):
            return CompanionPlayback(item: self, duration: phase == .idle ? 4 : 3, content: .reaction(phase))
        default: throw LiveCharacterError("Выберите анимацию этой модели.")
        }
    }
}

struct CompanionPlayback {
    enum Content {
        case motion(MotionClip)
        case expression(ExpressionClip)
        case track(String)
        case reaction(CompanionPhase)
    }

    let item: CompanionAnimation
    let duration: TimeInterval
    let content: Content
    let start = ProcessInfo.processInfo.systemUptime
    var elapsed: TimeInterval { max(0, ProcessInfo.processInfo.systemUptime - start) }

    var isReaction: Bool {
        if case .reaction = content { return true }
        return false
    }

    var phase: CompanionPhase {
        if case .reaction(let phase) = content { return phase }
        return .idle
    }

    var track: String? {
        if case .track(let id) = content { return id }
        return nil
    }

    var level: Double {
        guard phase == .speaking || phase == .listening else { return 0 }
        let t = elapsed
        return (0.25 + 0.62 * abs(sin(15 * t))) * min(1, max(0, 4 * sin(t * 3.2) + 2.8))
    }
}
