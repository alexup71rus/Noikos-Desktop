import AppKit
import SwiftUI

/// Use screen coordinates. Changing the editor to the recording bar resizes
/// the quick panel and can even remove the original control before mouse-up.
struct VoiceDrag {
    let origin: CGPoint

    func locks(at position: CGPoint) -> Bool {
        let rise = position.y - origin.y
        return rise >= 46 && rise > abs(position.x - origin.x)
    }
}

@MainActor
final class VoicePointer {
    private weak var source: NSWindow?
    private var monitor: Any?
    private var watchdog: Task<Void, Never>?

    func track(from event: NSEvent, in window: NSWindow, dialogue: VoiceDialogue) {
        stop()
        source = window
        let drag = VoiceDrag(origin: window.convertPoint(toScreen: event.locationInWindow))
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self, weak dialogue] next in
            guard let self, let dialogue, dialogue.activation == .pointer, dialogue.holding else {
                self?.stop()
                return next
            }
            let point = next.window?.convertPoint(toScreen: next.locationInWindow) ?? NSEvent.mouseLocation
            if drag.locks(at: point) {
                self.stop()
                dialogue.lockConversation()
            } else if next.type == .leftMouseUp {
                self.stop()
                if next.timestamp - event.timestamp < 0.12 { dialogue.cancelShortTap() }
                else { dialogue.finishPhrase() }
            }
            return nil
        }
        // AppKit may route release to a system panel (including microphone permission).
        // Never start a permanent recording or send a fragment after losing that event.
        watchdog = Task { [weak self, weak dialogue] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                guard let self, let dialogue, dialogue.holding, dialogue.activation == .pointer else {
                    self?.stop()
                    return
                }
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    self.stop()
                    dialogue.end()
                    return
                }
            }
        }
    }

    func cancelIfTracking(window: NSWindow, dialogue: VoiceDialogue) {
        guard source === window else { return }
        stop()
        if dialogue.activation == .pointer && dialogue.holding { dialogue.end() }
    }

    func stop() {
        source = nil
        watchdog?.cancel()
        watchdog = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    isolated deinit { stop() }
}

struct VoiceHoldButton: NSViewRepresentable {
    @EnvironmentObject private var app: ApplicationController
    @Environment(\.isEnabled) private var enabled
    let symbol: String

    final class Control: NSButton {
        weak var controller: ApplicationController?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled, let window, let controller else { return }
            if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
            controller.startHold(.pointer)
            if controller.dialogue.holding && controller.dialogue.activation == .pointer {
                controller.voicePointer.track(from: event, in: window, dialogue: controller.dialogue)
            }
        }

        @objc func startLive() { controller?.toggleDialogue() }
        @objc func settings() { controller?.openSettings(.voice) }

        private func actions() -> NSMenu {
            let menu = NSMenu()
            menu.addItem(withTitle: "Начать Live", action: #selector(startLive), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Настройки голоса…", action: #selector(settings), keyEquivalent: "").target = self
            return menu
        }

        override func rightMouseDown(with event: NSEvent) {
            NSMenu.popUpContextMenu(actions(), with: event, for: self)
        }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled else { return false }
            return actions().popUp(positioning: nil, at: .zero, in: self)
        }

        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    }

    func makeNSView(context: Context) -> Control {
        let view = Control(frame: NSRect(x: 0, y: 0, width: 33, height: 33))
        view.isBordered = false
        view.bezelStyle = .regularSquare
        view.title = ""
        view.focusRingType = .exterior
        view.imagePosition = .imageOnly
        view.contentTintColor = .white
        view.imageScaling = .scaleNone
        view.setAccessibilityIdentifier("StartDialogue")
        view.setAccessibilityLabel("Записать голосовое сообщение")
        view.setAccessibilityHelp("Удерживайте для записи. Потяните вверх для Live. Для выбора действия откройте меню.")
        view.toolTip = "Удерживайте для записи. Потяните вверх для Live."
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Control, context: Context) -> CGSize? {
        CGSize(width: 33, height: 33)
    }

    func updateNSView(_ view: Control, context: Context) {
        view.controller = app
        view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .semibold))
        view.isEnabled = enabled
        view.alphaValue = enabled ? 1 : 0.44
        view.needsDisplay = true
    }
}
