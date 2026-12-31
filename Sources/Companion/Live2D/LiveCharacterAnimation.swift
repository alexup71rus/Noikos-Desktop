import Foundation

@MainActor
struct LiveCharacterAnimation {
    private let character: LiveCharacter
    private let physics: PuppetPhysics?
    private var time = 0.0
    private var idleProgress: Double?
    private var idleMotion = LiveEventTrack<MotionClip>()
    private var idleExpression = LiveEventTrack<ExpressionClip>()
    private var eventMotion = LiveEventTrack<MotionClip>()
    private var eventExpression = LiveEventTrack<ExpressionClip>()
    private var emojiMotion = LiveEventTrack<MotionClip>()
    private var emojiExpression = LiveEventTrack<ExpressionClip>()
    private var sadness: Float = 0
    private var dance: Float = 0
    private var attention: Float = 0
    private var emphasis: Float = 0
    private var speakingTime = 0.0
    private var weights = SIMD3<Float>.zero
    private var gaze = SIMD2<Float>.zero
    private var gazeWeight: Float = 0
    private var opposingNodWeight: Float = 0
    private var mouth: Float = 0
    private var lipSyncWeight: Float = 0
    private var physicsWasActive = false
    private var lastPlaybackPose: [String: Float]?
    private var playbackOrigin: [String: Float]?
    private var playbackStart: TimeInterval?
    private var playbackTime = 0.0

    init(character: LiveCharacter) {
        self.character = character
        physics = character.makePhysics()
    }

