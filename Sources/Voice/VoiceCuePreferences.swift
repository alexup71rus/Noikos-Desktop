import SwiftUI

@MainActor
struct VoiceCuePreferences: View {
    @ObservedObject private var dialogue: VoiceDialogue
    @ObservedObject private var cues: VoiceCueSettings
    @Environment(\.dismiss) private var dismiss
    @State private var selectedCue: VoiceCue = .thinking
    @State private var draft: String?

    private static let phraseLimit = VoiceDefaults.shared.settings.phraseLimit
    private static let characterLimit = VoiceDefaults.shared.settings.characterLimit

    init(dialogue: VoiceDialogue) {
        self.dialogue = dialogue
        self.cues = dialogue.usesGPTLive ? dialogue.liveCues : dialogue.cues
    }

    private var language: String { dialogue.usesGPTLive ? dialogue.liveLanguage : dialogue.choice.language }
    private var events: [VoiceCue] {
        dialogue.usesGPTLive ? VoiceDefaults.shared.settings.live.events : VoiceCue.editable
    }
    private var cue: VoiceCue { events.contains(selectedCue) ? selectedCue : events[0] }

    private var eventEnabled: Binding<Bool> {
        Binding(get: { cues.isEnabled(cue, language: language) },
                set: { cues.setEnabled($0, for: cue, language: language) })
    }

    private var text: Binding<String> {
        Binding(get: { draft ?? cues.phrases(for: cue, language: language).joined(separator: "\n") },
                set: { value in
                    draft = value
                    let lines = DraftLines(value)
                    if lines.error == nil, lines.phrases != cues.phrases(for: cue, language: language) {
                        cues.set(lines.phrases, for: cue, language: language)
                    }
                })
    }

    var body: some View {
        let lines = DraftLines(text.wrappedValue)
        VStack(spacing: 0) {
            HStack {
                Label("Промежуточные реплики", systemImage: "quote.bubble")
                    .font(.title2.weight(.semibold))
                Spacer()
                Toggle("Озвучивать", isOn: $cues.enabled)
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("VoiceCuesEnabled")
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
            Divider()

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("Событие", selection: Binding(get: { cue }, set: { selectedCue = $0 })) {
                        ForEach(events, id: \.self) { event in
                            Text(event.title).tag(event)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(lines.error != nil)
                    .accessibilityIdentifier("VoiceCueEvent")
                    Spacer()
                    Toggle("Озвучивать событие", isOn: eventEnabled)
                        .toggleStyle(.switch)
                        .disabled(!cues.enabled)
                        .accessibilityIdentifier("VoiceCueEventEnabled")
                }

                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text(VoiceDefaults.shared.language(language).name).fontWeight(.medium)
                        Spacer()
                        Button("Восстановить стандартные") {
                            cues.reset(cue, language: language)
                            draft = nil
                        }
                        .buttonStyle(AccentLinkStyle())
                        .disabled(!cues.isCustom(cue, language: language) && lines.error == nil)
                        .accessibilityIdentifier("VoiceCueReset")
                    }

                    TextEditor(text: text)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .padding(5)
                        .frame(height: 124)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.25)))
                        .accessibilityLabel("Варианты реплики")
                        .accessibilityIdentifier("VoiceCuePhrases")

                    HStack(alignment: .firstTextBaseline) {
                        if let error = lines.error {
                            Text(error).foregroundStyle(.red)
                                .accessibilityIdentifier("VoiceCueValidation")
                        } else {
                            Text("Одна фраза на строку, до \(Self.characterLimit) символов. Пустой список — тишина.")
                        }
                        Spacer()
                        Text("\(lines.phrases.count) / \(Self.phraseLimit)").monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    Text(dialogue.usesGPTLive
                         ? "Во время проверки выбранная реплика отправляется в OpenAI."
                         : "Списки реплик сохраняются отдельно для каждого языка.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Готово") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(lines.error != nil)
                        .accessibilityIdentifier("VoiceCuesDone")
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
        }
        .frame(width: 520)
        .interactiveDismissDisabled(lines.error != nil)
        .onChange(of: selectedCue) { draft = nil }
        .onChange(of: language) { draft = nil }
        .onChange(of: dialogue.usesGPTLive) { draft = nil }
    }

    @MainActor
    private struct DraftLines {
        let phrases: [String]
        let error: String?

        init(_ text: String) {
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            phrases = lines.filter { !$0.isEmpty }
            if let index = lines.firstIndex(where: { $0.count > VoiceCuePreferences.characterLimit }) {
                error = "Строка \(index + 1) длиннее \(VoiceCuePreferences.characterLimit) символов."
            } else if phrases.count > VoiceCuePreferences.phraseLimit {
                error = "Можно сохранить до \(VoiceCuePreferences.phraseLimit) фраз."
            } else {
                error = nil
            }
        }
    }
}
