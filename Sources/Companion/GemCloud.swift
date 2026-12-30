import ImageIO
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

    private let ink = Color(red: 0.035, green: 0.015, blue: 0.115)
    private let violet = Color(red: 0.22, green: 0.06, blue: 0.58)
    private let iris = Color(red: 0.39, green: 0.21, blue: 0.94)
    private let lavender = Color(red: 0.72, green: 0.53, blue: 1)
    private let lilac = Color(red: 0.89, green: 0.84, blue: 1)
    private let ice = Color(red: 0.47, green: 0.96, blue: 1)

    // The fur is a transparent orthographic render. Reuse its decoded pixels
    // for the gallery, the live portrait and the panel's click-through test.
    static let coat: CGImage? = {
        let url = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.url(forResource: "GemCloud", withExtension: "png")
            : URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "Resources/GemCloud.png")
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }()
    private static let fur = coat.map { Image(decorative: $0, scale: 1).interpolation(.high) }
    private static let coatBounds = CGRect(x: 13, y: 0, width: 184, height: 184)

    private func paint(_ c: inout GraphicsContext, pose: CloudPose, size: CGSize) {
        let t = pose.elapsed
        let gaze = pose.pointer
        let movement = animateIdle ? 1 : pose.attention + pose.ready + pose.listening + pose.thinking + pose.speaking + pose.happy + pose.sad
        let stillness = movement * (1 - pose.attention * 0.50 - pose.ready * 0.22 - pose.listening * 0.25)
        let wave = sin(t * 2.1) * stillness
        let pulse = pose.speaking * pose.sound
        let dance = sin(t * 11) * pose.dance
        let lift = wave * 3.5 - pose.happy * (2.7 + wave) - pose.listening * pose.sound * 3
            - abs(dance) * 7.5 + pose.sad * 7
            - pose.ready * 1.3 - pose.attention * 3.8 - gaze.hover * 1.5
        let shadow = ellipse(105, 173, 47 + lift, 4)
        c.fill(shadow, with: .radialGradient(Gradient(colors: [ink.opacity(0.17), ink.opacity(0)]),
               center: CGPoint(x: 105, y: 173), startRadius: 0, endRadius: 52))
        c.translateBy(x: 105 + sin(t * 1.15) * 2 * stillness + gaze.x * 2.3 + dance * 7, y: 92 + lift + gaze.y * 1.6)
        c.rotate(by: .degrees(-7 * pose.thinking + 5 * pose.listening + 2 * pose.ready
                              - 3.5 * pose.attention + 7 * dance - 4 * pose.sad + sin(t * 1.83) * 2 * stillness + gaze.x * 4))
        c.concatenate(CGAffineTransform(a: 1 - abs(gaze.x) * 0.05, b: gaze.x * 0.032,
                                        c: gaze.y * 0.045, d: 1 - abs(gaze.y) * 0.04, tx: 0, ty: 0))
        // Keep the lifted jewel and the outer tufts inside the panel during a dance.
        let bodyScale = 1 + gaze.hover * 0.026 - pose.dance * 0.055
        c.scaleBy(x: bodyScale - wave * 0.012, y: bodyScale + wave * 0.014)
        c.translateBy(x: -105, y: -92)

        if let fur = Self.fur {
            c.draw(fur, in: Self.coatBounds)
        } else {
            c.fill(Self.silhouette, with: .linearGradient(Gradient(colors: [lilac, lavender, iris, violet]),
                   startPoint: .init(x: 72, y: 22), endPoint: .init(x: 125, y: 164)))
        }

        var face = c
        face.translateBy(x: 3 + pose.thinking * 5 + (1 - pose.thinking) * 2 * sin(t * 1.1) * stillness + gaze.x * 7.8,
                         y: -6 - pose.thinking * 6 - pose.attention * 3.7 - (1 - pose.thinking) * wave * 1.2 + gaze.y * 6)
        let blinkCycle = t.truncatingRemainder(dividingBy: 10.7)
        let blinkTime = min(abs(blinkCycle - 3.25), abs(blinkCycle - 7.85))
        let blink = 1 - 0.93 * movement * (1 - CloudPointer.smoothstep(blinkTime * 7))
        let shine = CloudPointer.smoothstep((blink - 0.55) / 0.35)
        for side in [-1.0, 1.0] {
            let x = 105 + side * 17
            let cheek = CGPoint(x: 105 + side * 31, y: 99 - pose.happy * 3)
            let blush = Color(red: 1, green: 0.38, blue: 0.74)
            face.fill(ellipse(cheek.x, cheek.y, 13, 11), with: .radialGradient(
                Gradient(colors: [blush.opacity(0.27 + 0.36 * pose.happy + 0.10 * gaze.hover), .clear]),
                center: cheek, startRadius: 1, endRadius: 11))
            if pose.happy < 1 {
                var eye = face
                eye.translateBy(x: x, y: 84 + pose.happy * 1.5)
                eye.opacity *= 1 - pose.happy
                let openness = 10.1 + pose.ready * 0.65 + pose.listening * 1.6 + pose.attention * 2.5 + gaze.hover * 0.6
                let ry = openness * blink * (1 - pose.happy * 0.7 - pose.sad * 0.22)
                eye.scaleBy(x: 1, y: ry / 10)
                paintEye(&eye, gaze: gaze, shine: shine)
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
        jewel.translateBy(x: 70 + gaze.x * 2, y: 41 - wave * 1.2 + gaze.y * 1.6)
        jewel.rotate(by: .degrees(-18 + wave * 4 + gaze.x * 2.5))
        if let hitRegion {
            let body = c.transform.inverted(), gem = jewel.transform.inverted()
            hitRegion.update { [outline = Self.outline, coat = Self.coat, bounds = Self.coatBounds,
                                silhouette = Self.silhouette] unit in
                let point = CGPoint(x: unit.x * size.width, y: unit.y * size.height)
                if outline.contains(point.applying(gem)) { return true }
                let local = point.applying(body)
                if let coat {
                    return CompanionHitRegion.covers(local, in: bounds, image: coat)
                }
                return silhouette.contains(local)
            }
        }
        paintJewel(&jewel)
        let glow = 0.68 * pulse + 0.12 * pose.ready + 0.32 * pose.attention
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

    private func paintEye(_ c: inout GraphicsContext, gaze: CloudPointer, shine: Double) {
        let eye = ellipse(0, 0, 7.3, 10)
        c.fill(ellipse(0, 1, 12, 14), with: .radialGradient(
            Gradient(colors: [ink.opacity(0.53), .clear]), center: .init(x: 0, y: 1), startRadius: 5, endRadius: 12))
        c.fill(eye, with: .radialGradient(Gradient(stops: [
            .init(color: ink, location: 0.0), .init(color: ink, location: 0.54),
            .init(color: violet, location: 0.89), .init(color: iris, location: 1)]),
            center: .init(x: -1, y: -4), startRadius: 0, endRadius: 15))
        c.stroke(eye, with: .color(ink.opacity(0.83)), lineWidth: 0.85)
        c.opacity *= shine
        c.fill(ellipse(-0.5, -4.8, 5.3, 3.8), with: .linearGradient(Gradient(colors: [lilac.opacity(0.55), .clear]),
               startPoint: .init(x: 0, y: -9), endPoint: .init(x: 0, y: -3)))
        c.translateBy(x: gaze.x * 1.4, y: gaze.y)
        c.fill(ellipse(-2.2, -4.2, 2.45, 2.65), with: .color(.white))
        c.fill(ellipse(2.5, 3.6, 1.35, 1.35), with: .color(ice))
    }

    private func paintJewel(_ c: inout GraphicsContext) {
        let shade = CGPoint(x: 2, y: 8)
        c.fill(ellipse(shade.x, shade.y, 24, 24), with: .radialGradient(
            Gradient(colors: [ink.opacity(0.68), .clear]), center: shade, startRadius: 12, endRadius: 24))
        let outer = [ice, iris, violet, iris, lavender, ice]
        let inner = [iris, violet, lavender, ink, violet, iris]
        for (i, facet) in Self.facets.enumerated() {
            c.fill(facet.path, with: .linearGradient(Gradient(colors: [inner[i], outer[i]]),
                   startPoint: .zero, endPoint: facet.end))
            c.fill(facet.edge, with: .linearGradient(Gradient(colors: [outer[i], outer[(i + 1) % outer.count]]),
                   startPoint: facet.start, endPoint: facet.end))
        }
        c.stroke(Self.outline, with: .linearGradient(Gradient(colors: [.white, ice, lilac, lavender]),
                 startPoint: .init(x: -11, y: -20), endPoint: .init(x: 11, y: 19)), lineWidth: 1.4)
        c.fill(ellipse(0, 0, 16, 16), with: .radialGradient(
            Gradient(colors: [lilac.opacity(0.62), .clear]), center: .zero, startRadius: 0, endRadius: 16))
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
        let edge = Path { p in
            p.move(to: a)
            p.addLine(to: b)
            p.addLine(to: .init(x: a.x * 0.76, y: a.y * 0.76))
            p.closeSubpath()
        }
        return (path: path, edge: edge, start: a, end: b)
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
