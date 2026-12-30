import SwiftUI
import UniformTypeIdentifiers

enum ComposerAction: Equatable {
    case voice, send, stop, selectModel

    static func resolve(busy: Bool, draft: String, attachments: Bool, voiceEnabled: Bool,
                        direct: Bool, selected: Bool) -> Self {
        if busy { return .stop }
        if voiceEnabled && draft.isEmpty && !attachments && (direct || selected) {
            return .voice
        }
        return selected ? .send : .selectModel
    }
}

struct Composer: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    @ObservedObject var models: ModelCatalog
    @ObservedObject var voice: VoiceInput
    @ObservedObject var dialogue: VoiceDialogue
    var quick = false
    @State private var height: CGFloat = 23
    @State private var adding = false
    @State private var picking = false
    @State private var contextChange: ContextChangeConfirmation?

    private var canSend: Bool {
        !workspace.blocked && !models.checkingModel &&
        (!chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.attachments.isEmpty)
    }

    private func send() {
        if !models.hasSelection { app.openSettings(.models); return }
        guard canSend else { return }
        voice.stop()
        workspace.submit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: quick ? 7 : 10) {
            if dialogue.active {
                DialogueBar(dialogue: dialogue, approval: chat.approval != nil, quick: quick)
            } else {
                regularControls
            }
        }
        .padding(.horizontal, quick ? 6 : 12)
        .padding(.vertical, quick ? 4 : 12)
        .background {
            let frame = RoundedRectangle(cornerRadius: quick ? 20 : 23, style: quick ? .circular : .continuous)
            frame.fill(quick ? Color.primary.opacity(0.065) : Color(nsColor: .controlBackgroundColor))
                .overlay(frame.strokeBorder(.primary.opacity(quick ? 0.19 : 0.13), lineWidth: quick ? 0.75 : 1))
                .shadow(color: .black.opacity(quick ? 0 : 0.045), radius: 8, y: 3)
        }
        .overlay(alignment: .top) {
            if dialogue.active { DialogueMeter(dialogue: dialogue, quick: quick) }
        }
        .fileImporter(isPresented: $adding, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): workspace.attach(urls)
            case .failure(let error): workspace.message = error.localizedDescription
            }
        }
        .confirmContextChange($contextChange)
    }

    @ViewBuilder private var regularControls: some View {
        if chat.modelSupportsTools && (chat.selectedGroup != nil || chat.selectedSkill != nil) {
            selection
        }
        if !chat.attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(chat.attachments) { file in
                        HStack(spacing: 5) {
                            Image(systemName: file.jpeg == nil ? "doc.text" : "photo")
                            Text(file.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 140)
                            RoundButton("xmark", "Открепить файл", diameter: 19) {
                                chat.attachments.removeAll { $0.id == file.id }
                            }
                        }.font(.caption).padding(.leading, 9).padding(.trailing, 4).padding(.vertical, 4)
                        .background(.primary.opacity(0.06), in: Capsule())
                        .help(file.summary)
                    }
                }
            }
            .frame(height: 29)
            .padding(.horizontal, 4)
        }
        if quick {
            HStack(alignment: .center, spacing: 6) {
                options
                editor.padding(.vertical, 5)
                thinkingControl
                contextStatus
                control
            }
        } else {
            editor.padding(.horizontal, 8).padding(.top, 5)
            HStack(spacing: 6) {
                options
                if chat.modelSupportsTools && chat.toolsEnabled {
                    Button { picking.toggle() } label: {
                        Label("Навыки", systemImage: "square.stack.3d.up")
                            .font(.system(size: 12.5, weight: .medium))
                            .padding(.horizontal, 10).frame(height: 29)
                            .background(Color.messageSurface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(workspace.blocked)
                    .accessibilityIdentifier("ChooseSkill")
                    .popover(isPresented: $picking, arrowEdge: .top) {
                        SkillPicker(chat: chat, skills: workspace.skills, hub: workspace.hub)
                            .environmentObject(app)
                    }
                } else if chat.modelSupportsTools {
                    Button { chat.toolsEnabled = true } label: {
                        Label("Навыки", systemImage: "slash.circle")
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 10).frame(height: 29)
                            .background(.secondary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .disabled(workspace.blocked)
                    .help(chat.toolChangeAdvice ?? "Включить навыки и инструменты")
                    .accessibilityLabel("Включить инструменты")
                }
                thinkingControl
                Spacer(minLength: 2)
                contextStatus
                control
            }
        }
    }

    @ViewBuilder private var contextStatus: some View {
        if chat.compactingHistory {
            ProgressView().controlSize(.small).frame(width: 23, height: 23)
                .help("Сжимаю историю…").accessibilityLabel("Сжимаю историю")
        } else if let usage = chat.contextUsage {
            ContextGauge(usage: usage, estimated: models.isRemote, compactions: chat.memory.compressions)
        }
    }

    @ViewBuilder private var thinkingControl: some View {
        switch chat.capabilities.thinking {
        case .toggle:
            Button { chat.settings.thinking.toggle() } label: { thinkingIcon(enabled: chat.settings.thinking) }
                .buttonStyle(.plain)
                .help(chat.settings.thinking ? "Отключить рассуждения" : "Включить рассуждения")
                .accessibilityLabel("Рассуждения")
                .accessibilityValue(chat.settings.thinking ? "Включены" : "Выключены")
                .accessibilityIdentifier("ThinkingToggle")
        case .effort:
            Menu {
                Picker("Усилие", selection: $chat.settings.effort) {
                    ForEach(models.remoteProfile.reasoningLevels, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.inline)
            } label: {
                thinkingIcon(enabled: chat.settings.effort != .none && chat.settings.effort != .automatic)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: quick ? 32 : 30, height: quick ? 32 : 30)
            .help("Усилие рассуждений · \(chat.settings.effort.title)")
            .accessibilityLabel("Усилие рассуждений")
            .accessibilityValue(chat.settings.effort.title)
        case .always:
            thinkingIcon(enabled: true)
                .help("Рассуждения всегда включены для этой модели")
                .accessibilityLabel("Рассуждения всегда включены")
        case .none:
            EmptyView()
        }
    }

    private func thinkingIcon(enabled: Bool) -> some View {
        Image(systemName: "brain.head.profile")
            .font(.system(size: 15, weight: .medium))
            .frame(width: quick ? 32 : 30, height: quick ? 32 : 30)
            .foregroundStyle(enabled ? Color.selectedLabel : .secondary)
            .background(enabled ? Color.selectedSurface : Color.secondary.opacity(0.07), in: Circle())
            .contentShape(Circle())
    }

    private var editorPlaceholder: String {
        if voice.listening { return "Слушаю…" }
        if dialogue.showHoldHint { return quick ? "Удерживайте для записи" : "Удерживайте для записи • Потяните вверх для Live" }
        if chat.attachments.contains(where: { $0.jpeg != nil }) { return "Что узнать о фото?" }
        return "Сообщение"
    }

    private var editor: some View {
        MessageEditor(text: $chat.draft, height: $height, focus: workspace.focus,
                      maximumHeight: quick ? 94 : 144, editable: !workspace.switching && !voice.listening,
                      submit: send, attach: workspace.attach, pasteImage: workspace.attachImage)
            .frame(height: height)
            .overlay(alignment: .topLeading) {
                if chat.draft.isEmpty {
                    Text(editorPlaceholder)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary).padding(.top, 2).allowsHitTesting(false)
                }
            }
            .accessibilityHint("Return — отправить, Shift + Return — новая строка")
    }

    @ViewBuilder private var selection: some View {
        let skill = chat.availableSkills.first { $0.id == chat.selectedSkill }
        HStack(spacing: 5) {
            Image(systemName: chat.selectedGroup?.icon ?? skill?.icon ?? "puzzlepiece.extension")
            Text(chat.selectedGroup?.rawValue ?? skill?.title ?? "Навык").lineLimit(1)
            RoundButton("xmark", "Снять выбор", diameter: 18) { chat.selectedSkill = nil; chat.selectedGroup = nil }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Color.accentForeground)
        .padding(.vertical, 3).padding(.leading, 10).padding(.trailing, 5)
        .background(Color.accentForeground.opacity(0.1), in: Capsule()).padding(.leading, 4)
    }

    private var options: some View {
        Menu {
            Button { adding = true } label: { Label("Прикрепить файл…", systemImage: "paperclip") }
            Button(action: dictate) {
                Label(voice.listening ? "Завершить диктовку" : "Диктовать", systemImage: "mic")
            }
            if dialogue.enabled && !voice.listening {
                Button { app.toggleDialogue() } label: {
                    Label("Начать Live", systemImage: dialogue.symbol)
                }
            }
            if quick || chat.modelSupportsTools { Divider() }
            if quick {
                RoleMenu(roles: workspace.roles, select: { chat.selectRole($0, confirmIn: $contextChange) }, compact: true)
            }
            if quick && chat.modelSupportsTools && chat.toolsEnabled {
                Menu("Навыки", systemImage: "square.stack.3d.up") {
                    ForEach(chat.availableSkills) { skill in
                        Button { chat.selectedSkill = skill.id; chat.selectedGroup = nil; workspace.focus += 1 } label: {
                            Label(skill.title, systemImage: skill.icon)
                        }.disabled(!chat.isSkillAvailable(skill.id))
                    }
                    Divider()
                    Button("Настроить навыки…") { app.openSettings(.skills) }
                }
            }
            if chat.modelSupportsTools { toolsMenu }
        } label: {
            Group {
                if workspace.reading { ProgressView().controlSize(.small) }
                else {
                    Image(systemName: "plus").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.accentForeground)
                }
            }
            .frame(width: 32, height: 32)
            .background(quick ? Color.clear : Color.primary.opacity(0.05), in: Circle())
            .frame(width: 40, height: 40)
            .contentShape(Rectangle())
        }
        // The native borderless popup only accepts clicks on its intrinsic label.
        .menuIndicator(.hidden)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .padding(-4)
        .disabled(workspace.blocked)
        .accessibilityLabel("Вложения и инструменты")
        .accessibilityIdentifier("ComposerOptions")
    }

    private var toolsMenu: some View {
        Menu {
            if chat.toolsEnabled {
                let tools = chat.availableTools
                let groups = ToolGroup.allCases.filter { tools.contains(where: $0.includes) }
                if !groups.isEmpty {
                    Section("На один ответ") {
                        ForEach(groups, id: \.self) { group in
                            Button {
                                chat.selectedGroup = group
                                chat.selectedSkill = nil
                                workspace.focus += 1
                            } label: {
                                Label(group.rawValue, systemImage: group.icon)
                            }
                        }
                    }
                    Divider()
                }
            }
            Toggle("Включены", isOn: $chat.toolsEnabled)
            Button("Настроить…") { app.openSettings(.tools) }
        } label: {
            Label(chat.toolsEnabled ? "Инструменты" : "Инструменты выкл.", systemImage: "wrench.and.screwdriver")
        }
    }

    private func dictate() {
        dialogue.stopPreview()
        voice.toggle(in: workspace, language: dialogue.choice.language, microphoneUID: dialogue.microphoneUID)
    }

    @ViewBuilder private var control: some View {
        let action = ComposerAction.resolve(busy: chat.busy, draft: chat.draft, attachments: !chat.attachments.isEmpty,
                                            voiceEnabled: dialogue.enabled && !voice.listening, direct: dialogue.usesGPTLive,
                                            selected: models.hasSelection)
        if voice.listening {
            RoundButton("mic.slash.fill", "Завершить диктовку", diameter: 32, action: voice.stop)
                .foregroundStyle(Color.accentForeground)
        }
        let voiceBlocked = action == .voice && (workspace.blocked || (!dialogue.usesGPTLive && models.checkingModel))
        // Switch input handling immediately. Only the shared glyph animates.
        ZStack {
            if action == .voice {
                VoiceHoldButton()
                    .background(Color.actionFill, in: Circle())
                    .disabled(voiceBlocked)
            } else {
                sendControl(action)
            }
        }
        .frame(width: 33, height: 33)
        .overlay {
            ComposerGlyph(action: action, voiceSymbol: dialogue.symbol)
                .foregroundStyle(.white)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .opacity(voiceBlocked ? 0.5 : 1)
    }

    private func sendControl(_ action: ComposerAction) -> some View {
        let active = action != .send || canSend
        let label = chat.busy ? "Остановить ответ" : (!models.hasSelection ? "Выбрать модель" : "Отправить")
        return Button {
            if chat.busy { chat.stop() } else { send() }
        } label: {
            Circle().fill(Color.actionFill.opacity(active ? 1 : 0.44))
                .contentShape(Circle())
        }.buttonStyle(.plain)
        .disabled(!active)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("SendMessage")
    }
}

private struct ComposerGlyph: View {
    let action: ComposerAction
    let voiceSymbol: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch action {
        case .voice, .send:
            if voiceSymbol == "waveform" {
                WaveformArrow(progress: action == .voice ? 0 : 1)
                    .frame(width: 18, height: 18)
                    .animation(reduceMotion ? nil : .timingCurve(0.26, 0.02, 0.18, 1, duration: 0.24), value: action)
            } else {
                Image(systemName: action == .voice ? voiceSymbol : "arrow.up")
                    .font(.system(size: action == .voice ? 16 : 18, weight: .semibold))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }
        case .stop:
            Image(systemName: "stop.fill").font(.system(size: 14, weight: .semibold))
        case .selectModel:
            Image(systemName: "cpu").font(.system(size: 18, weight: .semibold))
        }
    }
}

