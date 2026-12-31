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
    var playback: CompanionPlayback? = nil
    var eventRevision: UInt64 = 0
    var event: CompanionEvent? = nil
    var speechActive = false
    var hitRegion: CompanionHitRegion? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LiveCharacterSurface(character: character, phase: phase, level: level, reduceMotion: reduceMotion && playback == nil,
                             frameRate: frameRate, followsPointer: followsPointer, animateIdle: animateIdle,
                             physicsStrength: physicsStrength, playback: playback, animationRevision: character.animationRevision,
                             eventRevision: eventRevision, event: event, speechActive: speechActive, hitRegion: hitRegion)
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
    let playback: CompanionPlayback?
    let animationRevision: UInt64
    let eventRevision: UInt64
    let event: CompanionEvent?
    let speechActive: Bool
    let hitRegion: CompanionHitRegion?

    func makeNSView(context: Context) -> LiveCharacterStage {
        LiveCharacterStage(character)
    }

    func updateNSView(_ view: LiveCharacterStage, context: Context) {
        let changed = view.phase != phase || view.reduceMotion != reduceMotion
            || view.followsPointer != followsPointer || view.animateIdle != animateIdle
            || view.physicsStrength != physicsStrength || view.playback?.start != playback?.start
            || view.animationRevision != animationRevision || view.eventRevision != eventRevision || view.event != event
            || view.speechActive != speechActive || view.hitRegion !== hitRegion
        if view.hitRegion !== hitRegion {
            view.hitRegion = hitRegion
            view.framebufferOnly = hitRegion == nil
        }
        view.playback = playback
        view.phase = phase
        view.animationRevision = animationRevision
        view.eventRevision = eventRevision
        view.event = event
        view.speechActive = speechActive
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
    private var gaze = CompanionGaze()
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
    private var nextDistantSample: TimeInterval = 0
    private var settleUntil: TimeInterval?
    var phase = CompanionPhase.idle
    var level: () -> Double = { 0 }
    var reduceMotion = false
    var followsPointer = true
    var animateIdle = true
    var physicsStrength: Float = 1
    var playback: CompanionPlayback? = nil
    var animationRevision: UInt64 = 0
    var eventRevision: UInt64 = 0
    var event: CompanionEvent? = nil
    var speechActive = false
    var hitRegion: CompanionHitRegion? {
        didSet { nextDistantSample = 0 }
    }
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
        let still = playback == nil && phase == .idle && (event ?? CompanionEvent(phase)) == .idle
            && (reduceMotion || (!animateIdle && !followsPointer))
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
        gaze = CompanionGaze()
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        pause()
    }

    private func gazeDirection(at time: TimeInterval, in window: NSWindow) -> SIMD2<Float>? {
        guard !reduceMotion, playback == nil || playback?.loops == true, let screen = window.screen else { return nil }
        let panel = window as? CompanionPanel
        let idle = animateIdle && panel != nil
        guard followsPointer || idle else { return nil }
        let frame = window.convertToScreen(convert(bounds, to: nil))
        let direction = gaze.live(at: time, pointer: followsPointer ? NSEvent.mouseLocation : nil,
                                  frame: frame, screen: screen.frame, eyes: character.scene.eyePosition(in: frame), animateIdle: idle)
        return gaze.target == .neutral ? nil : direction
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
        let cursor = gazeDirection(at: now, in: window)
        character.rig.update(animation.parameters(delta: delta, phase: phase, level: level(),
                                                   cursor: cursor, reduceMotion: reduceMotion, animateIdle: animateIdle,
                                                   physicsStrength: physicsStrength, playback: playback,
                                                   eventRevision: eventRevision, event: event, speechActive: speechActive))
        guard let buffer = frames[slot].vertices,
              let command = character.scene.encode(to: texture, mask: mask, buffer: buffer) else { return }
        // Keep one sample of static poses. Refresh animated outlines at full
        // speed only near the pointer, not for every distant 60 fps frame.
        if let hitRegion, !texture.isFramebufferOnly,
           now >= nextDistantSample || settleUntil != nil || window.frame.insetBy(dx: -100, dy: -100).contains(NSEvent.mouseLocation) {
            character.scene.painter.encodeSilhouette(of: texture, into: command, region: hitRegion)
            nextDistantSample = now + 0.4
        }
        command.present(frame)
        command.commit()
        frames[slot].command = command
    }
}
