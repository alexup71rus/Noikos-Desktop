import Foundation

struct CompanionPointer {
    var x = 0.0
    var y = 0.0
    var hover = 0.0

    static let neutral = Self()

    init() {}

    init(location: CGPoint, frame: CGRect) {
        // Screen coordinates increase upwards, while the illustration increases downwards.
        let radius = max(1, min(frame.width, frame.height) * 0.48)
        let dx = (location.x - frame.midX) / radius
        let dy = (frame.midY - location.y) / radius
        let distance = hypot(dx, dy)
        let influence = 1 - Self.smoothstep((distance - 0.95) / 2.1)
        // Aim from the eyes, preserving the distance falloff from the panel centre.
        let across = location.x - (frame.minX + frame.width * 0.493)
        let down = frame.maxY - frame.height * 0.553 - location.y
        let fromEyes = max(1, hypot(across, down))
        let reach = tanh(fromEyes / (frame.width * 0.46 + 12)) / fromEyes * influence
        x = across * reach
        y = down * reach
        hover = 1 - Self.smoothstep((distance - 0.65) / 0.42)
    }

    static func smoothstep(_ amount: Double) -> Double {
        let clamped = min(1, max(0, amount))
        return clamped * clamped * (3 - 2 * clamped)
    }
}

struct CatPose {
    var pointer = CompanionPointer.neutral
    var elapsed = 0.0
    var ready = 0.0
    var listening = 0.0
    var thinking = 0.0
    var attention = 0.0
    var speaking = 0.0
    var happy = 0.0
    var dance = 0.0
    var sad = 0.0
    var sound = 0.0
    var eyeOpening = 1.0
    var gesture = CatGesture()

    init(phase: CompanionPhase = .idle, speechActive: Bool = false) {
        ready = phase == .ready ? 1 : 0
        listening = phase == .listening ? 1 : 0
        thinking = phase == .thinking ? 1 : 0
        attention = phase == .attention ? 1 : 0
        speaking = phase == .speaking || speechActive ? 1 : 0
        happy = phase == .happy || phase == .dance ? 1 : 0
        dance = phase == .dance ? 1 : 0
        sad = phase == .sad ? 1 : 0
    }

    mutating func approachPhase(_ target: CatPose, _ fraction: Double) {
        ready = approach(ready, target.ready, fraction)
        listening = approach(listening, target.listening, fraction)
        thinking = approach(thinking, target.thinking, fraction)
        attention = approach(attention, target.attention, fraction)
        speaking = approach(speaking, target.speaking, fraction)
        happy = approach(happy, target.happy, fraction)
        dance = approach(dance, target.dance, fraction)
        sad = approach(sad, target.sad, fraction)
    }
}

// The view owns this state for the lifetime of its timeline. Frames can advance without
// publishing pointer changes to SwiftUI or to the companion's settings observers.
final class CatMotion {
    private var lastFrame: TimeInterval?
    private var pose = CatPose()
    private var phaseResponse = CatPose()
    private var phaseStart = 0.0
    private var previousPhase: CompanionPhase?
    private var revision: UInt64 = 0
    private var clickSide = 1.0
    private var wasDragging = false
    private var droppedAt = -Double.infinity
    private var idle = CatIdle()
    private let blink = NoikosBlink()
    private var joints = CatJoints()

