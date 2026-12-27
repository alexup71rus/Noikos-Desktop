import AppKit

/// A global modifier has no Carbon hot-key event. Sample only the modifier mask
/// and event counts, never other applications' key codes or typed characters.
struct OptionHold {
    enum Action { case start, send, cancel }

    struct Sample {
        let time: TimeInterval
        var flags: CGEventFlags
        var activity: UInt32
        var buttonDown = false

        static func current() -> Self {
            let state = CGEventSourceStateID.combinedSessionState
            let flags = CGEventSource.flagsState(state)
            let activity = CGEventSource.counterForEventType(state, eventType: .keyDown)
                &+ CGEventSource.counterForEventType(state, eventType: .leftMouseDown)
                &+ CGEventSource.counterForEventType(state, eventType: .rightMouseDown)
                &+ CGEventSource.counterForEventType(state, eventType: .otherMouseDown)
                &+ CGEventSource.counterForEventType(state, eventType: .scrollWheel)
            return .init(time: ProcessInfo.processInfo.systemUptime, flags: flags,
                         activity: activity, buttonDown: NSEvent.pressedMouseButtons != 0)
        }

        var option: Bool { flags.contains(.maskAlternate) }
        var chord: Bool { !flags.intersection([.maskCommand, .maskControl, .maskSecondaryFn, .maskShift]).isEmpty || buttonDown }
    }

    private var previous: Sample?
    private var began: TimeInterval?
    private(set) var recording = false

    mutating func update(_ sample: Sample) -> Action? {
        defer { previous = sample }
        guard let previous else { return nil }
        let disturbed = sample.activity != previous.activity || sample.chord
        if !sample.option || disturbed {
            began = nil
            guard recording else { return nil }
            recording = false
            return disturbed ? .cancel : .send
        }
        if !previous.option { began = sample.time }
        // A chord disarms the entire hold, even when its other keys come up first.
        guard let began, !recording, sample.time - began >= 0.16 else { return nil }
        recording = true
        return .start
    }
}