    mutating func parameters(delta: Double, phase: CompanionPhase, level: Double,
                             cursor: SIMD2<Float>?, reduceMotion: Bool, animateIdle: Bool = true,
                             physicsStrength: Float = 1, playback: CompanionPlayback? = nil,
                             eventRevision: UInt64 = 0, event: CompanionEvent? = nil,
                             speechActive: Bool = false) -> [String: Float] {
        let event = event ?? CompanionEvent(phase)
        let step = min(0.085, max(0, delta.isFinite ? delta : 0))
        time += step
        let idleTarget = animateIdle ? 1.0 : 0.0
        let previousIdle = idleProgress ?? idleTarget
        let nextIdle = animateIdle ? min(1, previousIdle + step / liveEventFade)
                                   : max(0, previousIdle - step / liveEventFade)
        idleProgress = nextIdle
        let target = SIMD3<Float>(phase == .listening ? 1 : 0, phase == .thinking ? 1 : 0, (phase == .happy || phase == .dance) ? 1 : 0)
        let response = Float(1 - exp(-step * 9))
        weights += (target - weights) * response
        attention += ((phase == .attention ? 1 : 0) - attention) * response
        let gazeBlend = Float(1 - exp(-step * 8))
        // A nil target leaves the idle clip in charge. A zero vector deliberately looks straight ahead.
        let looping = playback?.loops == true
        let direction = reduceMotion || (playback != nil && !looping) ? nil : cursor
        gaze += ((direction ?? .zero) - gaze) * gazeBlend
        gazeWeight += ((direction == nil ? 0 : 1) - gazeWeight) * gazeBlend
        sadness += ((phase == .sad ? 1 : 0) - sadness) * response
        dance += ((phase == .dance ? 1 : 0) - dance) * response
        let speaking = event == .speaking || phase == .speaking || speechActive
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
        if reduceMotion {
            idleMotion.clear()
        } else if ambient > 0 {
            let choices = !looping && (event == .idle || character.idleMotionIsAmbient) ? character.motionChoices(for: .idle) : nil
            let single = choices?.clips.count == 1
            idleMotion.apply(choices, event: .idle, step: step, cycle: single ? nil : { $0.duration }, to: &pose) {
                clip, elapsed, pose in
                clip.apply(at: elapsed, weight: ambient, looping: single, to: &pose)
            }
        }
        // Idle expressions share the resting pose with idle motion. Their
        // fade must stay underneath the gaze even when a gesture takes over.
        let resting = !looping && animateIdle && event == .idle ? character.expressionChoices(for: .idle) : nil
        idleExpression.apply(resting, event: .idle, step: step, to: &pose) { clip, _, target in
            clip.apply(to: &target)
        }
        func softenIdle(_ id: String, by amount: Float) {
            guard let baseline = rig.defaults[id], let current = pose[id] else { return }
            pose[id] = current + (baseline - current) * amount * gazeWeight
        }
        if gazeWeight > 0.001 {
            softenIdle("ParamEyeBallX", by: 1)
            softenIdle("ParamEyeBallY", by: 1)
            let turn = min(0.65, max(abs(gaze.x), abs(gaze.y)))
            softenIdle("ParamAngleX", by: turn)
            softenIdle("ParamAngleY", by: turn)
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
        let danceSway = movement * dance * sin(t * 11)
        let glance = ambient * (1 - gazeWeight) * (1 - thinking) * (1 - listening) * max(0, sin(t * 0.86) - 0.72)
        let pitch = 15 * gaze.y
        offset("ParamAngleY", 1.8 * ambient * sin(t * 0.91))
        if let baseline = rig.defaults["ParamAngleY"], let current = pose["ParamAngleY"] {
            // Fade out only the part of an opposing idle nod that would
            // cancel most of the intended pitch. Keep co-directed motion.
            let opposed = direction != nil && abs(pitch) > 0.1 && (current - baseline) * pitch < 0
            opposingNodWeight += ((opposed ? 1 : 0) - opposingNodWeight) * gazeBlend
            let limit = abs(pitch) * 0.5
            let limited = min(baseline + limit, max(baseline - limit, current))
            pose["ParamAngleY"] = current + (limited - current) * opposingNodWeight
        }
        offset("ParamAngleX", 19 * gaze.x + 2.1 * ambient * sin(t * 0.83) - 6 * movement * thinking + 5 * curious)
        offset("ParamAngleY", pitch + movement * (8 * thinking + 5 * listening)
            - accent * (1.7 + 3.5 * nod) + movement * listening * 2.2 * sway + 4 * curious - 8 * movement * sadness)
        offset("ParamAngleZ", 2.6 * ambient * sin(t * 0.51) + movement * (12 * listening - 8 * thinking - 6 * happy)
            + 4.5 * accent * tilt + 2 * movement * thinking * sway - 9 * curious + 11 * danceSway)
        offset("ParamBodyAngleX", 4 * gaze.x + 1.6 * ambient * sin(t * 0.54) + 2.5 * accent * tilt)
        offset("ParamBodyAngleY", -1.6 * accent * nod)
        offset("ParamBodyAngleZ", 1.2 * ambient * sin(t * 0.43) + 2.5 * movement * listening + 7 * danceSway)
        offset("ParamEyeBallX", gaze.x * (0.93 - 0.41 * thinking) - movement * thinkingGlance + glance * sin(t * 0.44))
        offset("ParamEyeBallY", gaze.y * (0.93 - 0.41 * thinking) + movement * 0.47 * thinking)
        offset("ParamBreath", ambient * (1 - cos(t * 1.56)) * 0.32)
        offset("ParamBrowLY", 0.30 * listening + 0.35 * thinking + 0.5 * attention + accent * (0.18 + 0.14 * nod))
        offset("ParamBrowRY", 0.48 * listening - 0.20 * thinking + 0.3 * attention + accent * (0.17 + 0.12 * nod))
        offset("ParamBrowLAngle", 0.45 * sadness)
        offset("ParamBrowRAngle", 0.45 * sadness)
        offset("ParamMouthForm", 0.75 * happy - 0.65 * sadness)
        offset("ParamEyeLSmile", 0.85 * happy)
        offset("ParamEyeRSmile", 0.85 * happy)
        offset("ParamCheek", 0.55 * happy)

        // Keep authored speech and its playback clock underneath an emoji reaction.
        let primary = event.isReplyEmotion ? (speechActive ? CompanionEvent.speaking : .idle) : event
        let primaryOneShot = primary == .happy || primary == .click
        let activation = primaryOneShot ? eventRevision : 0
        let emoji = event.isReplyEmotion ? event : nil
        let expressions = primary == .idle ? nil : character.expressionChoices(for: primary)
        eventExpression.apply(expressions, event: primary, activation: activation, step: step, to: &pose) {
            clip, elapsed, target in
            Self.applyExpression(clip, elapsed: elapsed, oneShot: primaryOneShot, to: &target)
        }
        let emojiExpressions = emoji.flatMap { character.expressionChoices(for: $0) }
        emojiExpression.apply(emojiExpressions, event: emoji ?? .idle,
                              activation: eventRevision, step: step, to: &pose) { clip, elapsed, target in
            Self.applyExpression(clip, elapsed: elapsed, oneShot: true, to: &target)
        }
        if reduceMotion {
            eventMotion.clear()
            emojiMotion.clear()
        } else {
            let choices = primary == .idle ? nil : character.motionChoices(for: primary)
            eventMotion.apply(choices, event: primary, activation: activation, step: step, to: &pose) {
                clip, elapsed, target in
                Self.applyMotion(clip, elapsed: elapsed, oneShot: primaryOneShot, to: &target)
            }
            let emojiMotions = emoji.flatMap { character.motionChoices(for: $0) }
            emojiMotion.apply(emojiMotions, event: emoji ?? .idle,
                             activation: eventRevision, step: step, to: &pose) { clip, elapsed, target in
                Self.applyMotion(clip, elapsed: elapsed, oneShot: true, to: &target)
            }
        }
        // A desktop action owns its authored curves, but speech can still move the mouth.
        if playback != nil || lastPlaybackPose != nil {
            applyPlayback(playback, delta: step, to: &pose)
        }
        let lids = (1 - 0.22 * thinking - 0.30 * happy - 0.14 * sadness) * (1 - ambient * (1 - Self.blink(at: time)))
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
        // Alternative parts such as hands must switch together, even across a cross-fade.
        for id in character.discreteIDs {
            guard let value = pose[id], let range = rig.ranges[id] else { continue }
            pose[id] = value < (range.lowerBound + range.upperBound) / 2 ? range.lowerBound : range.upperBound
        }
        return pose
    }

    private static func applyExpression(_ clip: ExpressionClip, elapsed: Double, oneShot: Bool,
                                        to target: inout [String: Float]) {
        let fadeOut = LiveCharacter.reactionExpressionDuration - elapsed
        guard !oneShot || fadeOut > 0 else { return }
        if oneShot && fadeOut < liveEventFade {
            let base = target
            clip.apply(to: &target)
            for (id, value) in base {
                target[id] = value + (target[id, default: value] - value) * poseEase(fadeOut / liveEventFade)
            }
        } else {
            clip.apply(to: &target)
        }
    }

    private static func applyMotion(_ clip: MotionClip, elapsed: Double, oneShot: Bool,
                                    to target: inout [String: Float]) {
        let looping = !oneShot && clip.loops
        let fade = clip.fadeOut ?? min(liveEventFade, clip.duration / 2)
        guard looping || elapsed < clip.duration else { return }
        let weight: Float = looping || fade == 0 ? 1 : poseEase((clip.duration - elapsed) / fade)
        clip.apply(at: elapsed, weight: weight, looping: looping, to: &target)
    }

    // Keep the last visible pose when a second selection interrupts the first.
    // Gallery previews play once. A desktop loop ignores the file's one-shot flag.
    private mutating func applyPlayback(_ playback: CompanionPlayback?, delta: Double, to pose: inout [String: Float]) {
        if playbackStart != playback?.start {
            playbackStart = playback?.start
            playbackOrigin = lastPlaybackPose ?? character.rig.defaults
            playbackTime = 0
        }
        playbackTime += delta
        let looping = playback?.loops == true
        switch playback?.content {
        case .motion(let clip):
            if !looping { pose = character.rig.defaults }
            clip.apply(at: looping ? playbackTime : playback?.elapsed ?? 0, weight: 1, looping: looping, to: &pose)
        case .expression(let clip):
            if !looping { pose = character.rig.defaults }
            clip.apply(to: &pose)
        default: break
        }
        if let origin = playbackOrigin {
            let fade: TimeInterval
            if case .motion(let clip) = playback?.content {
                fade = clip.fadeIn ?? min(0.16, clip.duration / 3)
            } else {
                fade = 0.16
            }
            let weight = fade == 0 ? 1 : poseEase(playbackTime / fade)
            for (id, value) in origin {
                guard let target = pose[id] else { continue }
                pose[id] = value + (target - value) * weight
            }
            if weight >= 1 { playbackOrigin = nil }
        }
        lastPlaybackPose = playback != nil || playbackOrigin != nil ? pose : nil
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

private let liveEventFade = 0.18

private struct LiveEventTrack<Clip> {
    private struct Request: Equatable {
        let event: CompanionEvent
        let activation: UInt64
        let choices: UUID?
    }

    private struct History {
        let revision: UUID
        var variation = CompanionVariation()
    }

    private var request: Request?
    private var history: [CompanionEvent: History] = [:]
    private var selected: Clip?
    private var elapsed = 0.0
    private var transition = liveEventFade
    private var fadeDuration = liveEventFade
    private var offsets: [String: Float] = [:]
    private var transitionOrigin: [String: Float] = [:]

    mutating func clear() {
        request = nil
        selected = nil
        offsets.removeAll(keepingCapacity: true)
        transitionOrigin.removeAll(keepingCapacity: true)
    }

    mutating func apply(_ choices: LiveAnimationChoices<Clip>?, event: CompanionEvent, activation: UInt64 = 0,
                        step: Double, cycle: ((Clip) -> TimeInterval)? = nil, to pose: inout [String: Float],
                        sample: (Clip, TimeInterval, inout [String: Float]) -> Void) {
        let next = Request(event: event, activation: activation, choices: choices?.revision)
        let cycleEnded = selected.map { clip in cycle.map { elapsed >= $0(clip) } ?? false } ?? false
        if request != next || cycleEnded {
            let outgoing = (selected as? MotionClip)?.fadeOut
            request = next
            transition = 0
            transitionOrigin = offsets
            elapsed = 0
            selected = nil
            if let choices {
                var previous = history[event] ?? History(revision: choices.revision)
                if previous.revision != choices.revision { previous = History(revision: choices.revision) }
                selected = choices.clips[previous.variation.next(count: choices.clips.count)]
                history[event] = previous
            }
            fadeDuration = (selected as? MotionClip)?.fadeIn ?? outgoing ?? liveEventFade
        }
        guard selected != nil || !transitionOrigin.isEmpty else { return }
        elapsed += step
        transition += step
        let weight = fadeDuration == 0 ? 1 : poseEase(transition / fadeDuration)
        var target = pose
        if let selected { sample(selected, elapsed, &target) }
        offsets.removeAll(keepingCapacity: true)
        for (id, baseline) in pose {
            let from = transitionOrigin[id, default: 0]
            let to = target[id, default: baseline] - baseline
            let offset = from + (to - from) * weight
            if offset != 0 { offsets[id] = offset }
        }
        if weight >= 1 { transitionOrigin.removeAll(keepingCapacity: true) }
        for (id, offset) in offsets { pose[id, default: 0] += offset }
    }
}

extension LiveCharacter {
    func canAnimate(_ phase: CompanionPhase) -> Bool {
        let parameters: [String]
        switch phase {
        case .ready: return false
        case .idle:
            if !blinkIDs.isEmpty { return true }
            parameters = ["ParamBreath", "ParamAngleX", "ParamAngleY", "ParamAngleZ", "ParamBodyAngleX", "ParamBodyAngleZ", "ParamEyeBallX"]
        case .speaking:
            if !lipSyncIDs.isEmpty { return true }
            parameters = ["ParamAngleY", "ParamAngleZ", "ParamBodyAngleX", "ParamBodyAngleY", "ParamBrowLY", "ParamBrowRY"]
        case .listening:
            parameters = ["ParamAngleY", "ParamAngleZ", "ParamBodyAngleZ", "ParamEyeBallY", "ParamBrowLY", "ParamBrowRY"]
        case .thinking:
            if !blinkIDs.isEmpty { return true }
            parameters = ["ParamAngleX", "ParamAngleY", "ParamAngleZ", "ParamEyeBallX", "ParamEyeBallY", "ParamBrowLY", "ParamBrowRY"]
        case .attention:
            parameters = ["ParamAngleX", "ParamAngleY", "ParamAngleZ", "ParamBrowLY", "ParamBrowRY"]
        case .happy:
            if !blinkIDs.isEmpty { return true }
            parameters = ["ParamAngleZ", "ParamMouthForm", "ParamEyeLSmile", "ParamEyeRSmile", "ParamCheek"]
        case .dance:
            parameters = ["ParamAngleZ", "ParamBodyAngleZ"]
        case .sad:
            if !blinkIDs.isEmpty { return true }
            parameters = ["ParamAngleY", "ParamBrowLAngle", "ParamBrowRAngle", "ParamMouthForm"]
        }
        return parameters.contains { rig.defaults[$0] != nil }
    }
}
