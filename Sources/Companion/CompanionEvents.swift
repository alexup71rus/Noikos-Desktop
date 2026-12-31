import Foundation

/// Events describe what happened. A model's clips and visual reactions can be
/// assigned independently, including separate choices for a click and a reply.
enum CompanionEvent: String, CaseIterable, Codable {
    case idle, ready, listening, thinking, speaking, happy, click, attention, dragging, joy, sad

    init(_ phase: CompanionPhase) {
        switch phase {
        case .idle: self = .idle
        case .ready: self = .ready
        case .listening: self = .listening
        case .thinking: self = .thinking
        case .speaking: self = .speaking
        case .happy: self = .happy
        case .dance: self = .joy
        case .sad: self = .sad
        case .attention: self = .attention
        }
    }

    var isReplyEmotion: Bool { self == .joy || self == .sad }

    var title: String {
        switch self {
        case .idle: "В покое"
        case .ready: "В ожидании записи"
        case .listening: "Когда вы говорите"
        case .thinking: "Пока готовится ответ"
        case .speaking: "Во время озвучки"
        case .happy: "После ответа"
        case .joy: "На весёлый эмодзи"
        case .sad: "На грустный эмодзи"
        case .click: "При нажатии"
        case .attention: "Когда чат ждёт подтверждения"
        case .dragging: "При перетаскивании"
        }
    }
}

/// Pick uniformly from all indices except the last, without allocating an array per frame.
struct CompanionVariation {
    private var last: Int?

    mutating func next(count: Int) -> Int {
        precondition(count > 0)
        let index: Int
        if let last, last < count, count > 1 {
            let draw = Int.random(in: 0..<(count - 1))
            index = draw >= last ? draw + 1 : draw
        } else {
            index = Int.random(in: 0..<count)
        }
        last = index
        return index
    }
}

extension CompanionAnimation {
    var bindingID: String {
        switch self {
        case .motion(let entry): entry.bindingID
        case .expression(let entry): entry.bindingID
        case .track, .reaction: id
        }
    }

    var defaultEvents: Set<CompanionEvent> {
        var events: Set<CompanionEvent>
        switch self {
        case .motion(let entry): events = Set(entry.phase.map { [CompanionEvent($0)] } ?? [])
        case .expression(let entry): events = Set(entry.phase.map { [CompanionEvent($0)] } ?? [])
        case .track(let track):
            events = Set(track.phases.map(CompanionEvent.init))
            if track.dragging { events.insert(.dragging) }
            events.formUnion(track.emotions)
        case .reaction(let phase): events = [CompanionEvent(phase)]
        }
        if events.contains(.happy) { events.formUnion([.click, .joy]) }
        return events
    }

    func trigger(idleEnabled: Bool, events: Set<CompanionEvent>? = nil) -> String {
        let selected = events ?? defaultEvents
        if selected.isEmpty { return "Только вручную" }
        return CompanionEvent.allCases.filter(selected.contains).map {
            $0 == .idle && !idleEnabled ? "Движения в покое выключены" : $0.title
        }.joined(separator: " · ")
    }
}

/// Only overrides are stored. A new motion in an updated model inherits its
/// metadata. An explicitly empty set keeps the clip available for manual playback only.
struct CompanionBindings: Equatable {
    typealias Map = [String: Set<CompanionEvent>]
    private(set) var changes: Map = [:]
    private static let prefix = "companion.events."

    init() {}

    init(modelID: String, defaults: UserDefaults) {
        if let saved = defaults.dictionary(forKey: Self.prefix + modelID) as? [String: [String]] {
            changes = saved.mapValues { Set($0.compactMap(CompanionEvent.init(rawValue:))) }
        }
    }

    func save(modelID: String, defaults: UserDefaults) {
        let key = Self.prefix + modelID
        if changes.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(changes.mapValues { $0.map(\.rawValue).sorted() }, forKey: key)
        }
    }

    subscript(item: CompanionAnimation) -> Set<CompanionEvent> {
        get { changes[item.bindingID] ?? item.defaultEvents }
        set { changes[item.bindingID] = newValue == item.defaultEvents ? nil : newValue }
    }

    func resolved(_ items: [CompanionAnimation]) -> Map {
        var result: Map = [:]
        for item in items where item.problem == nil { result[item.bindingID] = self[item] }
        return result
    }
}

@MainActor
extension CompanionModel {
    func applying(_ bindings: CompanionBindings) throws -> CompanionModel {
        let resolved = bindings.resolved(animationSections.flatMap(\.rows))
        switch self {
        case .cloud: return self
        case .live(let character):
            try character.configureAnimations(resolved)
            return self
        case .sprite(var sprite):
            sprite.configureAnimations(resolved)
            return .sprite(sprite)
        }
    }
}