    func advance(time: TimeInterval, phase: CompanionPhase, level: Double, pointer: CompanionPointer,
                 speechActive: Bool = false, animateIdle: Bool = true, clicked: Bool = false,
                 dragging: Bool = false, revision: UInt64 = 0, loopDuration: TimeInterval? = nil) -> CatPose {
        let delta = min(1.0 / 15, max(0, lastFrame.map { time - $0 } ?? 0))
        lastFrame = time
        let targetPhase = CatPose(phase: clicked ? .idle : phase, speechActive: speechActive)
        let sound = level.isFinite ? min(1, max(0, level)) : 0
        let following = pointer.x != 0 || pointer.y != 0 || pointer.hover > 0
        let gazeBlend = blend(delta, duration: following ? 0.10 : 0.22)
        let hoverBlend = blend(delta, duration: 0.18)
        let phaseBlend = blend(delta, duration: 0.12)
        let soundBlend = blend(delta, duration: sound > pose.sound ? 0.075 : 0.20)

        pose.elapsed += delta
        pose.pointer.x = approach(pose.pointer.x, pointer.x, gazeBlend)
        pose.pointer.y = approach(pose.pointer.y, pointer.y, gazeBlend)
        pose.pointer.hover = approach(pose.pointer.hover, pointer.hover, hoverBlend)
        // A second stage softens the start and finish, including mid-transition retargeting.
        phaseResponse.approachPhase(targetPhase, phaseBlend)
        pose.approachPhase(phaseResponse, phaseBlend)
        pose.sound = approach(pose.sound, sound, soundBlend)

        if previousPhase != phase || self.revision != revision {
            if clicked { clickSide *= -1 }
            previousPhase = phase
            self.revision = revision
            phaseStart = pose.elapsed
        }
        if wasDragging && !dragging { droppedAt = pose.elapsed }
        wasDragging = dragging

        var target = CatGesture()
        if animateIdle {
            target = idle.sample(at: pose.elapsed, resting: phase == .idle && !dragging && pointer.hover < 0.1)
        }
        var age = pose.elapsed - phaseStart
        // Replay the short gestures, but keep the dance and thinking rhythms continuous.
        if let loopDuration, loopDuration > 0, phase == .happy || phase == .attention || phase == .listening {
            age = age.truncatingRemainder(dividingBy: loopDuration)
        }
        target.react(to: pose, phase: phase, age: age, clicked: clicked, side: clickSide,
                     dragging: dragging, dropped: pose.elapsed - droppedAt)
        pose.gesture = joints.follow(target, delta: delta)
        pose.eyeOpening = min(animateIdle ? blink.opening(at: pose.elapsed) : 1, 1 - pose.gesture.squint)
        return pose
    }

    func reset() {
        lastFrame = nil
        pose = CatPose()
        phaseResponse = CatPose()
        previousPhase = nil
        wasDragging = false
        droppedAt = -.infinity
        idle = CatIdle()
        blink.reset()
        joints = CatJoints()
    }

    private func blend(_ delta: TimeInterval, duration: TimeInterval) -> Double {
        1 - exp(-delta / duration)
    }
}

private func approach(_ value: Double, _ target: Double, _ fraction: Double) -> Double {
    let next = value + (target - value) * fraction
    return abs(target - next) < 0.0005 ? target : next
}

final class NoikosBlink {
    private static let close: TimeInterval = 0.088
    private static let hold: TimeInterval = 0.032
    private static let rise: TimeInterval = 0.144
    private static let duration = close + hold + rise
    private var start = -TimeInterval.infinity
    private var next = Double.random(in: 2.35...3.85)

    func opening(at elapsed: TimeInterval) -> Double {
        if elapsed >= next {
            start = elapsed
            next = elapsed + Double.random(in: 3.4...5.8)
        }
        return Self.opening(elapsed - start)
    }

    func reset() {
        start = -.infinity
        next = Double.random(in: 2.35...3.85)
    }

    static func opening(_ time: TimeInterval) -> Double {
        if time <= 0 || time >= duration { return 1 }
        if time < close { return 1 - CompanionPointer.smoothstep(time / close) }
        if time <= close + hold { return 0 }
        let riseProgress = (time - close - hold) / rise
        return 1 - pow(1 - riseProgress, 3) * (1 + 3 * riseProgress)
    }
}

// A soft attack, a hold and a release. Local time makes a second click start
// a fresh reaction even when the previous one hasn't finished yet.
private func beat(_ t: Double, _ start: Double, _ peak: Double, _ release: Double, _ end: Double) -> Double {
    CompanionPointer.smoothstep((t - start) / (peak - start))
        * (1 - CompanionPointer.smoothstep((t - release) / (end - release)))
}

struct CatGesture {
    // Translation in artwork pixels, angles in degrees. Compression is measured
    // from the resting height, with the bottom of the coat planted on landing.
    var lean = 0.0, lift = 0.0, tilt = 0.0, compression = 0.0
    var ear = 0.0, pupil = 0.0, squint = 0.0
    var breeze = CGPoint.zero
    var followThrough = CGPoint.zero
    var look = CGPoint.zero

