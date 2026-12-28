import AppKit

@MainActor
final class MenuBarGem {
    private lazy var idle = Self.icon()
    private lazy var observing = Self.icon(observing: true)
    private lazy var facets = (0..<6).map { Self.icon(frame: $0) }
    private var timer: Timer?

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func display(on button: NSStatusBarButton, waiting: Bool, symbol: String?, label: String, watching: Bool = false) {
        button.setAccessibilityLabel(label)
        if let symbol {
            stop()
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        } else if !waiting {
            stop()
            button.image = watching ? observing : idle
        } else if timer == nil {
            button.image = facets[0]
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let timer = Timer(timeInterval: 0.16, repeats: true) { [weak self, weak button] timer in
                MainActor.assumeIsolated {
                    guard let self, let button else { timer.invalidate(); return }
                    let index = Int(ProcessInfo.processInfo.systemUptime / 0.16) % self.facets.count
                    button.image = self.facets[index]
                }
            }
            timer.tolerance = 0.025
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    static func icon(frame: Int? = nil, observing: Bool = false) -> NSImage {
        let image = NSImage(size: .init(width: 19, height: 19), flipped: false) { _ in
            let path = NSBezierPath()
            for i in 0..<6 {
                let angle = Double.pi * (Double(i) / 3 + 0.5)
                let point = NSPoint(x: 9.5 + 9 * cos(angle), y: 9.5 + 9 * sin(angle))
                if i == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.close()
            let cutout = NSBezierPath()
            cutout.move(to: .init(x: 9.5, y: 16))
            cutout.curve(to: .init(x: 15.5, y: 9.5), controlPoint1: .init(x: 10.7, y: 11.6), controlPoint2: .init(x: 11.3, y: 10.8))
            cutout.curve(to: .init(x: 9.5, y: 3), controlPoint1: .init(x: 11.3, y: 8.2), controlPoint2: .init(x: 10.7, y: 7.4))
            cutout.curve(to: .init(x: 3.5, y: 9.5), controlPoint1: .init(x: 8.3, y: 7.4), controlPoint2: .init(x: 7.7, y: 8.2))
            cutout.curve(to: .init(x: 9.5, y: 16), controlPoint1: .init(x: 7.7, y: 10.8), controlPoint2: .init(x: 8.3, y: 11.6))
            cutout.close()
            path.append(cutout)
            path.windingRule = .evenOdd
            guard let frame else {
                NSColor.black.setFill()
                path.fill()
                if observing, let context = NSGraphicsContext.current?.cgContext {
                    context.saveGState()
                    context.setBlendMode(.clear)
                    context.fillEllipse(in: CGRect(x: 10.5, y: 0, width: 9, height: 9))
                    context.restoreGState()
                    context.fillEllipse(in: CGRect(x: 12, y: 1.5, width: 6, height: 6))
                }
                return true
            }
            // Keep the original star in negative space in every frame.
            path.addClip()
            let alpha: [CGFloat] = [1, 0.94, 0.82, 0.65, 0.48, 0.32]
            let center = NSPoint(x: 9.5, y: 9.5)
            let seams = NSBezierPath()
            for index in 0..<6 {
                func corner(_ n: Int) -> NSPoint {
                    let angle = Double.pi * (Double(n) / 3 + 0.5)
                    return NSPoint(x: 9.5 + 12 * cos(angle), y: 9.5 + 12 * sin(angle))
                }
                let facet = NSBezierPath()
                facet.move(to: center)
                facet.line(to: corner(index))
                facet.line(to: corner(index + 1))
                facet.close()
                NSColor.black.withAlphaComponent(alpha[(index + frame) % 6]).setFill()
                facet.fill()
                seams.move(to: center)
                seams.line(to: corner(index))
            }
            NSGraphicsContext.current?.cgContext.setBlendMode(.clear)
            seams.lineWidth = 0.72
            seams.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}
