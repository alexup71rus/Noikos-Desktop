import Foundation

@MainActor
struct LiveCharacterAnimation {
    private let character: LiveCharacter
    private let physics: PuppetPhysics?
    private var time = 0.0
    private var phaseTime = 0.0
    private var previousPhase = CompanionPhase.idle
    private var weights = SIMD3<Float>.zero
    private var gaze = SIMD2<Float>.zero
    private var mouth: Float = 0
    private var physicsWasActive = false

    init(character: LiveCharacter) {
        self.character = character
        physics = character.makePhysics()
    }

    mutating func parameters(delta: Double, phase: CompanionPhase, level: Double,
                             cursor: SIMD2<Float>, reduceMotion: Bool, animateIdle: Bool = true,
                             physicsStrength: Float = 1) -> [String: Float] {
        let step = min(0.085, max(0, delta.isFinite ? delta : 0))
        time += step
        if phase != previousPhase {
            phaseTime = 0
            previousPhase = phase
        }
        phaseTime += step
        let target = SIMD3<Float>(phase == .listening ? 1 : 0, phase == .thinking ? 1 : 0, phase == .happy ? 1 : 0)
        weights += (target - weights) * Float(1 - exp(-step * 9))
        gaze += ((reduceMotion ? .zero : cursor) - gaze) * Float(1 - exp(-step * 8))
        let amplitude = phase == .speaking && level.isFinite ? Float(min(1, max(0, level))) : 0
        mouth += (amplitude - mouth) * Float(1 - exp(-step * (amplitude > mouth ? 28 : 19)))

        let rig = character.rig
        var pose = rig.defaults
        if animateIdle, !reduceMotion, let idle = character.idleMotion, idle.duration > 0.001 {
            idle.apply(at: time.truncatingRemainder(dividingBy: idle.duration), to: &pose)
        }
        func offset(_ id: String, _ amount: Float) {
            guard let baseline = pose[id] else { return }
            pose[id] = baseline + amount
        }
        let t = animateIdle || phase != .idle ? Float(time.truncatingRemainder(dividingBy: 4096)) : 0
        let listening = weights.x
        let thinking = weights.y
        let happy = weights.z
        let movement: Float = reduceMotion ? 0 : 1
        let thinkingGlance = thinking * (0.25 + 0.08 * sin(t * 1.7))
        let emphasis = mouth * (1.3 + sin(t * 4)) * movement
        offset("ParamAngleX", 19 * gaze.x + movement * (2.1 * sin(t * 0.83) - 6 * thinking))
        offset("ParamAngleY", 15 * gaze.y + movement * (1.8 * sin(t * 0.91) + 8 * thinking + 5 * listening) - emphasis)
        offset("ParamAngleZ", movement * (2.6 * sin(t * 0.51) + 12 * listening - 8 * thinking - 6 * happy))
        offset("ParamBodyAngleX", 4 * gaze.x + movement * 1.6 * sin(t * 0.54))
        offset("ParamBodyAngleZ", movement * (1.2 * sin(t * 0.43) + 2.5 * listening))
        offset("ParamEyeBallX", gaze.x * (0.93 - 0.41 * thinking) - movement * thinkingGlance)
        offset("ParamEyeBallY", gaze.y * (0.93 - 0.41 * thinking) + movement * 0.47 * thinking)
        offset("ParamBreath", movement * (1 - cos(t * 1.56)) * 0.32)
        offset("ParamBrowLY", 0.30 * listening + 0.35 * thinking)
        offset("ParamBrowRY", 0.48 * listening - 0.20 * thinking)
        offset("ParamMouthForm", 0.75 * happy)
        offset("ParamEyeLSmile", 0.85 * happy)
        offset("ParamEyeRSmile", 0.85 * happy)
        offset("ParamCheek", 0.55 * happy)

        if phase == .happy, happy > 0, let expression = character.happyExpression {
            var expressionPose = pose
            expression.apply(to: &expressionPose)
            for (id, value) in expressionPose {
                guard let baseline = pose[id] else { continue }
                pose[id] = baseline + (value - baseline) * happy
            }
        }
        let playingHappy = !reduceMotion && phase == .happy && phaseTime < (character.happyMotion?.duration ?? 0)
        if playingHappy { character.happyMotion?.apply(at: phaseTime, to: &pose) }
        let lids = (1 - 0.22 * thinking - 0.30 * happy) * (reduceMotion || !animateIdle ? 1 : Self.blink(at: time))
        for id in character.blinkIDs {
            guard let range = rig.ranges[id], let open = pose[id] else { continue }
            pose[id] = range.lowerBound + (open - range.lowerBound) * lids
        }
        if !playingHappy {
            for id in character.lipSyncIDs {
                guard let range = rig.ranges[id], let baseline = rig.defaults[id] else { continue }
                pose[id] = baseline + (range.upperBound - baseline) * mouth
            }
        }
        if let physics {
            let active = !reduceMotion && physicsStrength.isFinite && physicsStrength > 0
            if active {
                physics.apply(delta: step, parameters: &pose, ranges: rig.ranges, strength: physicsStrength)
            } else if physicsWasActive {
                physics.reset()
            }
            physicsWasActive = active
        }
        return pose
    }

    private static let blinkTimes = [2.4, 5.2, 8.7, 9.0, 13.4, 17.1, 21.3, 25.9]

    private static func blink(at time: Double) -> Float {
        let progress = time.truncatingRemainder(dividingBy: 27)
        guard let blink = blinkTimes.first(where: { (progress - 0.14...progress + 0.065).contains($0) }) else {
            return 1
        }
        return 1 - eased((progress - blink + 0.065) / 0.065) * (1 - eased((progress - blink - 0.025) / 0.115))
    }

    private static func eased(_ progress: Double) -> Float {
        let value = Float(min(1, max(0, progress)))
        return value * value * (3 - 2 * value)
    }
}