    mutating func react(to pose: CatPose, phase: CompanionPhase, age t: Double, clicked: Bool, side: Double,
                        dragging: Bool, dropped: Double) {
        let gaze = pose.pointer
        let curious = gaze.hover
        let voice = pose.speaking * pose.sound
        let listen = pose.listening * pose.sound
        // The eyes get there first. The head follows with more weight when
        // something is close enough to inspect.
        lean += gaze.x * (11 + 42 * curious)
        tilt += gaze.x * (1.8 + 9 * curious) + 4 * curious
        lift -= gaze.y * (9 + 18 * curious)
        pupil += 0.33 * curious
        ear -= 8 * curious

        let perk = beat(t, 0, 0.17, 0.32, 0.67)
        let ponder = beat(t.truncatingRemainder(dividingBy: 5.2), 1.15, 1.47, 2.64, 3.14)
        let thinking = pose.thinking * (1 - curious)
        look.x += thinking * (1.18 * ponder - 0.56)
        look.y -= 0.68 * thinking
        tilt += thinking * (12 * ponder - 6)
        ear += thinking * (5 - 10 * ponder)
        tilt += pose.listening * (6 + 4 * perk) - 2.6 * listen
        ear -= 14 * pose.listening + 8 * listen
        lift += 10 * listen + 24 * voice + 16 * pose.attention * perk
        tilt += 3.8 * voice
        ear -= 8 * voice
        compression += 0.026 * (pose.speaking - voice)
        pupil += 0.23 * pose.attention + 0.12 * pose.listening
        ear -= pose.attention * (9 + 9 * perk)
        tilt -= 5 * pose.sad
        compression += 0.083 * pose.sad
        ear += 13 * pose.sad

        if dragging {
            tilt -= 8
            compression -= 0.025
            pupil += 0.3
            ear += 12
        } else {
            compression += 0.105 * beat(dropped, 0, 0.075, 0.115, 0.28)
        }

        if clicked {
            // Crouch, spring up, land and give the culprit a long look.
            let crouch = beat(t, -0.03, 0.06, 0.095, 0.18)
            let jump = beat(t, 0.115, 0.245, 0.27, 0.43)
            let land = beat(t, 0.35, 0.44, 0.48, 0.62)
            let stare = beat(t, 0.46, 0.72, 1.02, 1.47)
            compression += 0.126 * crouch + 0.094 * land - 0.029 * jump
            lift += 54 * jump
            tilt += side * (11 * jump - 12 * stare)
            lean += side * (32 * jump - 21 * stare)
            ear += 16 * crouch - 18 * jump + 10 * land
            // The leap briefly overrides the wider pupils from hovering.
            pupil = pupil * (1 - jump) - jump + 0.43 * stare
            squint += 0.95 * crouch
        } else if phase == .happy || phase == .dance {
            let bow = beat(t, 0, 0.115, 0.17, 0.35)
            let rise = beat(t, 0.17, 0.34, 0.43, 0.71)
            let grin = beat(t, 0.33, 0.57, 0.82, 1.33)
            let sway = sin(t * 9.6)
            let step = sway * pose.dance
            compression += 0.076 * bow + 0.045 * (1 - abs(sway)) * pose.dance - 0.018 * rise
            lift += 27 * rise + 32 * abs(step)
            tilt += 6 * grin + 12 * step
            lean += 39 * step
            ear += 8 * bow - 14 * rise + 9 * step
        }
    }
}

private struct CatIdle {
    private enum Habit: CaseIterable { case flick, sniff, drowse, peek }
    private var habit = Habit.flick
    private var start = 1.5
    private var side = 1.0

