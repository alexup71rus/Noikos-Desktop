import AppKit
import XCTest
@testable import SuperGemDesktop

final class DesktopPaletteTests: XCTestCase {
    private func luminance(_ color: NSColor) -> CGFloat {
        guard let rgb = color.usingColorSpace(.sRGB) else {
            XCTFail("Expected an sRGB color")
            return 0
        }
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }

    private func contrast(_ text: NSColor, _ surface: NSColor) -> CGFloat {
        let a = luminance(text), b = luminance(surface)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    @MainActor func testSelectionAndActionsStayLegibleWhenAppearanceChanges() throws {
        let names: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
        for name in names {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                XCTAssertGreaterThanOrEqual(contrast(DesktopPalette.selectedText, DesktopPalette.selection), 7, name.rawValue)
                XCTAssertGreaterThanOrEqual(contrast(DesktopPalette.sidebarText, .windowBackgroundColor), 7, name.rawValue)
                XCTAssertGreaterThanOrEqual(contrast(DesktopPalette.selectedText, DesktopPalette.highlight), 4.5, name.rawValue)
                for fill in [DesktopPalette.action, DesktopPalette.hangUp] {
                    XCTAssertGreaterThanOrEqual(contrast(.white, fill), 4.5, name.rawValue)
                }
                for text in [DesktopPalette.accent, DesktopPalette.caption, DesktopPalette.warning, DesktopPalette.danger] {
                    XCTAssertGreaterThanOrEqual(contrast(text, .textBackgroundColor), 4.5, name.rawValue)
                }
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                XCTAssertEqual(luminance(DesktopPalette.selectedText) > luminance(DesktopPalette.selection), isDark)
            }
        }
    }

    @MainActor func testSubtitleChangesSpeakerEvenWhenWordsAreIdentical() {
        let view = CompanionSubtitleView()
        let text = "Да, всё верно."
        view.setFrameSize(NSSize(width: 350, height: 100))
        view.setText(text, reply: false)
        let userHeight = view.requiredHeight(for: 350)
        XCTAssertEqual(view.accessibilityLabel(), "Ваша речь")
        view.setText(text, reply: true)
        XCTAssertEqual(view.accessibilityLabel(), "Ответ модели")
        XCTAssertGreaterThan(view.requiredHeight(for: 350), userHeight)
        view.setText(text, reply: false)
        XCTAssertEqual(view.accessibilityLabel(), "Ваша речь")
        XCTAssertEqual(view.requiredHeight(for: 350), userHeight)
    }
}
