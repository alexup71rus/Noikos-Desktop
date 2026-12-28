import AppKit
import os

// Canvas and Metal can finish frames off the main thread. Publish just the
// current silhouette, in normalized coordinates with the origin at top left.
final class CompanionHitRegion: Sendable {
    private let hit = OSAllocatedUnfairLock<(@Sendable (CGPoint) -> Bool)?>(initialState: nil)

    func update(_ test: @escaping @Sendable (CGPoint) -> Bool) {
        hit.withLock { $0 = test }
    }

    func contains(_ point: CGPoint) -> Bool {
        let test = hit.withLock { $0 }
        return test?(point) ?? true
    }

    static func covers(_ point: CGPoint, in frame: CGRect, image: CGImage) -> Bool {
        guard frame.contains(point) else { return false }
        let x = floor((point.x - frame.minX) * CGFloat(image.width) / frame.width)
        let y = floor((point.y - frame.minY) * CGFloat(image.height) / frame.height)
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let sample = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = sample.data else { return true }
        sample.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes.load(fromByteOffset: 3, as: UInt8.self) > 20
    }
}

// Returning nil from NSView.hitTest still consumes clicks intended for other
// applications. Route them at the panel level before the button goes down.
final class CompanionPanel: NSPanel {
    var region = CompanionHitRegion()
    private var monitors = [Any]()
    private var hoverTimer: Timer?
    var trackingPress = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    func setClickThrough(_ enabled: Bool) {
        stopTracking()
        region = CompanionHitRegion()
        acceptsMouseMovedEvents = !enabled
        if enabled {
            ignoresMouseEvents = true
            return
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            self?.updatePointer()
            return event
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            self?.updatePointer()
        }) { monitors.append(global) }
        updatePointer()
    }

    func stopTracking() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    func updatePointer() {
        guard !monitors.isEmpty, !trackingPress else { return }
        let location = NSEvent.mouseLocation
        if hoverTimer == nil && !frame.contains(location) && !ignoresMouseEvents { return }
        routeMouse(at: location)
        // An animation can cross a stationary cursor. No timer outside the panel.
        if !frame.contains(location) {
            hoverTimer?.invalidate()
            hoverTimer = nil
        } else if hoverTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.updatePointer()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            hoverTimer = timer
        }
    }

    func routeMouse(at point: NSPoint) {
        guard !trackingPress, !monitors.isEmpty else { return }
        let ignore = frame.contains(point) && !region.contains(
            CGPoint(x: (point.x - frame.minX) / frame.width, y: (frame.maxY - point.y) / frame.height)
        )
        if ignoresMouseEvents != ignore { ignoresMouseEvents = ignore }
    }
}
