import AppKit

@MainActor
final class MenuBarIcon {
    enum State: CaseIterable {
        case idle, thinking, writing, listening, speaking, approval, ready, muted

        var animates: Bool {
            switch self {
            case .thinking, .writing, .listening, .speaking: true
            default: false
            }
        }
    }

    // AppKit still chooses the right tint for the cat on each display. Only
    // the small action badge has a fixed colour, and it never handles clicks.
    private final class AccentView: NSView {
        let image: NSImage
        init(_ image: NSImage, on button: NSStatusBarButton) {
            self.image = image
            super.init(frame: button.bounds)
            autoresizingMask = [.width, .height]
            setAccessibilityElement(false)
            button.addSubview(self)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let button = superview as? NSStatusBarButton else { return }
            let target = button.cell?.imageRect(forBounds: button.bounds) ?? button.bounds
            image.draw(in: convert(target, from: button))
        }
    }

    private var accent: AccentView?
    private var timer: Timer?
    private var current: State?
    private var alongside = false
    private var frames = [State: [NSImage]]()
    var speechLevel: Double?

    func stop() {
        timer?.invalidate()
        timer = nil
        accent?.removeFromSuperview()
        accent = nil
        current = nil
    }

    func display(on button: NSStatusBarButton, state: State, label: String, alongside: Bool = false) {
        button.setAccessibilityLabel(label)
        let animate = state.animates && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard current != state || self.alongside != alongside || (timer != nil) != animate else { return }
        stop()
        current = state
        self.alongside = alongside
        let badge = Self.badge(for: state, alongside: alongside)
        button.image = Self.icon(state, separateBadge: badge != nil)
        if let badge { accent = AccentView(badge, on: button) }
        guard animate else { return }
        let sequence: [NSImage] = frames[state] ?? (0..<12).map { Self.icon(state, frame: $0) }
        frames[state] = sequence
        let start = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self, weak button] timer in
            MainActor.assumeIsolated {
                guard let self, let button else { timer.invalidate(); return }
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    timer.invalidate()
                    self.timer = nil
                    button.image = Self.icon(state, separateBadge: badge != nil)
                    return
                }
                let index: Int
                if state == .speaking, let level = self.speechLevel, level.isFinite {
                    index = Int((min(1, max(0, level)) * 11).rounded())
                } else {
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    let step = Int(elapsed * 10) % sequence.count
                    index = state == .speaking ? [3, 7, 5, 10, 4, 2, 6, 9, 5, 8, 4, 1][step] : step
                }
                if button.image !== sequence[index] { button.image = sequence[index] }
            }
        }
        timer.tolerance = 0.015
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    static func badge(for state: State, alongside: Bool = false) -> NSImage? {
        guard state == .approval || state == .muted || alongside else { return nil }
        return NSImage(size: .init(width: 19, height: 19), flipped: true) { bounds in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.saveGState()
            defer { c.restoreGState() }
            c.scaleBy(x: bounds.width / 100, y: bounds.height / 100)
            c.setLineCap(.round)
            if state == .approval {
                c.setFillColor(NSColor(srgbRed: 1, green: 0.70, blue: 0.09, alpha: 1).cgColor)
                c.fillEllipse(in: CGRect(x: 51, y: 49, width: 48, height: 48))
                c.setFillColor(NSColor.black.cgColor)
                c.setStrokeColor(NSColor.black.cgColor)
                c.setLineWidth(9)
                c.move(to: CGPoint(x: 75, y: 60))
                c.addLine(to: CGPoint(x: 75, y: 72))
                c.strokePath()
                c.fillEllipse(in: CGRect(x: 70, y: 79.5, width: 10, height: 10))
            } else if state == .muted {
                c.setStrokeColor(NSColor(srgbRed: 1, green: 0.27, blue: 0.24, alpha: 1).cgColor)
                c.setLineWidth(10.5)
                c.move(to: CGPoint(x: 10, y: 10))
                c.addLine(to: CGPoint(x: 90, y: 90))
                c.strokePath()
            }
            if alongside {
                let dot = CGRect(x: 65, y: state == .approval || state == .muted ? 5 : 63, width: 31, height: 31)
                c.setFillColor(NSColor(srgbRed: 0.49, green: 0.28, blue: 1, alpha: 1).cgColor)
                c.fillEllipse(in: dot)
                c.setStrokeColor(NSColor.white.cgColor)
                c.setLineWidth(4.5)
                c.strokeEllipse(in: dot)
            }
            return true
        }
    }

    // Render the same silhouette as the full-colour logo. The status button
    // uses only alpha, so cut out the whites before drawing the pupils.
    static func icon(_ state: State, frame: Int? = nil, separateBadge: Bool = false) -> NSImage {
        let mark = NoikosMark.image
        let image = NSImage(size: .init(width: 19, height: 19), flipped: true) { bounds in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.saveGState()
            defer { c.restoreGState() }
            c.beginTransparencyLayer(auxiliaryInfo: nil)
            defer { c.endTransparencyLayer() }
            c.scaleBy(x: bounds.width / 100, y: bounds.height / 100)
            c.setFillColor(NSColor.black.cgColor)
            c.setStrokeColor(NSColor.black.cgColor)
            c.setLineCap(.round)
            let step = CGFloat(frame ?? 0)
            let phase = step * .pi / 6
            func disc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
                c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            }
            func line(_ x: CGFloat, _ y: CGFloat, _ endX: CGFloat, _ endY: CGFloat, _ width: CGFloat) {
                c.setLineWidth(width)
                c.move(to: CGPoint(x: x, y: y))
                c.addLine(to: CGPoint(x: endX, y: endY))
                c.strokePath()
            }
            func face(_ x: CGFloat, _ y: CGFloat, _ side: CGFloat, gazeX: CGFloat = 0, gazeY: CGFloat = 0) {
                c.saveGState()
                c.translateBy(x: x, y: y)
                c.scaleBy(x: side / 100, y: side / 100)
                mark?.draw(in: CGRect(x: 0, y: 0, width: 100, height: 100), from: .zero,
                           operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                c.setBlendMode(.sourceIn)
                c.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
                for eyeX in [CGFloat(34), 66] {
                    c.setBlendMode(.clear)
                    disc(eyeX, 55, 12.9)
                    c.setBlendMode(.normal)
                    disc(eyeX + gazeX, 55 + gazeY, 6)
                }
                c.restoreGState()
            }
            switch state {
            case .idle:
                face(0, 0, 100)
            case .thinking:
                face(-1, 22, 80, gazeX: 1.6, gazeY: -4)
                for i in 0..<3 {
                    let beat = max(0, sin(phase - CGFloat(i) * .pi / 3))
                    let lift = frame == nil ? 0 : 6 * beat * beat
                    disc(55 + CGFloat(i * 18), 15 - lift, 6.3)
                }
            case .writing:
                face(-1, 0, 71, gazeX: -2.6 * cos(phase), gazeY: 2)
                c.setBlendMode(.clear)
                c.addPath(CGPath(roundedRect: CGRect(x: 46, y: 52, width: 58, height: 52),
                                 cornerWidth: 11, cornerHeight: 11, transform: nil))
                c.fillPath()
                c.setBlendMode(.normal)
                let end = frame == nil ? 77 : min(94, 60 + step * 3.6)
                line(56, 62, 94, 62, 8.5)
                line(56, 77, 94, 77, 8.5)
                line(56, 92, end, 92, 8.5)
            case .listening:
                face(-1, 15, 67, gazeX: 3.6, gazeY: -1)
                for i in 0...1 {
                    let x = CGFloat(73 + i * 12), h = CGFloat(13 + i * 12)
                    c.setAlpha(frame == nil ? 1 : 0.69 + 0.31 * cos(phase - CGFloat(i) * 2.2))
                    c.setLineWidth(9)
                    c.move(to: CGPoint(x: x, y: 48 - h))
                    c.addQuadCurve(to: CGPoint(x: x, y: 48 + h), control: CGPoint(x: x + h * 0.76, y: 48))
                    c.strokePath()
                }
            case .speaking:
                face(-1, 0, 71, gazeX: 2.6, gazeY: 0.6)
                let volume = frame == nil ? 1 : step / 11
                let heights = [2 + 5 * volume, 6 + 14 * volume, 3 + 7 * volume]
                for (i, h) in heights.enumerated() {
                    let x = CGFloat(60 + i * 16)
                    c.setBlendMode(.clear)
                    line(x, 74 - h, x, 74 + h, 20)
                    c.setBlendMode(.normal)
                    line(x, 74 - h, x, 74 + h, 9.4)
                }
            case .approval, .ready:
                face(-1, 0, 73, gazeX: 2, gazeY: 2)
                c.setBlendMode(.clear)
                disc(75, 73, 30)
                if separateBadge { break }
                c.setBlendMode(.normal)
                disc(75, 73, 23)
                c.setBlendMode(.clear)
                if state == .approval {
                    line(75, 61, 75, 72, 8.4)
                    disc(75, 83.5, 4.4)
                } else {
                    for x in [CGFloat(68), 82] { line(x, 64, x, 82, 8) }
                }
            case .muted:
                face(0, 0, 100)
                c.setBlendMode(.clear)
                line(10, 10, 90, 90, 26)
                if separateBadge { break }
                c.setBlendMode(.normal)
                line(10, 10, 90, 90, 9.5)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