private struct WaveformArrow: Shape {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let t = progress
        let fold = sin(.pi * t)
        let scale = min(rect.width, rect.height) / 18 * (1 - 0.14 * fold)
        var path = Path()
        // Each pair of bars joins into one stroke of the arrow.
        func bar(_ x: CGFloat, _ halfHeight: CGFloat, from start: CGPoint, to end: CGPoint) {
            func point(_ y: CGFloat, _ target: CGPoint) -> CGPoint {
                CGPoint(x: rect.midX + scale * (x + (target.x - x) * t),
                        y: rect.midY + scale * (y + (target.y - y) * t - fold))
            }
            path.move(to: point(-halfHeight, start))
            path.addLine(to: point(halfHeight, end))
        }
        let tip = CGPoint(x: 0, y: -7.2)
        let left = CGPoint(x: -3, y: -4.25)
        let right = CGPoint(x: 3, y: -4.25)
        bar(-6.9, 1.5, from: left, to: CGPoint(x: -5.9, y: -1.4))
        bar(-4.15, 4.6, from: tip, to: left)
        bar(-1.38, 7.65, from: tip, to: CGPoint(x: 0, y: 7.2))
        bar(1.38, 3.55, from: tip, to: CGPoint(x: 0, y: -2))
        bar(4.15, 5.9, from: tip, to: right)
        bar(6.9, 2.1, from: right, to: CGPoint(x: 5.9, y: -1.4))
        return path.strokedPath(.init(lineWidth: scale * (1.55 + 0.7 * t), lineCap: .round))
    }
}

