import Foundation

@MainActor
struct LiveCharacterAnimation {
    private let character: LiveCharacter
    private let physics: PuppetPhysics?
    private var time = 0.0
    private var idleProgress: Double?
    private var happyMotion = MotionPlayback()
    private var speakingMotion = MotionPlayback()
    private var weights = SIMD3<Float>.zero
    private var gaze = SIMD2<Float>.zero
    private var mouth: Float = 0
    private var lipSyncWeight: Float = 0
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
        let idleTarget = animateIdle ? 1.0 : 0.0
        let previousIdle = idleProgress ?? idleTarget
        let nextIdle = animateIdle ? min(1, previousIdle + step / MotionPlayback.fade)
                                   : max(0, previousIdle - step / MotionPlayback.fade)
        idleProgress = nextIdle
        let target = SIMD3<Float>(phase == .listening ? 1 : 0, phase == .thinking ? 1 : 0, phase == .happy ? 1 : 0)
        weights += (target - weights) * Float(1 - exp(-step * 9))
        gaze += ((reduceMotion ? .zero : cursor) - gaze) * Float(1 - exp(-step * 8))
        let speaking = phase == .speaking
        let amplitude = speaking && level.isFinite ? Float(min(1, max(0, level))) : 0
        mouth += (amplitude - mouth) * Float(1 - exp(-step * (amplitude > mouth ? 28 : 19)))
        let lipSyncTarget: Float = speaking ? 1 : 0
        lipSyncWeight += (lipSyncTarget - lipSyncWeight) * Float(1 - exp(-step * (speaking ? 30 : 10)))

        let rig = character.rig
        var pose = rig.defaults
        let ambient = reduceMotion ? 0 : poseEase(nextIdle)
        character.idleMotion?.apply(at: time, weight: ambient, looping: true, to: &pose)
        func offset(_ id: String, _ amount: Float) {
            guard let baseline = pose[id] else { return }
            pose[id] = baseline + amount
        }
        let t = Float(time.truncatingRemainder(dividingBy: 4096))
        let listening = weights.x
        let thinking = weights.y
        let happy = weights.z
        let movement: Float = reduceMotion ? 0 : 1
        let thinkingGlance = thinking * (0.25 + 0.08 * sin(t * 1.7))
        let emphasis = mouth * movement
        offset("ParamAngleX", 19 * gaze.x + 2.1 * ambient * sin(t * 0.83) - 6 * movement * thinking)
        offset("ParamAngleY", 15 * gaze.y + 1.8 * ambient * sin(t * 0.91) + movement * (8 * thinking + 5 * listening)
            - emphasis * (3 + 2 * sin(t * 4)))
        offset("ParamAngleZ", 2.6 * ambient * sin(t * 0.51) + movement * (12 * listening - 8 * thinking - 6 * happy)
            + 2 * emphasis * sin(t * 2.2))
        offset("ParamBodyAngleX", 4 * gaze.x + 1.6 * ambient * sin(t * 0.54))
        offset("ParamBodyAngleZ", 1.2 * ambient * sin(t * 0.43) + 2.5 * movement * listening)
        offset("ParamEyeBallX", gaze.x * (0.93 - 0.41 * thinking) - movement * thinkingGlance)
        offset("ParamEyeBallY", gaze.y * (0.93 - 0.41 * thinking) + movement * 0.47 * thinking)
        offset("ParamBreath", ambient * (1 - cos(t * 1.56)) * 0.32)
        offset("ParamBrowLY", 0.30 * listening + 0.35 * thinking)
        offset("ParamBrowRY", 0.48 * listening - 0.20 * thinking)
        offset("ParamMouthForm", 0.75 * happy)
        offset("ParamEyeLSmile", 0.85 * happy)
        offset("ParamEyeRSmile", 0.85 * happy)
        offset("ParamCheek", 0.55 * happy)

        if happy > 0.001, let expression = character.happyExpression {
            var expressionPose = pose
            expression.apply(to: &expressionPose)
            for (id, value) in expressionPose {
                guard let baseline = pose[id] else { continue }
                pose[id] = baseline + (value - baseline) * happy
            }
        }
        if reduceMotion {
            happyMotion = MotionPlayback()
            speakingMotion = MotionPlayback()
        } else {
            happyMotion.apply(character.happyMotion, step: step, active: phase == .happy, to: &pose)
            speakingMotion.apply(character.speakingMotion, step: step, active: speaking,
                                 looping: character.speakingMotion?.loops == true, to: &pose)
        }
        let lids = (1 - 0.22 * thinking - 0.30 * happy) * (1 - ambient * (1 - Self.blink(at: time)))
        for id in character.blinkIDs {
            guard let range = rig.ranges[id], let open = pose[id] else { continue }
            pose[id] = range.lowerBound + (open - range.lowerBound) * lids
        }
        if lipSyncWeight > 0.001 {
            for id in character.lipSyncIDs {
                guard let range = rig.ranges[id], let neutral = rig.defaults[id], let authored = pose[id] else { continue }
                // Audio closes the jaw during pauses while leaving room for authored mouth movement.
                let clipOpening = max(0, min(range.upperBound, authored) - neutral)
                let opening = (range.upperBound - neutral + clipOpening * (1 - mouth)) * mouth
                pose[id] = authored + (neutral + opening - authored) * lipSyncWeight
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
        return 1 - poseEase((progress - blink + 0.065) / 0.065) * (1 - poseEase((progress - blink - 0.025) / 0.115))
    }
}

private struct MotionPlayback {
    static let fade = 0.18
    private var elapsed = 0.0
    private var progress = 0.0

    mutating func apply(_ clip: MotionClip?, step: Double, active: Bool, looping: Bool = false,
                        to pose: inout [String: Float]) {
        guard let clip else { return }
        let fade = min(Self.fade, clip.duration / 2)
        if active {
            elapsed += step
            progress = min(1, progress + step / fade)
        } else {
            progress = max(0, progress - step / fade)
            if progress == 0 || (!looping && elapsed >= clip.duration) {
                self = MotionPlayback()
                return
            }
        }
        let ending = looping ? 1 : poseEase((clip.duration - elapsed) / fade)
        clip.apply(at: elapsed, weight: poseEase(progress) * ending, looping: looping, to: &pose)
    }
}