    mutating func sample(at time: Double, resting: Bool) -> CatGesture {
        var g = CatGesture()
        // The inhale is shorter than the exhale. Never let a periodic breath
        // turn into a repeating sequence of identical gestures.
        let breath = sin(1.86 * time + 0.31 * sin(0.73 * time))
        g.compression = 0.008 - 0.015 * breath
        let drift = 2.85 * time + 0.48 * sin(1.1 * time)
        g.breeze.x = 50 * sin(drift) + 10 * sin(5.2 * time)
        g.breeze.y = 42 * cos(drift) + 8 * sin(4.1 * time)
        guard resting else {
            start = max(start, time + 1.6)
            return g
        }
        g.tilt = 1.15 * sin(1.28 * time + 0.28 * breath)
        g.lean = 5 * sin(1.28 * time)
        let t = time - start
        guard t >= 0 else { return g }
        if t >= 2.4 {
            habit = Habit.allCases.filter { $0 != habit }.randomElement() ?? .flick
            side = Bool.random() ? 1 : -1
            start = time + .random(in: 3.2...7.2)
            return g
        }
        switch habit {
        case .flick:
            g.ear = -18 * beat(t, 0, 0.08, 0.105, 0.22) - 10 * beat(t, 0.29, 0.36, 0.38, 0.54)
            g.tilt += 5 * beat(t, 0.12, 0.36, 0.68, 1.28)
        case .sniff:
            let sniff = beat(t, 0, 0.1, 0.13, 0.25) + 0.8 * beat(t, 0.3, 0.39, 0.43, 0.59)
            g.lift = 24 * sniff
            g.pupil = 0.2 * sniff
            g.look.y = -0.62 * sniff
            g.tilt += side * 4 * sniff
        case .drowse:
            let nod = beat(t, 0, 0.96, 1.28, 1.49)
            g.compression += 0.062 * nod
            g.squint = 0.86 * nod
            g.tilt += side * 7 * nod
            g.ear = 10 * nod
            g.pupil = 0.3 * beat(t, 1.31, 1.48, 1.66, 2.18)
        case .peek:
            let peek = beat(t, 0, 0.32, 0.93, 1.6)
            g.look.x = side * beat(t, 0, 0.13, 0.83, 1.28)
            g.tilt += 9 * side * peek
            g.lean += 26 * side * peek
            g.ear = -10 * peek
        }
        return g
    }
}

// Closed-form damped spring. Each joint retains velocity across interruptions,
// including another click or the beginning of a voice reply at 15 fps.
private struct CatSpring {
    var position = 0.0
    private var velocity = 0.0

    mutating func follow(_ goal: Double, delta: Double, frequency: Double, decay: Double) -> Double {
        let offset = position - goal
        let speed = (velocity + decay * offset) / frequency
        let angle = frequency * delta
        let c = cos(angle), s = sin(angle)
        let envelope = exp(-decay * delta)
        let shifted = envelope * (offset * c + speed * s)
        velocity = envelope * frequency * (speed * c - offset * s) - decay * shifted
        position = goal + shifted
        return position
    }
}

private struct CatJoints {
    private var lean = CatSpring(), lift = CatSpring(), tilt = CatSpring()
    private var ear = CatSpring(), compression = CatSpring(), pupil = CatSpring()
    private var lookX = CatSpring(), lookY = CatSpring(), lids = CatSpring()
    private var breezeX = CatSpring(), breezeY = CatSpring()
    private var tipsX = CatSpring(), tipsY = CatSpring()

    mutating func follow(_ target: CatGesture, delta: Double) -> CatGesture {
        var g = target
        g.squint = min(1, max(0, lids.follow(target.squint, delta: delta, frequency: 40, decay: 38)))
        g.look.x = lookX.follow(target.look.x, delta: delta, frequency: 19, decay: 24)
        g.look.y = lookY.follow(target.look.y, delta: delta, frequency: 19, decay: 24)
        g.lean = lean.follow(target.lean, delta: delta, frequency: 13, decay: 12)
        g.lift = lift.follow(target.lift, delta: delta, frequency: 24, decay: 24)
        g.tilt = tilt.follow(target.tilt, delta: delta, frequency: 13, decay: 10)
        g.compression = compression.follow(target.compression, delta: delta, frequency: 29, decay: 25)
        g.pupil = pupil.follow(target.pupil, delta: delta, frequency: 16, decay: 17)
        g.ear = ear.follow(target.ear - 0.65 * (target.tilt - g.tilt), delta: delta, frequency: 24, decay: 16)
        g.breeze.x = breezeX.follow(target.breeze.x, delta: delta, frequency: 15, decay: 15)
        g.breeze.y = breezeY.follow(target.breeze.y, delta: delta, frequency: 15, decay: 15)
        // The tips trail the crown on turns and rebound after a landing.
        let crownX = g.lean + 8.5 * g.tilt
        let crownY = 870 * g.compression - g.lift
        let trailX = tipsX.follow(crownX, delta: delta, frequency: 17, decay: 11) - crownX
        let trailY = tipsY.follow(crownY, delta: delta, frequency: 21, decay: 14) - crownY
        g.followThrough = CGPoint(x: 45 * tanh(trailX / 80), y: 23 * tanh(trailY / 110))
        return g
    }
}
