import SwiftUI

/// One scale with more room for short intervals. The two thumbs may coincide
/// to select a fixed delay. Drag left or right to separate them again.
struct CommentIntervalSlider: View {
    @Binding var interval: ClosedRange<Int>
    @State private var dragging: Handle?
    enum Handle { case lower, upper }
    static let steps = ScreenRequestDefaults.current.comments.intervalSteps

    static func label(_ seconds: Int) -> String {
        let minutes = seconds / 60, rest = seconds % 60
        if minutes == 0 { return "\(rest) с" }
        return rest == 0 ? "\(minutes) мин" : "\(minutes) мин \(rest) с"
    }

    static func index(_ seconds: Int) -> Int {
        steps.indices.min(by: { abs(steps[$0] - seconds) < abs(steps[$1] - seconds) }) ?? 0
    }

    static func move(_ handle: Handle, to index: Int, in current: ClosedRange<Int>) -> ClosedRange<Int> {
        let value = steps[min(steps.count - 1, max(0, index))]
        switch handle {
        case .lower: return min(value, current.upperBound)...current.upperBound
        case .upper: return current.lowerBound...max(value, current.lowerBound)
        }
    }

    private var value: String {
        let start = Self.label(interval.lowerBound)
        if interval.lowerBound == interval.upperBound { return start }
        return start + " – " + Self.label(interval.upperBound)
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Интервал проверок")
                Spacer()
                Text(value).monospacedDigit().foregroundStyle(Color.accentForeground)
                    .accessibilityIdentifier("ScreenCommentInterval")
            }
            .font(.callout)
            GeometryReader { proxy in
                let inset: CGFloat = 9
                let step = max(1, proxy.size.width - 2 * inset) / CGFloat(Self.steps.count - 1)
                let left = inset + CGFloat(Self.index(interval.lowerBound)) * step
                let right = inset + CGFloat(Self.index(interval.upperBound)) * step
                ZStack(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.22)).frame(height: 5).padding(.horizontal, inset)
                    Capsule().fill(Color.actionFill).frame(width: right - left, height: 5).offset(x: left)
                    thumb(.lower, at: left)
                    thumb(.upper, at: right)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    let x = event.location.x
                    if dragging == nil {
                        if left == right && abs(event.startLocation.x - left) < inset {
                            guard abs(event.translation.width) >= 1 else { return }
                            dragging = event.translation.width < 0 ? .lower : .upper
                        } else {
                            dragging = x < (left + right) / 2 ? .lower : .upper
                        }
                    }
                    guard let dragging else { return }
                    interval = Self.move(dragging, to: Int(((x - inset) / step).rounded()), in: interval)
                }.onEnded { _ in dragging = nil })
            }
            .frame(height: 24)
        }
        .padding(.top, 4)
    }

    private func thumb(_ handle: Handle, at position: CGFloat) -> some View {
        let seconds = handle == .lower ? interval.lowerBound : interval.upperBound
        return Circle().fill(.white)
            .shadow(color: .black.opacity(0.24), radius: 1.5, y: 1)
            .frame(width: 16, height: 16)
            .scaleEffect(dragging == handle ? 1.12 : 1)
            .offset(x: position - 8)
            .accessibilityElement()
            .accessibilityLabel(handle == .lower ? "Минимальный интервал" : "Максимальный интервал")
            .accessibilityValue(Self.label(seconds))
            .accessibilityAdjustableAction { direction in
                let shift = direction == .increment ? 1 : -1
                interval = Self.move(handle, to: Self.index(seconds) + shift, in: interval)
            }
    }
}