extension ContextUsage {
    var fraction: Double {
        guard limit > 0 else { return 0 }
        return min(1, max(0, Double(tokens) / Double(limit)))
    }

    func percentage(estimated: Bool) -> String {
        let value: String
        if fraction == 0 { value = "0" }
        else if fraction < 0.01 { value = "<1" }
        else if fraction < 1 { value = String(min(99, Int((fraction * 100).rounded()))) }
        else { value = "100" }
        return (estimated ? "≈" : "") + value + "%"
    }
}

private struct ContextGauge: View {
    let usage: ContextUsage
    let estimated: Bool
    let compactions: Int

    var body: some View {
        let color = usage.reachedCompactionThreshold ? Color.warningText : .secondary
        let detail = "\(estimated ? "Примерно " : "")\(usage.percentage(estimated: false)), \(usage.tokens) из \(usage.limit) токенов. Сжатий \(compactions)"
        HStack(spacing: 4) {
            Circle()
                .stroke(Color.secondary.opacity(0.22), lineWidth: 2)
                .overlay {
                    Circle()
                        .trim(from: 0, to: usage.fraction)
                        .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 13, height: 13)
            Text(usage.percentage(estimated: estimated))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 3)
        .frame(height: 23)
        .help("Заполнение контекста: \(detail)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Заполнение контекста")
        .accessibilityValue(detail)
    }
}
