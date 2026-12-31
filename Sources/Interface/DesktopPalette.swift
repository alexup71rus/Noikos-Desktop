import Combine
import SwiftUI

// Accented text and solid controls have different contrast requirements.
// Resolve against each window's appearance, including during a live theme change.
enum DesktopPalette {
    static func color(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    static let accent = color(0x5E39BB, 0xCDBBFF)
    static let action = color(0x7044D9, 0x7850DB)
    static let sidebarText = color(0x25232D, 0xE7E4EF)
    static let selectedText = color(0x482197, 0xF1EAFF)
    static let selection = color(0xE6DDFF, 0x493770)
    static let highlight = color(0xDACCFF, 0x563F89)
    static let bubble = color(0xEEE9FF, 0x3E325C)
    static let warning = color(0x884704, 0xFFCA85)
    static let danger = color(0xB02244, 0xFFA3B1)
    static let hangUp = color(0xC3274A, 0xC42B50)
    static let caption = color(0x52505F, 0xC2BDCF)
}

extension Color {
    static let accentForeground = Color(nsColor: DesktopPalette.accent)
    static let actionFill = Color(nsColor: DesktopPalette.action)
    static let sidebarLabel = Color(nsColor: DesktopPalette.sidebarText)
    static let selectedLabel = Color(nsColor: DesktopPalette.selectedText)
    static let selectedSurface = Color(nsColor: DesktopPalette.selection)
    static let messageSurface = Color(nsColor: DesktopPalette.bubble)
    static let warningText = Color(nsColor: DesktopPalette.warning)
    static let errorText = Color(nsColor: DesktopPalette.danger)
    static let userCaption = Color(nsColor: DesktopPalette.caption)
    static let reasoningForeground = Color(nsColor: DesktopPalette.color(0x70408E, 0xE3B2FF))
    static let toolsForeground = Color(nsColor: DesktopPalette.color(0x006961, 0x6CE1CF))
}

extension View {
    func desktopPalette() -> some View {
        accentColor(.actionFill).tint(.accentForeground)
            .focusEffectDisabled()
    }
}

/// Keep the key view loop intact. Highlight only deliberate keyboard navigation,
/// never a sheet's automatically assigned first responder or a mouse click.
@MainActor
final class DesktopKeyboardFocus {
    private final class Highlight: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            let radius = min(bounds.height / 2, 8)
            DesktopPalette.action.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.38 : 0.21).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
    }

    private let highlight = Highlight()
    private weak var window: NSWindow?
    private var observers = Set<AnyCancellable>()

    func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if window != nil { clear() }
        case .keyDown:
            guard !event.modifierFlags.contains(.command),
                  let window = event.window, !(window is NSSavePanel),
                  window.isKeyWindow, self.window !== window else { return }
            let arrow = (123...126).contains(event.keyCode) && !(window.firstResponder is NSTextView)
            guard event.keyCode == 48 || arrow else { return }
            follow(window)
        default:
            break
        }
    }

    private func follow(_ window: NSWindow) {
        clear()
        self.window = window
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: window)
            .sink { [weak self] _ in self?.clear() }.store(in: &observers)
        window.publisher(for: \.firstResponder)
            .receive(on: RunLoop.main)
            .sink { [weak self, weak window] _ in
                guard let self, let window, self.window === window else { return }
                self.display(in: window)
            }.store(in: &observers)
    }

    private func display(in window: NSWindow) {
        highlight.removeFromSuperview()
        // Text editors already show the insertion point or selection.
        guard let view = window.firstResponder as? NSView, view !== window.contentView,
              !(view is NSTextView), !(view is NSScrollView), !view.bounds.isEmpty, view.window === window else { return }
        highlight.frame = view.bounds
        highlight.autoresizingMask = [.width, .height]
        highlight.setAccessibilityElement(false)
        view.addSubview(highlight)
    }

    private func clear() {
        highlight.removeFromSuperview()
        observers.removeAll()
        window = nil
    }
}
