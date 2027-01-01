import CoreGraphics
import Foundation

enum CompanionModel {
    case cloud
    case live(LiveCharacter)
    case sprite(CompanionSprite)

    @MainActor var name: String {
        switch self {
        case .cloud: "Кот Нойкос"
        case .live(let character): character.name
        case .sprite(let sprite): sprite.name
        }
    }

    // Event bindings can use built-in reactions on any model. Only the cat offers them as manual actions.
    @MainActor var actionSections: [CompanionAnimationSection] {
        if case .cloud = self { return animationSections }
        return animationSections.compactMap { section in
            guard section.kind != .reactions else { return nil }
            let rows = section.rows.filter { $0.problem == nil }
            return rows.isEmpty ? nil : CompanionAnimationSection(kind: section.kind, rows: rows)
        }
    }

    @MainActor var animationSections: [CompanionAnimationSection] {
        var sections = [CompanionAnimationSection]()
        func append(_ kind: CompanionAnimationSection.Kind, _ rows: [CompanionAnimation]) {
            if !rows.isEmpty { sections.append(.init(kind: kind, rows: rows)) }
        }
        let phases: [CompanionPhase] = [.idle, .listening, .thinking, .speaking, .happy, .dance, .sad, .attention, .ready]
        switch self {
        case .cloud:
            append(.reactions, phases.map(CompanionAnimation.reaction))
        case .live(let character):
            let library = character.motionLibrary
            let automatic = phases.flatMap { phase in library.filter { $0.phase == phase } }
            append(.motions, automatic.map(CompanionAnimation.motion))
            append(.otherMotions, library.filter { $0.phase == nil }.map(CompanionAnimation.motion))
            append(.expressions, character.expressionLibrary.map(CompanionAnimation.expression))
            let reactions = phases.filter { character.canAnimate($0) }
            append(.reactions, reactions.map(CompanionAnimation.reaction))
        case .sprite(let sprite):
            let tracks = sprite.motionLibrary
            append(.motions, tracks.map(CompanionAnimation.track))
            append(.reactions, [.reaction(.speaking)])
        }
        return sections
    }
}

struct CompanionAnimationSection {
    enum Kind: String {
        case motions = "Движения модели"
        case otherMotions = "Другие движения"
        case expressions = "Выражения и эффекты"
        case reactions = "Реакции Нойкоса"
    }

    let kind: Kind
    let rows: [CompanionAnimation]
    var title: String { kind.rawValue }
}

enum CompanionAnimation: Identifiable {
    case motion(LiveMotionEntry)
    case expression(LiveExpressionEntry)
    case track(SpriteMotionEntry)
    case reaction(CompanionPhase)

    static let reactionPrefix = "reaction-"

    var id: String {
        switch self {
        case .motion(let entry): "motion-\(entry.id)"
        case .expression(let entry): "expression-\(entry.id)"
        case .track(let entry): "track-\(entry.id)"
        case .reaction(let phase): "\(Self.reactionPrefix)\(phase)"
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

    @MainActor func play(on model: CompanionModel, loops: Bool = false) throws -> CompanionPlayback {
        switch (self, model) {
        case (.motion(let entry), .live(let character)):
            let clip = try character.loadMotion(entry)
            return CompanionPlayback(item: self, duration: clip.duration, content: .motion(clip), loops: loops)
        case (.expression(let entry), .live(let character)):
            let clip = try character.loadExpression(entry)
            return CompanionPlayback(item: self, duration: 3, content: .expression(clip), loops: loops)
        case (.track(let track), .sprite(let sprite)):
            let firstFrame = sprite.sequence?.firstFrame(track: track.id)
            return CompanionPlayback(item: self, duration: track.duration,
                                     content: .track(id: track.id, firstFrame: firstFrame), loops: loops)
        case (.reaction(let phase), _):
            return CompanionPlayback(item: self, duration: phase == .idle ? 4 : 3, content: .reaction(phase), loops: loops)
        default: throw LiveCharacterError("Выберите анимацию этой модели.")
        }
    }
}

struct CompanionPlayback {
    enum Content {
        case motion(MotionClip)
        case expression(ExpressionClip)
        case track(id: String, firstFrame: CGImage?)
        case reaction(CompanionPhase)
    }

    let item: CompanionAnimation
    let duration: TimeInterval
    let content: Content
    let loops: Bool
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

    var level: Double {
        guard phase == .speaking || phase == .listening else { return 0 }
        let t = elapsed
        return (0.25 + 0.62 * abs(sin(15 * t))) * min(1, max(0, 4 * sin(t * 3.2) + 2.8))
    }
}
