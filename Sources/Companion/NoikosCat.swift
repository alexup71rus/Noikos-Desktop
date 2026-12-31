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

struct NoikosCat: View {
    let phase: CompanionPhase
    var level: () -> Double = { 0 }
    var pointer: (() -> CompanionPointer)? = nil
    var frameRate: CompanionFrameRate = .normal
    var animateIdle = true
    var previewing = false
    var loopDuration: TimeInterval? = nil
    var speechActive = false
    var clicked = false
    var dragging = false
    var revision: UInt64 = 0
    var hitRegion: CompanionHitRegion? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = CatMotion()
    @State private var settled = true

    var body: some View {
        let resting = phase == .idle && !animateIdle && pointer == nil && !speechActive && !dragging
        let paused = (reduceMotion && !previewing) || (resting && settled)
        TimelineView(.animation(minimumInterval: frameRate.interval, paused: paused)) { _ in
            portrait(pose: currentPose(paused: paused))
        }
        .task(id: resting) {
            if resting && !settled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            settled = resting
        }
        .onChange(of: paused) {
            motion.reset()
        }
        .accessibilityLabel("Кот Нойкос")
        .accessibilityValue((speechActive ? CompanionPhase.speaking : phase).accessibilityValue)
    }

    private func currentPose(paused: Bool) -> CatPose {
        if paused { return CatPose(phase: phase, speechActive: speechActive) }
        return motion.advance(time: ProcessInfo.processInfo.systemUptime, phase: phase, level: level(),
                              pointer: pointer?() ?? .neutral, speechActive: speechActive,
                              animateIdle: animateIdle, clicked: clicked, dragging: dragging, revision: revision,
                              loopDuration: loopDuration)
    }

    private static let artworkSide = CatCoatMesh.artworkSide
    private static let center = CGPoint(x: artworkSide / 2, y: artworkSide / 2)
    private static let coatBounds = CGRect(x: 0, y: 0, width: artworkSide, height: artworkSide)

