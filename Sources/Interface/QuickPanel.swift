import AppKit

enum QuickPanelLayout {
    static let width: CGFloat = 394
    static let top: CGFloat = 9
    static let bottom: CGFloat = 12
    static let side: CGFloat = 12
    static let header: CGFloat = 32
    static let gap: CGFloat = 6
    static let initialControls: CGFloat = 41

    static func size(available: CGSize, controls: CGFloat, transcript: CGFloat?) -> CGSize {
        let body = transcript.map { $0 + gap } ?? 0
        let height = top + header + gap + controls + bottom + body
        return CGSize(width: min(available.width - 16, width),
                      height: min(available.height - 16, 650, height))
    }
}

final class QuickPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var dismiss: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { dismiss?() }

    func position(below button: NSStatusBarButton) {
        guard let source = button.window, let screen = source.screen ?? NSScreen.main else { return }
        let anchor = source.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let x = min(max(visible.minX, anchor.midX - frame.width / 2), visible.maxX - frame.width)
        let top = min(visible.maxY, anchor.minY - 5)
        setFrameTopLeftPoint(NSPoint(x: x.rounded(), y: top.rounded()))
    }
}
