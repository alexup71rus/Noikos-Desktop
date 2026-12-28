import SwiftUI

enum CompanionPhase: Equatable {
    case idle, ready, listening, thinking, attention, speaking, happy, dance, sad

    var accessibilityValue: String {
        switch self {
        case .idle, .happy, .dance, .sad: ""
        case .ready: "Готов к разговору"
        case .listening: "Слушает"
        case .thinking: "Готовит ответ"
        case .attention: "Ждёт подтверждения"
        case .speaking: "Говорит"
        }
    }
}

struct GemCloud: View {
    let phase: CompanionPhase
    var level: () -> Double = { 0 }
    var pointer: (() -> CloudPointer)? = nil
    var frameRate: CompanionFrameRate = .normal
    var animateIdle = true
    var previewing = false
    var speechActive = false
    var hitRegion: CompanionHitRegion? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = GemCloudMotion()
    @State private var settled = true

    var body: some View {
        let resting = phase == .idle && !animateIdle && pointer == nil
        let paused = (reduceMotion && !previewing) || (resting && settled)
        TimelineView(.animation(minimumInterval: frameRate.interval, paused: paused)) { _ in
            let pose = paused ? CloudPose(phase: phase) : motion.advance(
                time: ProcessInfo.processInfo.systemUptime, phase: phase, level: level(),
                pointer: pointer?() ?? .neutral, speechActive: speechActive)
            Canvas { context, size in
                let scale = min(size.width / 184, size.height / 184)
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.scaleBy(x: scale, y: scale)
                context.translateBy(x: -105, y: -92)
                paint(&context, pose: pose, size: size)
            }
        }
        .task(id: resting) {
            if resting && !settled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            settled = resting
        }
        .onChange(of: paused) { motion.reset() }
        .accessibilityLabel("Облако SuperGem")
        .accessibilityValue((speechActive ? CompanionPhase.speaking : phase).accessibilityValue)
    }

    private let ink = Color(red: 0.085, green: 0.047, blue: 0.2)
    private let violet = Color(red: 0.24, green: 0.13, blue: 0.50)
    private let iris = Color(red: 0.41, green: 0.27, blue: 0.78)
    private let lavender = Color(red: 0.67, green: 0.53, blue: 0.97)
    private let lilac = Color(red: 0.83, green: 0.76, blue: 1)

