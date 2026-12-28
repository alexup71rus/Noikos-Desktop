import AppKit
import MetalKit
import SwiftUI

struct LiveCharacterView: View {
    let character: LiveCharacter
    let phase: CompanionPhase
    let level: () -> Double
    var frameRate: CompanionFrameRate = .normal
    var followsPointer = true
    var animateIdle = true
    var physicsStrength: Float = 1

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LiveCharacterSurface(character: character, phase: phase, level: level, reduceMotion: reduceMotion,
                             frameRate: frameRate, followsPointer: followsPointer, animateIdle: animateIdle,
                             physicsStrength: physicsStrength)
            .id(ObjectIdentifier(character))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct LiveCharacterSurface: NSViewRepresentable {
    let character: LiveCharacter
    let phase: CompanionPhase
    let level: () -> Double
    let reduceMotion: Bool
    let frameRate: CompanionFrameRate
    let followsPointer: Bool
    let animateIdle: Bool
    let physicsStrength: Float

    func makeNSView(context: Context) -> LiveCharacterStage {
        LiveCharacterStage(character)
    }

    func updateNSView(_ view: LiveCharacterStage, context: Context) {
        let changed = view.phase != phase || view.reduceMotion != reduceMotion
            || view.followsPointer != followsPointer || view.animateIdle != animateIdle
            || view.physicsStrength != physicsStrength
        view.phase = phase
        view.level = level
        view.reduceMotion = reduceMotion
        view.followsPointer = followsPointer
        view.animateIdle = animateIdle
        view.physicsStrength = physicsStrength
        view.frameRate = frameRate
        if changed { view.updateAnimation() }
    }

    static func dismantleNSView(_ view: LiveCharacterStage, coordinator: ()) {
        view.stop()
    }
}

@MainActor
private final class LiveCharacterStage: MTKView {
    private let character: LiveCharacter
    private var animation: LiveCharacterAnimation
    private var mask: MTLTexture?
    // Keep at most two frames in flight per view. The settings preview and
    // desktop may share a rig, but never overwrite one another's GPU buffers.
    private struct Frame {
        var vertices: MTLBuffer?
        var command: MTLCommandBuffer?
        var available: Bool {
            guard let command else { return true }
            return command.status == .completed || command.status == .error
        }
    }
    private var frames = [Frame(), Frame()]
    private var timer: Timer?
    private var lastFrameTime: TimeInterval?
    private var settleUntil: TimeInterval?
    var phase = CompanionPhase.idle
    var level: () -> Double = { 0 }
    var reduceMotion = false
    var followsPointer = true
    var animateIdle = true
    var physicsStrength: Float = 1
    var frameRate = CompanionFrameRate.normal {
        didSet {
            guard oldValue != frameRate else { return }
            pause()
            updateAnimation()
        }
    }

    override var isOpaque: Bool { false }

    init(_ character: LiveCharacter) {
        self.character = character
        animation = LiveCharacterAnimation(character: character)
        super.init(frame: .zero, device: character.scene.painter.device)
        layer?.isOpaque = false
        colorPixelFormat = .bgra8Unorm
        isPaused = true
        enableSetNeedsDisplay = false
    }

    required init(coder: NSCoder) { fatalError("LiveCharacterStage requires a character") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard let window else { return }
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ]
        for name in names {
            NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged(_:)), name: name, object: window)
        }
        updateAnimation()
        // The host may be attached just before orderFront, without an occlusion notification.
        DispatchQueue.main.async { [weak self] in self?.updateAnimation() }
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateAnimation()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateAnimation()
    }

    override func layout() {
        super.layout()
        updateAnimation()
    }

    private var isOnscreen: Bool {
        // A transparent panel can stay "occluded" until its first Metal frame is presented.
        guard let window, window.isVisible, !window.isMiniaturized, !isHiddenOrHasHiddenAncestor else { return false }
        return bounds.width > 1 && bounds.height > 1 && !visibleRect.isEmpty
    }

    @objc private func windowVisibilityChanged(_ notification: Notification) {
        updateAnimation()
    }

    func updateAnimation() {
        guard isOnscreen else {
            pause()
            return
        }
        // Let the gaze, expression and hair settle, then stop submitting static frames.
        let still = phase == .idle && (reduceMotion || (!animateIdle && !followsPointer))
        settleUntil = still ? ProcessInfo.processInfo.systemUptime + 1 : nil
        guard timer == nil else { return }
        let timer = Timer(timeInterval: frameRate.interval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                guard self.isOnscreen else { self.pause(); return }
                self.draw()
                if let deadline = self.settleUntil, ProcessInfo.processInfo.systemUptime >= deadline {
                    self.pause()
                }
            }
        }
        timer.tolerance = frameRate.interval / 12
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        draw()
    }

    private func pause() {
        timer?.invalidate()
        timer = nil
        lastFrameTime = nil
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        pause()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isOnscreen, let window else {
            lastFrameTime = nil
            return
        }
        guard let slot = frames.firstIndex(where: \.available), let frame = currentDrawable else { return }
        if frames[slot].vertices == nil { frames[slot].vertices = character.scene.makeVertexBuffer() }
        let texture = frame.texture
        if mask?.width != texture.width || mask?.height != texture.height {
            mask = character.scene.makeMask(width: texture.width, height: texture.height)
        }
        guard let mask else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let delta = lastFrameTime.map { now - $0 } ?? frameRate.interval
        lastFrameTime = now
        let point = followsPointer && !reduceMotion ? convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
                                                   : NSPoint(x: bounds.midX, y: bounds.midY)
        let radius = max(120, max(bounds.width, bounds.height) * 0.85)
        let x = (point.x - bounds.midX) / radius
        let y = (point.y - bounds.midY) / radius * (isFlipped ? -1 : 1)
        let cursor = SIMD2(Float(min(1, max(-1, x))), Float(min(1, max(-1, y))))
        character.rig.update(animation.parameters(delta: delta, phase: phase, level: level(),
                                                   cursor: cursor, reduceMotion: reduceMotion, animateIdle: animateIdle,
                                                   physicsStrength: physicsStrength))
        guard let buffer = frames[slot].vertices,
              let command = character.scene.encode(to: texture, mask: mask, buffer: buffer) else { return }
        command.present(frame)
        command.commit()
        frames[slot].command = command
    }
}
