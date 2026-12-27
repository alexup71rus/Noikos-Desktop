import SwiftUI

struct DialogueBar: View {
    @ObservedObject var dialogue: VoiceDialogue
    let approval: Bool
    var quick = false

    private var title: String {
        switch dialogue.stage {
        case .ready: "Слушаю…"
        case .starting: dialogue.usesGPTLive ? "Подключаю GPT Live…" : "Включаю микрофон…"
        case .listening: dialogue.partial.isEmpty
            ? (dialogue.automatic ? "Слушаю…" : "Отпустите, чтобы отправить")
            : dialogue.partial
        case .finishing: "Распознаю…"
        case .waiting: approval ? "Нужно подтверждение" : "Готовлю ответ…"
        case .speaking: "Отвечаю…"
        case .off: ""
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            DialogueMeter(dialogue: dialogue)
            let live = quick && dialogue.usesGPTLive && !dialogue.holding
            let words = live && !dialogue.caption.text.isEmpty ? dialogue.caption.text : title
            let user = live && !dialogue.caption.reply && !dialogue.caption.text.isEmpty
            let prefix = user ? Text(Image(systemName: "mic.fill")) + Text(" ") : Text("")
            (prefix + Text(verbatim: SpokenText.tail(words, limit: quick ? (live ? 76 : 58) : 120)))
                .foregroundStyle(user ? Color.userCaption : .primary)
                .fontWeight(live && dialogue.caption.reply ? .medium : .regular)
                .lineLimit(quick ? 3 : 2, reservesSpace: live).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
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
        }.padding(.horizontal, 4)
    }
}

private struct DialogueMeter: View {
    let dialogue: VoiceDialogue
    @State private var level = 0.0

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<9, id: \.self) { i in
                let weight = 1 - abs(Double(i - 4)) / 6
                Capsule().fill(Color.accentForeground)
                    .frame(width: 3, height: 4 + level * (i % 2 == 0 ? 28 : 16) * weight)
            }
        }
        .onReceive(dialogue.levels) { level = $0 }
        .animation(.easeOut(duration: 0.1), value: level)
        .frame(height: 34)
        .accessibilityHidden(true)
    }
}