    private func paint(_ c: inout GraphicsContext, pose: CloudPose, size: CGSize) {
        let t = pose.elapsed
        let gaze = pose.pointer
        let movement = animateIdle ? 1 : pose.attention + pose.ready + pose.listening + pose.thinking + pose.speaking + pose.happy + pose.sad
        let stillness = movement * (1 - pose.attention * 0.50 - pose.ready * 0.22 - pose.listening * 0.25)
        let wave = sin(t * 2.1) * stillness
        let pulse = pose.speaking * pose.sound
        let dance = sin(t * 11) * pose.dance
        let lift = wave * 3.5 - pose.happy * (2.7 + wave) - pose.listening * pose.sound * 3
            - abs(dance) * 9 + pose.sad * 7
            - pose.ready * 1.3 - pose.attention * 3.8 - gaze.hover * 1.5
        let shadow = ellipse(105, 173, 47 + lift, 4)
        c.fill(shadow, with: .radialGradient(Gradient(colors: [ink.opacity(0.17), ink.opacity(0)]),
               center: CGPoint(x: 105, y: 173), startRadius: 0, endRadius: 52))
        c.translateBy(x: 105 + sin(t * 1.15) * 2 * stillness + gaze.x * 2.3 + dance * 7, y: 92 + lift + gaze.y * 1.6)
        c.rotate(by: .degrees(-7 * pose.thinking + 5 * pose.listening + 2 * pose.ready
                              - 3.5 * pose.attention + 7 * dance - 4 * pose.sad + sin(t * 1.83) * 2 * stillness + gaze.x * 4))
        c.concatenate(CGAffineTransform(a: 1 - abs(gaze.x) * 0.05, b: gaze.x * 0.032,
                                        c: gaze.y * 0.045, d: 1 - abs(gaze.y) * 0.04, tx: 0, ty: 0))
        c.scaleBy(x: 1 - wave * 0.012 + gaze.hover * 0.026,
                  y: 1 + wave * 0.014 + gaze.hover * 0.026)
        c.translateBy(x: -105, y: -92)

        let cloud = Self.silhouette
        c.stroke(cloud, with: .color(ink.opacity(0.20)), lineWidth: 3)
        c.fill(cloud, with: .linearGradient(Gradient(stops: [
            .init(color: lilac, location: 0), .init(color: lavender, location: 0.34),
            .init(color: iris, location: 0.78), .init(color: violet, location: 1)]),
            startPoint: .init(x: 72, y: 22), endPoint: .init(x: 125, y: 164)))
        c.fill(cloud, with: .radialGradient(Gradient(colors: [lilac.opacity(0.66 + gaze.hover * 0.06), .clear]),
               center: .init(x: 108 + gaze.x * 7, y: 72 + gaze.y * 5), startRadius: 9, endRadius: 73))
        c.fill(cloud, with: .radialGradient(Gradient(colors: [ink.opacity(0.28), .clear]),
               center: .init(x: 181, y: 129), startRadius: 3, endRadius: 63))
        c.stroke(cloud, with: .linearGradient(Gradient(colors: [.white, lavender, iris]),
                 startPoint: .init(x: 80, y: 18), endPoint: .init(x: 115, y: 150)), lineWidth: 2.4)

        var face = c
        face.translateBy(x: 3 + pose.thinking * 5 + (1 - pose.thinking) * 2 * sin(t * 1.1) * stillness + gaze.x * 7.8,
                         y: -6 - pose.thinking * 6 - pose.attention * 3.7 - (1 - pose.thinking) * wave * 1.2 + gaze.y * 6)
        let blinkCycle = t.truncatingRemainder(dividingBy: 10.7)
        let blinkTime = min(abs(blinkCycle - 3.25), abs(blinkCycle - 7.85))
        let blink = 1 - 0.93 * movement * (1 - CloudPointer.smoothstep(blinkTime * 7))
        let shine = CloudPointer.smoothstep((blink - 0.55) / 0.35)
        for side in [-1.0, 1.0] {
            let x = 105 + side * 17
            if pose.happy < 1 {
                var eyeContext = face
                eyeContext.opacity *= 1 - pose.happy
                let openness = 9.4 + pose.ready * 0.65 + pose.listening * 1.6 + pose.attention * 2.5 + gaze.hover * 0.6
                let ry = openness * blink * (1 - pose.happy * 0.7 - pose.sad * 0.22)
                let eye = ellipse(x, 84 + pose.happy * 1.5, 6.7, ry)
                eyeContext.fill(eye, with: .linearGradient(Gradient(colors: [ink, violet]),
                          startPoint: .init(x: x, y: 83), endPoint: .init(x: x, y: 95)))
                eyeContext.fill(ellipse(x - 1.9 + gaze.x * 1.4, 84 + (-3.6 + gaze.y) * blink, 2.3, 2.6 * blink),
                                with: .color(.white.opacity(shine * (1 - pose.happy))))
                eyeContext.fill(ellipse(x + 2.1 + gaze.x * 1.4, 84 + (3.6 + gaze.y) * blink, 1.2, 1.2 * blink),
                                with: .color(lilac.opacity(shine * (1 - pose.happy))))
            }
            if pose.happy > 0 {
                var smile = Path()
                smile.move(to: .init(x: x - 6, y: 87))
                smile.addQuadCurve(to: .init(x: x + 6, y: 87),
                                   control: .init(x: x, y: 84 - 10 * pose.happy))
                face.stroke(smile, with: .color(ink.opacity(pose.happy)),
                            style: StrokeStyle(lineWidth: 4.4, lineCap: .round))
            }
            if pose.sad > 0 {
                var brow = Path()
                brow.move(to: .init(x: x - side * 5, y: 69))
                brow.addQuadCurve(to: .init(x: x + side * 5, y: 74),
                                  control: .init(x: x, y: 69))
                face.stroke(brow, with: .color(ink.opacity(pose.sad)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
        }
        if pose.sad > 0 {
            var frown = Path()
            frown.move(to: .init(x: 99, y: 111))
            frown.addQuadCurve(to: .init(x: 111, y: 111), control: .init(x: 105, y: 102))
            face.stroke(frown, with: .color(ink.opacity(pose.sad)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        }
        var jewel = c
        jewel.translateBy(x: 68 + gaze.x * 2, y: 38 - wave * 1.2 + gaze.y * 1.6)
        jewel.rotate(by: .degrees(-18 + wave * 4 + gaze.x * 2.5))
        if let hitRegion {
            let body = c.transform.inverted(), gem = jewel.transform.inverted()
            hitRegion.update { [cloud, outline = Self.outline] unit in
                let point = CGPoint(x: unit.x * size.width, y: unit.y * size.height)
                return cloud.contains(point.applying(body)) || outline.contains(point.applying(gem))
            }
        }
        let tones = [iris, violet, ink, iris, violet, lavender]
        for (i, facet) in Self.facets.enumerated() {
            jewel.fill(facet.path, with: .linearGradient(Gradient(colors: [tones[i], tones[(i + 1) % 6]]),
                        startPoint: facet.start, endPoint: facet.end))
        }
        jewel.stroke(Self.outline, with: .color(lilac), lineWidth: 1.7)
        let glow = 0.88 * pulse + 0.12 * pose.ready + 0.32 * pose.attention
        if glow > 0 {
            jewel.fill(ellipse(0, 0, 32, 32), with: .radialGradient(
                Gradient(colors: [lilac.opacity(glow), .clear]), center: .zero, startRadius: 2, endRadius: 32))
        }
        jewel.fill(star(0, 0, 12 + wave + 8 * pulse + 0.8 * pose.ready + 1.8 * pose.attention), with: .color(.white))
        if pose.thinking > 0 {
            for i in 0..<3 {
                let dx = Double(i)
                let y = 31 - dx * 4 - sin(t * 6 - dx) * 3 + 5 * (1 - pose.thinking)
                let dot = ellipse(144 + dx * 12, y, 4, 4)
                c.fill(dot, with: .color(iris.opacity(pose.thinking)))
                c.stroke(dot, with: .color(lilac.opacity(pose.thinking)), lineWidth: 1.5)
            }
        }
    }

    private static let silhouette = Path { p in
        p.move(to: .init(x: 55, y: 45))
        p.addCurve(to: .init(x: 113, y: 30), control1: .init(x: 62, y: 20), control2: .init(x: 91, y: 13))
        p.addCurve(to: .init(x: 171, y: 76), control1: .init(x: 146, y: 22), control2: .init(x: 173, y: 42))
        p.addCurve(to: .init(x: 158, y: 133), control1: .init(x: 190, y: 96), control2: .init(x: 183, y: 123))
        p.addCurve(to: .init(x: 148, y: 144), control1: .init(x: 152, y: 135), control2: .init(x: 151, y: 138))
        p.addCurve(to: .init(x: 91, y: 157), control1: .init(x: 137, y: 165), control2: .init(x: 110, y: 170))
        p.addCurve(to: .init(x: 41, y: 115), control1: .init(x: 58, y: 164), control2: .init(x: 36, y: 144))
        p.addCurve(to: .init(x: 55, y: 45), control1: .init(x: 16, y: 93), control2: .init(x: 25, y: 60))
        p.closeSubpath()
    }

    private static let jewelPoints = (0..<6).map { i in
        let angle = Double(i) * .pi / 3
        return CGPoint(x: sin(angle) * 23, y: -cos(angle) * 23)
    }
    private static let outline = Path { $0.addLines(jewelPoints); $0.closeSubpath() }
    private static let facets = jewelPoints.indices.map { i in
        let a = jewelPoints[i], b = jewelPoints[(i + 1) % jewelPoints.count]
        let path = Path { p in p.move(to: .zero); p.addLine(to: a); p.addLine(to: b); p.closeSubpath() }
        return (path: path, start: a, end: b)
    }

    private func ellipse(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double) -> Path {
        Path(ellipseIn: CGRect(x: x - rx, y: y - ry, width: 2 * rx, height: 2 * ry))
    }

    private func star(_ x: Double, _ y: Double, _ r: Double) -> Path {
        Path { p in
            p.move(to: .init(x: x, y: y - r))
            for (dx, dy) in [(r, 0.0), (0, r), (-r, 0), (0, -r)] {
                p.addQuadCurve(to: .init(x: x + dx, y: y + dy), control: .init(x: x, y: y))
            }
            p.closeSubpath()
        }
    }
}
