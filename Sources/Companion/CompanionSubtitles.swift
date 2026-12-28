import AppKit

@MainActor
final class CompanionSubtitles {
    struct Placement {
        let frame: CGRect
        let above: Bool
        let anchorX: CGFloat

        private static let displayMargin = 6.0

        static func captionWidth(in visible: CGRect) -> CGFloat {
            min(432, visible.width - 2 * displayMargin)
        }

        static func fit(companion: CGRect, visible: CGRect, requiredHeight: CGFloat, wasAbove: Bool = true) -> Self {
            let overlap = companion.intersection(visible)
            let companion = overlap.isEmpty ? companion : overlap
            let area = visible.insetBy(dx: displayMargin, dy: displayMargin)
            let gap = 2.0
            let width = captionWidth(in: visible)
            let height = min(area.height, requiredHeight)
            let aboveRoom = area.maxY - companion.maxY - gap
            let belowRoom = companion.minY - area.minY - gap

            if max(aboveRoom, belowRoom) < height {
                let leftRoom = companion.minX - area.minX - gap
                let rightRoom = area.maxX - companion.maxX - gap
                if max(leftRoom, rightRoom) >= width {
                    let x = rightRoom >= leftRoom ? companion.maxX + gap : companion.minX - gap - width
                    let y = min(area.maxY - height, max(area.minY, companion.midY - height / 2))
                    return Self(frame: CGRect(x: x, y: y, width: width, height: height), above: wasAbove, anchorX: width / 2)
                }
            }

            let above: Bool
            if aboveRoom >= height + (wasAbove ? 0 : 14) {
                above = true
            } else if belowRoom >= height {
                above = false
            } else {
                above = aboveRoom >= height || aboveRoom >= belowRoom + (wasAbove ? -12 : 12)
            }
            let x = min(area.maxX - width, max(area.minX, companion.midX - width / 2))
            let y = above ? companion.maxY + gap : companion.minY - gap - height
            return Self(frame: CGRect(x: x, y: min(area.maxY - height, max(area.minY, y)),
                                      width: width, height: height), above: above, anchorX: companion.midX - x)
        }
    }

    private let panel = SubtitlePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: true)
    private let content = CompanionSubtitleView()
    var spaceBehavior: NSWindow.CollectionBehavior {
        get { panel.collectionBehavior }
        set { if panel.collectionBehavior != newValue { panel.collectionBehavior = newValue } }
    }
    private var visible = false
    private var visibilityRevision = 0

    init() {
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = content
    }

    func show(_ text: String, reply: Bool, over companion: NSPanel) {
        spaceBehavior = companion.collectionBehavior
        content.setText(text, reply: reply)
        place(over: companion)
        guard !visible else { return }

        visible = true
        visibilityRevision += 1
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.level = companion.level
            panel.orderFrontRegardless()
        }
        fade(to: 1)
    }

    func reposition(over companion: NSPanel, on screen: NSScreen? = nil) {
        guard panel.isVisible else { return }
        place(over: companion, on: screen)
    }

    private func place(over companion: NSPanel, on screen: NSScreen? = nil) {
        guard let screen = screen ?? companion.screen ?? NSScreen.main else { return }
        let visibleFrame = screen.visibleFrame
        let height = content.requiredHeight(for: Placement.captionWidth(in: visibleFrame))
        let placement = Placement.fit(companion: companion.frame, visible: visibleFrame, requiredHeight: height,
                                      wasAbove: !panel.isVisible || content.above)
        content.above = placement.above
        content.anchorX = placement.anchorX
        if panel.frame != placement.frame { panel.setFrame(placement.frame, display: false) }
    }

    func hide() {
        guard visible else { return }
        visible = false
        visibilityRevision += 1
        let revision = visibilityRevision
        fade(to: 0) { [weak self] in
            guard let self, self.visibilityRevision == revision else { return }
            self.dismiss()
        }
    }

    func dismiss() {
        visible = false
        visibilityRevision += 1
        panel.orderOut(nil)
        panel.alphaValue = 0
        content.setText("", reply: false)
    }

    private func fade(to alpha: CGFloat, completion: (@MainActor () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            panel.animator().alphaValue = alpha
        } completionHandler: {
            Task { @MainActor in completion?() }
        }
    }
}