    static let coat: CGImage? = {
        let url = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.url(forResource: "Noikos-Fur", withExtension: "png")
            : URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "Resources/Noikos-Fur.png")
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }()
    private static let renderer = coat.flatMap(CatCoatRenderer.init)

    func portrait(pose: CatPose) -> some View {
        Canvas(rendersAsynchronously: true) { context, size in
            let scale = min(size.width, size.height) / Self.artworkSide * 0.93
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -Self.center.x, y: -Self.center.y)
            paint(&context, pose: pose, size: size)
        }
    }

    private func paint(_ c: inout GraphicsContext, pose: CatPose, size: CGSize) {
        let g = pose.gesture
        let voice = pose.speaking * pose.sound
        let listen = pose.listening * pose.sound
        let compression = min(0.16, max(-0.035, g.compression))
        let tilt = min(15, max(-15, g.tilt))
        let lift = min(59, max(-14, g.lift)) + 6 * pose.ready
        // Keep room for the tall flyaways at the top of a leap.
        let room = max(0, abs(tilt) - 7) * 3.8
        let airborne = CompanionPointer.smoothstep((lift - 8) / 42)
        let margin = 1 - 0.025 * pose.dance - max(0, lift + room - 26) / 680
        let width = margin * (1 + compression * 0.48)
        let height = margin * (1 - compression)
        let lean = min(46, max(-46, g.lean))
        let x = Self.center.x + lean
        // Stretch around the centre of mass in the air.
        let y = Self.center.y + 514 * compression * (1 - airborne) - lift
        c.translateBy(x: x, y: y)
        c.rotate(by: .degrees(tilt))
        c.scaleBy(x: width, y: height)
        c.translateBy(x: -Self.center.x, y: -Self.center.y)

        guard let original = Self.coat else {
            // A resource error leaves the companion transparent and click-through.
            hitRegion?.update { _ in false }
            return
        }
        let displayPixels = min(size.width, size.height) * c.environment.displayScale
        let pixels = Int(min(CatCoatMesh.bounds.width, max(224, displayPixels * 1.8)))
        let warped = CatCoatMesh(gesture: g, lean: lean, tilt: tilt, compression: compression, airborne: airborne)
            .flatMap { Self.renderer?.render($0, pixels: pixels) }
        let coat = warped ?? original
        let bounds = warped == nil ? Self.coatBounds : CatCoatMesh.bounds
        let ear = Ear(angle: g.ear)
        ear.draw(Image(decorative: coat, scale: 1).interpolation(.high), in: c, bounds: bounds)
        if let hitRegion {
            let inverse = c.transform.inverted()
            hitRegion.update { unit in
                let point = CGPoint(x: unit.x * size.width, y: unit.y * size.height).applying(inverse)
                return ear.covers(point, bounds: bounds, coat: coat)
            }
        }

        // Keep both pupils inside their eyes even for a diagonal idle glance.
        var gaze = CGPoint(x: pose.pointer.x, y: pose.pointer.y)
        let focus = max(abs(g.look.x), abs(g.look.y))
        gaze.x = gaze.x * (1 - focus) + g.look.x + 0.14 * pose.listening
        gaze.y = gaze.y * (1 - focus) + g.look.y + 0.4 * pose.sad - 0.18 * pose.happy
        let distance = max(1, hypot(gaze.x, gaze.y))
        gaze.x /= distance
        gaze.y /= distance
        let pupil = Self.pupilRadius + (g.pupil < 0 ? 8 : 4) * min(0.47, max(-1, g.pupil))
        for (index, x) in [513.0, 723.0].enumerated() {
            let concentration = pose.thinking * (index == 0 ? 0.26 : 0.14)
            let smile = pose.happy * (0.57 + 0.15 * pose.dance)
            let expression = min(1, 1 - concentration - 0.19 * pose.sad
                                 - 0.08 * pose.listening + 0.08 * listen - 0.07 * voice)
            var eye = c
            eye.translateBy(x: x + 0.47 * g.lean, y: 693 - 0.28 * lift + 22 * pose.sad)
            eye.scaleBy(x: 1 / width, y: 1 / height)
            paintEye(&eye, gaze: gaze, pupil: pupil, opening: min(pose.eyeOpening, expression),
                     smile: smile * pose.eyeOpening)
        }
    }

    // The sideways ear pivots behind the cheek. The two outlines overlap in
    // dense fur at its root, with the dividing edges between the loose tufts.
    private struct Ear: Sendable {
        private static let socket = Path { p in
            p.move(to: CGPoint(x: 996, y: 499))
            p.addCurve(to: CGPoint(x: 1046, y: 676), control1: CGPoint(x: 914, y: 518), control2: CGPoint(x: 981, y: 651))
            p.addLine(to: CGPoint(x: 1063, y: 656))
            p.addLine(to: CGPoint(x: 1212, y: 601))
            p.addLine(to: CGPoint(x: 1200, y: 462))
            p.closeSubpath()
        }
        private static let piece = Path { p in
            p.move(to: CGPoint(x: 888, y: 513))
            p.addLine(to: CGPoint(x: 1200, y: 462))
            p.addLine(to: CGPoint(x: 1212, y: 608))
            p.addLine(to: CGPoint(x: 1062, y: 658))
            p.addLine(to: CGPoint(x: 1045, y: 680))
            p.addLine(to: CGPoint(x: 914, y: 699))
            p.closeSubpath()
        }
        private let transform: CGAffineTransform?

        init(angle: Double) {
            transform = abs(angle) < 0.5 ? nil : CGAffineTransform(translationX: 976, y: 581)
                .rotated(by: min(17, max(-23, angle)) * .pi / 180)
                .translatedBy(x: -976, y: -581)
        }

        func draw(_ fur: Image, in c: GraphicsContext, bounds: CGRect) {
            var head = c
            if let transform {
                var ear = c
                ear.concatenate(transform)
                ear.clip(to: Self.piece)
                ear.draw(fur, in: bounds)
                head.clip(to: Self.socket, options: .inverse)
            }
            head.draw(fur, in: bounds)
        }

        func covers(_ point: CGPoint, bounds: CGRect, coat: CGImage) -> Bool {
            if let transform {
                let local = point.applying(transform.inverted())
                if Self.piece.contains(local), CompanionHitRegion.covers(local, in: bounds, image: coat) { return true }
                if Self.socket.contains(point) { return false }
            }
            return CompanionHitRegion.covers(point, in: bounds, image: coat)
        }
    }

    private static let eyeRadius = 77.0
    private static let pupilRadius = 51.0
    private static let sclera = Color(.sRGB, red: 255 / 255, green: 248 / 255, blue: 234 / 255)
    private static let pupil = Color(.sRGB, red: 25 / 255, green: 22 / 255, blue: 27 / 255)
    private static let lid = Color(.sRGB, red: 20 / 255, green: 12 / 255, blue: 29 / 255)
    private static let lidLight = Color(.sRGB, red: 177 / 255, green: 115 / 255, blue: 201 / 255, opacity: 0.22)

    private func paintEye(_ c: inout GraphicsContext, gaze: CGPoint, pupil: Double, opening: Double, smile: Double) {
        let r = Self.eyeRadius
        let shut = 1 - opening
        let top = r * (-1.01 + 1.41 * shut)
        let bottom = r * (1.01 - 0.61 * pow(shut, 3) - smile)
        let bend = r * (0.16 - 0.37 * shut)
        let lowerBend = r * (-0.46 + 0.25 * pow(shut, 4) + 1.15 * smile)
        if opening > 0.05 {
            var eye = c
            eye.opacity *= CompanionPointer.smoothstep((opening - 0.05) * 20)
            if shut > 0 || smile > 0 {
                // Both lids move across the original circles. Neither eye gets scaled to blink.
                let opening = Path { p in
                    p.move(to: CGPoint(x: -r, y: top + bend))
                    p.addQuadCurve(to: CGPoint(x: r, y: top + bend), control: CGPoint(x: 0, y: top - bend))
                    p.addLine(to: CGPoint(x: r, y: bottom + lowerBend))
                    p.addQuadCurve(to: CGPoint(x: -r, y: bottom + lowerBend),
                                   control: CGPoint(x: 0, y: bottom - lowerBend))
                    p.closeSubpath()
                }
                eye.clip(to: opening)
            }
            eye.fill(disc(center: .zero, radius: r), with: .color(Self.sclera))
            let travel = r - pupil - 4
            let pupilCenter = CGPoint(x: gaze.x * travel, y: gaze.y * travel)
            eye.fill(disc(center: pupilCenter, radius: pupil), with: .color(Self.pupil))
        }
        if shut > 0.68 {
            c.opacity *= CompanionPointer.smoothstep((shut - 0.68) / 0.32)
            let span = r * 0.897
            let curve = bend * 0.897 * 0.897
            func rim(_ y: Double) -> Path {
                Path {
                    $0.move(to: CGPoint(x: -span, y: y + curve))
                    $0.addQuadCurve(to: CGPoint(x: span, y: y + curve), control: CGPoint(x: 0, y: y - curve))
                }
            }
            c.stroke(rim(top + 0.08 * r), with: .color(Self.lidLight),
                     style: StrokeStyle(lineWidth: r * 0.09, lineCap: .round))
            c.stroke(rim(top), with: .color(Self.lid), style: StrokeStyle(lineWidth: r * 0.14, lineCap: .round))
        }
    }

    private func disc(center: CGPoint, radius: Double) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                               width: 2 * radius, height: 2 * radius))
    }
}
