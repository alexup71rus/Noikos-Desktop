import Foundation

/// One instance per portrait. All positions are in AppKit screen coordinates.
struct CompanionGaze {
    struct Settings: Decodable {
        let targetHeightsFromTop: [Double]
        let stationaryAfter, minimumPause, maximumPause, transitionDuration: TimeInterval
        let nearbyMargin, minimumMargin, maximumMargin, exitPadding: CGFloat
        static let current: Self = {
            let value = DefaultResources.load(Self.self, "CompanionGaze")
            let heights = value.targetHeightsFromTop
            precondition(!heights.isEmpty && heights.allSatisfy { (0...1).contains($0) } && Set(heights).count == heights.count
                         && value.stationaryAfter > 0 && value.transitionDuration > 0
                         && value.minimumPause > 0 && value.maximumPause >= value.minimumPause
                         && value.minimumMargin >= 0 && value.maximumMargin >= value.minimumMargin
                         && value.nearbyMargin >= 0 && value.exitPadding >= 0, "Invalid CompanionGaze.json")
            return value
        }()
    }

    enum Target: Equatable {
        case cursor(CGPoint)
        case screen(CGPoint)
        case neutral
    }

    private(set) var target: Target = .neutral
    private var lastPointer: CGPoint?
    private var lastMovement = -TimeInterval.infinity
    private var variation = CompanionVariation()
    private var height: Double = 0
    private var nextGlance = -TimeInterval.infinity
    private var transitionStart: TimeInterval = 0
    private var previousDirection = SIMD2<Float>.zero
    private var direction = SIMD2<Float>.zero

    mutating func cloud(at time: TimeInterval, pointer: CGPoint?, frame: CGRect,
                        screen: CGRect, animateIdle: Bool) -> CompanionPointer {
        var result = CompanionPointer.neutral
        let vector = sample(at: time, pointer: pointer, frame: frame, screen: screen,
                            eyes: CGPoint(x: frame.midX, y: frame.midY), animateIdle: animateIdle) { point in
            result = CompanionPointer(location: point, frame: frame)
            return SIMD2(Float(result.x), -Float(result.y))
        }
        result.x = Double(vector.x)
        result.y = -Double(vector.y)
        return result
    }

    mutating func live(at time: TimeInterval, pointer: CGPoint?, frame: CGRect, screen: CGRect,
                       eyes: CGPoint, animateIdle: Bool) -> SIMD2<Float> {
        sample(at: time, pointer: pointer, frame: frame, screen: screen, eyes: eyes, animateIdle: animateIdle) { point in
            let radius = max(70, min(frame.width, frame.height) * 0.72)
            return Self.direction(to: point, from: eyes, width: radius, height: radius)
        }
    }

    private mutating func sample(at time: TimeInterval, pointer: CGPoint?, frame: CGRect, screen: CGRect,
                                 eyes: CGPoint, animateIdle: Bool, tracking: (CGPoint) -> SIMD2<Float>) -> SIMD2<Float> {
        let settings = Settings.current
        if let pointer, nearby(pointer, at: time, frame: frame, screen: screen) {
            target = .cursor(pointer)
            nextGlance = -.infinity
            direction = tracking(pointer)
        } else if animateIdle, !screen.isEmpty, frame.intersects(screen) {
            if time >= nextGlance {
                let index = variation.next(count: settings.targetHeightsFromTop.count)
                height = settings.targetHeightsFromTop[index]
                previousDirection = direction
                transitionStart = time
                nextGlance = time + settings.transitionDuration + Double.random(in: settings.minimumPause...settings.maximumPause)
            }
            // Recompute in points when the panel changes display or the display is resized.
            let point = CGPoint(x: screen.midX, y: screen.maxY - height * screen.height)
            target = .screen(point)
            let goal = Self.direction(to: point, from: eyes, width: screen.width / 2, height: screen.height / 2)
            let mix = Float(CompanionPointer.smoothstep((time - transitionStart) / settings.transitionDuration))
            direction = previousDirection + (goal - previousDirection) * mix
        } else {
            target = .neutral
            nextGlance = -.infinity
            direction = .zero
        }
        if pointer == nil { lastPointer = nil; lastMovement = -.infinity }
        return direction
    }

    private mutating func nearby(_ point: CGPoint, at time: TimeInterval, frame: CGRect, screen: CGRect) -> Bool {
        let settings = Settings.current
        if let previous = lastPointer, hypot(point.x - previous.x, point.y - previous.y) >= 1 {
            lastMovement = time
            lastPointer = point
        } else if lastPointer == nil {
            lastPointer = point
        }
        guard time - lastMovement < settings.stationaryAfter, !frame.isEmpty,
              screen.contains(point) || frame.contains(point) else { return false }
        // Measure from the edge so a tall character can notice the pointer near its head or feet.
        let dx = max(0, abs(point.x - frame.midX) - frame.width / 2)
        let dy = max(0, abs(point.y - frame.midY) - frame.height / 2)
        let margin = min(settings.maximumMargin, max(settings.minimumMargin, min(frame.width, frame.height) * settings.nearbyMargin))
        var reach = margin
        if case .cursor = target { reach += settings.exitPadding }
        return hypot(dx, dy) <= reach
    }

    private static func direction(to point: CGPoint, from eyes: CGPoint, width: CGFloat, height: CGFloat) -> SIMD2<Float> {
        SIMD2(Float(tanh((point.x - eyes.x) / width)), Float(tanh((point.y - eyes.y) / height)))
    }
}
