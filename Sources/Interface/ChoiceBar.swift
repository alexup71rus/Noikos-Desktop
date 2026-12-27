import SwiftUI

/// Shared selection and keyboard behaviour for page and settings controls.
struct ChoiceBar<Choice: Hashable, Content: View>: View {
    let title: String
    let choices: [Choice]
    @Binding var selection: Choice
    var compact = false
    @ViewBuilder let content: (Choice) -> Content
    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @State private var hovered: Choice?
    @FocusState private var focused: Choice?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(choices, id: \.self) { value in
                let active = selection == value
                Button {
                    selection = value
                } label: {
                    content(value)
                        .font(.system(size: compact ? 12 : 13, weight: active ? .semibold : .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: compact ? 26 : 31)
                        .foregroundStyle(active ? Color.selectedLabel :
                            Color.primary.opacity(hovered == value || contrast == .increased ? 1 : 0.82))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focused($focused, equals: value)
                .background {
                    if active {
                        Capsule().fill(Color.selectedSurface)
                            .overlay(Capsule().strokeBorder(Color.accentForeground.opacity(contrast == .increased ? 1 : 0.12)))
                            .matchedGeometryEffect(id: "selection", in: indicator)
                    } else if hovered == value {
                        Capsule().fill(.primary.opacity(0.05))
                    }
                }
                .onHover { inside in
                    if inside { hovered = value }
                    else if hovered == value { hovered = nil }
                }
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(compact ? 2 : 3)
        .background(.primary.opacity(0.055), in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(contrast == .increased ? 0.36 : 0.055))
            .allowsHitTesting(false))
        .opacity(enabled ? 1 : 0.62)
        .animation(reduceMotion ? nil : .snappy(duration: 0.23), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .onChange(of: selection) { _, value in
            if focused != nil { focused = value }
        }
        .onMoveCommand { direction in
            guard let index = choices.firstIndex(of: selection) else { return }
            if direction == .left, index > choices.startIndex { selection = choices[index - 1] }
            if direction == .right, index + 1 < choices.endIndex { selection = choices[index + 1] }
        }
    }
}
