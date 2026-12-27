import SwiftUI

/// Capture the window containing the command, even when it is itself a sheet.
/// A menu, popover or quick panel may briefly be the key window instead.
struct FilePanelHost: NSViewRepresentable {
    private final class Anchor {
        weak var view: NSView?
    }
    private let anchor = Anchor()

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }

    func present(_ panel: NSSavePanel, onSelection: @escaping (URL) -> Void) {
        guard let window = anchor.view?.window, window.isVisible else { return }
        guard window.attachedSheet == nil else {
            window.attachedSheet?.makeKeyAndOrderFront(nil)
            return
        }
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { onSelection(url) }
        }
    }
}