private final class SubtitlePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class CompanionSubtitleView: NSView {
    // The panel floats over arbitrary content, independently of the app's appearance.
    private static let microphone = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        .flatMap { $0.withSymbolConfiguration(.init(paletteColors: [.init(srgbRed: 0.83, green: 0.77, blue: 1, alpha: 1)])) }
    private let storage = NSTextStorage()
    private let textLayout = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)
    private let horizontalPadding = 13.0
    private let verticalPadding = 7.0
    private let shadowPadding = 8.0
    private var symbolWidth: CGFloat { reply ? 0 : 20 }
    private var reply = false
    private var text = ""
    var above = true {
        didSet { if oldValue != above { needsDisplay = true } }
    }
    var anchorX: CGFloat = 0 {
        didSet { if oldValue != anchorX { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        container.lineFragmentPadding = 0
        textLayout.addTextContainer(container)
        storage.addLayoutManager(textLayout)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    func setText(_ text: String, reply: Bool) {
        guard self.text != text || self.reply != reply else { return }
        self.text = text
        self.reply = reply
        setLayoutWidth(bounds.width)
        setAccessibilityLabel(reply ? "Ответ модели" : "Ваша речь")
        setAccessibilityValue(text)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2
        let color = reply ? NSColor.white : NSColor(srgbRed: 0.85, green: 0.84, blue: 0.90, alpha: 1)
        storage.setAttributedString(NSAttributedString(string: String(text.suffix(1600)), attributes: [
            .font: NSFont.systemFont(ofSize: reply ? 15 : 14, weight: reply ? .semibold : .regular),
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]))
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        setLayoutWidth(newSize.width)
        needsDisplay = true
    }

    func requiredHeight(for width: CGFloat) -> CGFloat {
        setLayoutWidth(width)
        textLayout.ensureLayout(for: container)
        return ceil(textLayout.usedRect(for: container).maxY) + 2 * (verticalPadding + shadowPadding)
    }

    private func setLayoutWidth(_ width: CGFloat) {
        let available = max(1, width - 2 * (horizontalPadding + shadowPadding) - symbolWidth)
        guard container.containerSize.width != available else { return }
        container.containerSize = CGSize(width: available, height: .greatestFiniteMagnitude)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard storage.length > 0 else { return }
        let glyphs = textLayout.glyphRange(for: container)
        var lines: [(rect: CGRect, range: NSRange)] = []
        textLayout.enumerateLineFragments(forGlyphRange: glyphs) { _, rect, _, range, _ in
            lines.append((rect, range))
        }
        guard let last = lines.last else { return }
        let available = bounds.height - 2 * (verticalPadding + shadowPadding)
        let displayed = lines.reversed().prefix {
            ceil(last.rect.maxY - $0.rect.minY) <= available
        }
        guard let first = displayed.last else { return }
        let textRect = displayed.reduce(CGRect.null) { $0.union($1.rect) }
        let plateWidth = ceil(textRect.width) + 2 * horizontalPadding + symbolWidth
        let plateHeight = ceil(textRect.height) + 2 * verticalPadding
        let top = above ? bounds.height - shadowPadding - plateHeight : shadowPadding
        let left = min(bounds.width - shadowPadding - plateWidth, max(shadowPadding, anchorX - plateWidth / 2))
        let plate = CGRect(x: left, y: top, width: plateWidth, height: plateHeight)
        let radius: CGFloat = reply ? 10 : min(17, plate.height / 2)
        let outline = NSBezierPath(roundedRect: plate, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(reply ? 0.30 : 0.15)
        shadow.shadowBlurRadius = 5
        shadow.shadowOffset = CGSize(width: 0, height: -2)
        shadow.set()
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        NSColor(srgbRed: 0.065, green: 0.052, blue: 0.105, alpha: solid ? 1 : (reply ? 0.94 : 0.73)).setFill()
        outline.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(reply ? 0.13 : 0.23).setStroke()
        outline.lineWidth = 0.7
        outline.stroke()

        if !reply {
            let rect = CGRect(x: plate.minX + horizontalPadding, y: plate.midY - 7, width: 12, height: 14)
            Self.microphone?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                                  respectFlipped: true, hints: nil)
        }
        let range = NSUnionRange(first.range, last.range)
        let origin = CGPoint(x: plate.midX + (symbolWidth - container.containerSize.width) / 2,
                             y: plate.minY + verticalPadding - first.rect.minY)
        textLayout.drawGlyphs(forGlyphRange: range, at: origin)
    }
}
