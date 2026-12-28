import Foundation

@MainActor
struct LiveCharacterAnimation {
    private let character: LiveCharacter
    private let physics: PuppetPhysics?
    private var time = 0.0
    private var idleProgress: Double?
    private var idleIndex = 0
    private var idleTime = 0.0
    private var gestures: [CompanionPhase: MotionPlayback] = [:]
    private var attention: Float = 0
    private var emphasis: Float = 0
    private var speakingTime = 0.0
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
        let response = Float(1 - exp(-step * 9))
        weights += (target - weights) * response
        attention += ((phase == .attention ? 1 : 0) - attention) * response
        gaze += ((reduceMotion ? .zero : cursor) - gaze) * Float(1 - exp(-step * 8))
        let speaking = phase == .speaking
        let amplitude = speaking && level.isFinite ? Float(min(1, max(0, level))) : 0
        // The jaw follows syllables, while the head follows much slower phrase accents.
        mouth += (amplitude - mouth) * Float(1 - exp(-step * (amplitude > mouth ? 21 : 16)))
        emphasis += (amplitude - emphasis) * Float(1 - exp(-step * (amplitude > emphasis ? 5 : 3)))
        if speaking { speakingTime += step }
        else if emphasis < 0.01 { speakingTime = 0 }
        let lipSyncTarget: Float = speaking ? 1 : 0
        lipSyncWeight += (lipSyncTarget - lipSyncWeight) * Float(1 - exp(-step * (speaking ? 30 : 10)))

        let rig = character.rig
        var pose = rig.defaults
        let ambient = reduceMotion ? 0 : poseEase(nextIdle)
        if ambient > 0, let idle = character.motions[.idle], !idle.isEmpty {
            idleTime += step
            if idleTime >= idle[idleIndex].duration {
                idleTime.formTruncatingRemainder(dividingBy: idle[idleIndex].duration)
                idleIndex = (idleIndex + 1) % idle.count
            }
            let clip = idle[idleIndex]
            if idle.count == 1 {
                clip.apply(at: idleTime, weight: ambient, looping: true, to: &pose)
            } else {
                // Both sides of a change of idle variant fade through the same neutral pose.
                let fade = min(0.35, clip.duration / 2)
                let edge = min(idleTime, clip.duration - idleTime)
                clip.apply(at: idleTime, weight: ambient * poseEase(edge / fade), to: &pose)
            }
        }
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
        let accent = emphasis * movement
        let phrase = Float(speakingTime)
        let nod = sin(phrase * 4.1 + 0.65 * sin(phrase * 1.8))
        let tilt = sin(phrase * 1.7)
        let sway = sin(t * 0.71) * sin(t * 1.17)
        let curious = movement * attention
        let glance = ambient * (1 - thinking) * (1 - listening) * max(0, sin(t * 0.86) - 0.72)
        offset("ParamAngleX", 19 * gaze.x + 2.1 * ambient * sin(t * 0.83) - 6 * movement * thinking + 5 * curious)
        offset("ParamAngleY", 15 * gaze.y + 1.8 * ambient * sin(t * 0.91) + movement * (8 * thinking + 5 * listening)
            - accent * (1.7 + 3.5 * nod) + movement * listening * 2.2 * sway + 4 * curious)
        offset("ParamAngleZ", 2.6 * ambient * sin(t * 0.51) + movement * (12 * listening - 8 * thinking - 6 * happy)
            + 4.5 * accent * tilt + 2 * movement * thinking * sway - 9 * curious)
        offset("ParamBodyAngleX", 4 * gaze.x + 1.6 * ambient * sin(t * 0.54) + 2.5 * accent * tilt)
        offset("ParamBodyAngleY", -1.6 * accent * nod)
        offset("ParamBodyAngleZ", 1.2 * ambient * sin(t * 0.43) + 2.5 * movement * listening)
        offset("ParamEyeBallX", gaze.x * (0.93 - 0.41 * thinking) - movement * thinkingGlance + glance * sin(t * 0.44))
        offset("ParamEyeBallY", gaze.y * (0.93 - 0.41 * thinking) + movement * 0.47 * thinking)
        offset("ParamBreath", ambient * (1 - cos(t * 1.56)) * 0.32)
        offset("ParamBrowLY", 0.30 * listening + 0.35 * thinking + 0.5 * attention + accent * (0.18 + 0.14 * nod))
        offset("ParamBrowRY", 0.48 * listening - 0.20 * thinking + 0.3 * attention + accent * (0.17 + 0.12 * nod))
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
            gestures.removeAll(keepingCapacity: true)
        } else {
            // Fixed layer order keeps cross-fades deterministic even when speech interrupts a gesture.
            for action: CompanionPhase in [.happy, .attention, .thinking, .listening, .speaking] {
                guard let choices = character.motions[action], !choices.isEmpty,
                      phase == action || gestures[action]?.playing == true else { continue }
                gestures[action, default: MotionPlayback()].apply(choices, step: step, active: phase == action,
                                                                  once: action == .happy, to: &pose)
            }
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

    private var index = 0
    private(set) var playing = false

    mutating func apply(_ choices: [MotionClip], step: Double, active: Bool, once: Bool,
                        to pose: inout [String: Float]) {
        let clip = choices[index]
        let looping = !once && clip.loops
        let fade = min(Self.fade, clip.duration / 2)
        if active {
            playing = true
            elapsed += step
            progress = min(1, progress + step / fade)
        } else {
            progress = max(0, progress - step / fade)
            if progress == 0 || (!looping && elapsed >= clip.duration) {
                playing = false
                elapsed = 0
                progress = 0
                index = (index + 1) % choices.count
                return
            }
        }
        let ending = looping ? 1 : poseEase((clip.duration - elapsed) / fade)
        clip.apply(at: elapsed, weight: poseEase(progress) * ending, looping: looping, to: &pose)
    }
}
