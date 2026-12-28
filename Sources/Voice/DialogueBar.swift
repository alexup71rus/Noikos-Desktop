import SwiftUI

struct DialogueBar: View {
    @ObservedObject var dialogue: VoiceDialogue
    let approval: Bool
    var quick = false

    private var title: String {
        switch dialogue.stage {
        case .ready: "Слушаю…"
        case .starting: dialogue.usesGPTLive ? "Подключаю GPT Live…" : "Включаю микрофон…"
        case .listening: dialogue.automatic ? "Слушаю…" : "Отпустите, чтобы отправить"
        case .finishing: "Распознаю…"
        case .waiting: approval ? "Нужно подтверждение" : dialogue.progressText ?? "Готовлю ответ…"
        case .speaking: dialogue.progressText ?? "Отвечаю…"
        case .off: ""
        }
    }

    @ViewBuilder private var label: some View {
        // Keep GPT Live captions readable when the quick panel is the only open window.
        let live = quick && dialogue.usesGPTLive && !dialogue.holding
        let caption = dialogue.caption
        if live && !caption.text.isEmpty && caption.text != dialogue.progressText {
            let prefix = caption.reply ? Text("") : Text(Image(systemName: "mic.fill")) + Text(" ")
            (prefix + Text(verbatim: SpokenText.tail(caption.text, limit: 76)))
                .fontWeight(caption.reply ? .medium : .regular)
                .foregroundStyle(caption.reply ? Color.primary : Color.userCaption)
                .lineLimit(3).truncationMode(.head)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 5)
        } else if dialogue.stage == .listening && !dialogue.partial.isEmpty {
            let fragment = SpokenText.tail(dialogue.partial, limit: quick ? 76 : 120)
            let words = fragment.split(whereSeparator: \.isWhitespace)
            // Measure actual word boundaries in the available space, allowing for the Live hint.
            ViewThatFits(in: .horizontal) {
                Text(verbatim: fragment).fixedSize()
                ForEach(words.indices.dropFirst(), id: \.self) { index in
                    Text(verbatim: "… " + words[index...].joined(separator: " ")).fixedSize()
                }
                Text(verbatim: fragment).truncationMode(.head)
            }
            .fontWeight(.medium).lineLimit(1)
            .accessibilityLabel(dialogue.partial)
        } else {
            Text(verbatim: title).fontWeight(.medium).lineLimit(1).minimumScaleFactor(0.9)
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            label.frame(maxWidth: .infinity, alignment: .leading)
            if dialogue.holding && dialogue.activation == .pointer {
                Label("Live", systemImage: "arrow.up")
                    .font(.callout.weight(.medium)).foregroundStyle(Color.accentForeground)
                    .fixedSize().padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Color.accentForeground.opacity(0.10), in: Capsule())
                    .accessibilityLabel("Потяните вверх, чтобы начать Live")
            } else if dialogue.automatic {
                if !dialogue.usesGPTLive {
                    switch dialogue.stage {
                    case .listening:
                        RoundButton("arrow.up", "Отправить фразу  ↩", action: dialogue.finishPhrase)
                    case .speaking:
                        RoundButton(dialogue.recognizer.symbol, "Перебить и говорить", action: dialogue.interrupt)
                    case .waiting where !approval:
                        RoundButton("stop.fill", "Прервать ответ и продолжить разговор", action: dialogue.interrupt)
                    default: EmptyView()
                    }
                }
                Button { dialogue.end() } label: {
                    Image(systemName: "phone.down.fill").foregroundStyle(.white)
                        .frame(width: 35, height: 35).background(Color(nsColor: DesktopPalette.hangUp), in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Завершить разговор  Esc")
                .accessibilityLabel("Завершить разговор")
                .accessibilityIdentifier("EndDialogue")
            } else {
                RoundButton(dialogue.holding ? "xmark" : "stop.fill",
                            dialogue.holding ? "Отменить запись" : "Остановить", action: dialogue.end)
                    .accessibilityIdentifier("EndDialogue")
            }
        }
        .padding(.leading, quick ? 11 : 8)
        .padding(.trailing, quick ? 0 : 2)
        .frame(minHeight: 35)
    }
}

/// Draw across the straight section of the composer's rim. The meter never
/// participates in sizing the text, panel or hit targets.
struct DialogueMeter: View {
    @ObservedObject var dialogue: VoiceDialogue
    let quick: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var level = 0.0

    var body: some View {
        let waiting = [.starting, .waiting, .finishing].contains(dialogue.stage)
        let animate = !reduceMotion && (waiting || level > 0.01)
        let height: CGFloat = quick ? 12 : 18
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animate)) { tick in
            let time = animate ? tick.date.timeIntervalSinceReferenceDate : 0
            let phase = time * (waiting ? 2.4 : 5)
            let amplitude = waiting ? 0.52 : min(1, sqrt(level))
            Canvas { context, size in
                let color = Color.accentForeground
                let tint = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [.clear, color.opacity(0.65), color, color.opacity(0.65), .clear]),
                    startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0))
                let radius = (size.height - 2) * 0.5
                let center = waiting ? 0.5 + 0.33 * sin(phase * 0.55) : 0.5
                var line = Path(), echo = Path()
                let samples = max(1, Int(size.width / 2))
                for i in 0...samples {
                    let x = Double(i) / Double(samples)
                    let spread = (x - center) * (waiting ? 8 : 4)
                    let envelope = exp(-spread * spread) * amplitude * radius
                    let angle = (x - center) * 10 * .pi
                    let a = CGPoint(x: x * size.width, y: size.height / 2 + envelope * sin(angle + phase))
                    let b = CGPoint(x: a.x, y: size.height / 2 + 0.7 * envelope * sin(angle * 1.3 - phase))
                    if i == 0 { line.move(to: a); echo.move(to: b) }
                    else { line.addLine(to: a); echo.addLine(to: b) }
                }
                context.stroke(line, with: tint, lineWidth: 1.7)
                context.opacity = 0.42
                context.stroke(echo, with: tint, lineWidth: 1.2)
            }
        }
        .frame(height: height)
        .padding(.horizontal, quick ? 20 : 28)
        .offset(y: 0.5 - height / 2)
        .onReceive(dialogue.levels) { level = max(0, $0) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
