import Foundation

struct CloudPointer {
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
        let reach = 1.35 / sqrt(1 + 1.8 * distance * distance)
        x = dx * reach * influence
        y = dy * reach * influence
        hover = 1 - Self.smoothstep((distance - 0.65) / 0.42)
    }

    static func smoothstep(_ amount: Double) -> Double {
        let clamped = min(1, max(0, amount))
        return clamped * clamped * (3 - 2 * clamped)
    }
}

struct CloudPose {
    var pointer = CloudPointer.neutral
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

    mutating func approachPhase(_ target: CloudPose, _ fraction: Double) {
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
final class GemCloudMotion {
    private var lastFrame: TimeInterval?
    private var pose = CloudPose()
    private var phaseResponse = CloudPose()

    func advance(time: TimeInterval, phase: CompanionPhase, level: Double, pointer: CloudPointer,
                 speechActive: Bool = false) -> CloudPose {
        let delta = min(1.0 / 15, max(0, lastFrame.map { time - $0 } ?? 0))
        lastFrame = time
        let target = CloudPose(phase: phase, speechActive: speechActive)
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
        phaseResponse.approachPhase(target, phaseBlend)
        pose.approachPhase(phaseResponse, phaseBlend)
        pose.sound = approach(pose.sound, sound, soundBlend)
        return pose
    }

    func reset() {
        lastFrame = nil
        pose = CloudPose()
        phaseResponse = CloudPose()
    }

    private func blend(_ delta: TimeInterval, duration: TimeInterval) -> Double {
        1 - exp(-delta / duration)
    }

}

private func approach(_ value: Double, _ target: Double, _ fraction: Double) -> Double {
    let next = value + (target - value) * fraction
    return abs(target - next) < 0.0005 ? target : next
}
