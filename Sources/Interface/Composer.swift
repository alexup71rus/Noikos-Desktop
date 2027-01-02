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
    @State private var choosingFolder = false
    @State private var showingPrompt = false

    private var needsModelSelection: Bool {
        !chat.hasConversationModel && chat.configuration == nil && chat.items.isEmpty
    }

    private var canSend: Bool {
        !workspace.blocked && !chat.checkingConversationModel &&
        (!chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.attachments.isEmpty)
    }

    private func send() {
        if needsModelSelection { app.openSettings(.models); return }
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
        .fileImporter(isPresented: $adding, allowedContentTypes: choosingFolder ? [.folder] : [.item], allowsMultipleSelection: !choosingFolder) { result in
            switch result {
            case .success(let urls):
                if choosingFolder, let folder = urls.first { workspace.attachFolder(folder) }
                else { workspace.attach(urls) }
            case .failure(let error): workspace.message = error.localizedDescription
            }
        }
    }

    @ViewBuilder private var regularControls: some View {
        ChatFolderBadge(chat: chat, documents: chat.hub.documents, choose: chooseFolder, remote: chat.conversationRemote != nil)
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
            HStack(alignment: .center, spacing: 4) {
                options
                editor.padding(.vertical, 5)
                thinkingControl
                shortcuts
                contextStatus
                control
            }
        } else {
            editor.padding(.horizontal, 8).padding(.top, 5)
            HStack(spacing: 6) {
                options
                thinkingControl
                shortcuts
                Spacer(minLength: 2)
                contextStatus
                control
            }
        }
    }

    @ViewBuilder private var shortcuts: some View {
        #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
        LocalSearchButton(hub: workspace.hub)
        #endif
        DesktopCardsMenu(library: workspace.skills, saved: workspace.skills.savedCards)
    }

    @ViewBuilder private var contextStatus: some View {
        if chat.compactingHistory {
            ProgressView().controlSize(.small).frame(width: 23, height: 23)
                .help("Сжимаю историю…").accessibilityLabel("Сжимаю историю")
        } else if let usage = chat.contextUsage {
            ContextGauge(usage: usage, compactions: chat.memory.compressions,
                         autoCompact: chat.conversationModel?.family == .joyCaption ? nil : chat.conversationSettings.autoCompact,
                         estimated: chat.usageIsEstimate)
        }
    }

    @ViewBuilder private var thinkingControl: some View {
        if chat.configuration == nil { thinkingPicker }
    }

    @ViewBuilder private var thinkingPicker: some View {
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

    private func chooseFolder() {
        choosingFolder = true
        adding = true
    }

    private var options: some View {
        Menu {
            Button { choosingFolder = false; adding = true } label: { Label("Прикрепить файл…", systemImage: "paperclip") }
            ChatFolderMenu(chat: chat, documents: chat.hub.documents, choose: chooseFolder)
            if workspace.skills.canOpenCard("qr") {
                Button {
                    app.present(Artifact(title: "Сканер QR", height: 448, html: "", qr: .init(kind: .scan, value: "")))
                } label: { Label("Сканер QR", systemImage: "qrcode.viewfinder") }
            }
            Button(action: dictate) {
                Label(voice.listening ? "Завершить диктовку" : "Диктовать", systemImage: "mic")
            }
            if dialogue.enabled && !voice.listening {
                Button { app.toggleDialogue() } label: {
                    Label("Начать Live", systemImage: dialogue.symbol)
                }
            }
            if quick {
                Divider()
                if let role = chat.configuration?.role {
                    Button("Роль · " + role.name, systemImage: "person.crop.circle") { showingPrompt = true }
                } else {
                    RoleMenu(roles: workspace.roles, chat: chat, compact: true)
                }
            }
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
        .popover(isPresented: $showingPrompt) {
            if let role = chat.configuration?.role { SavedRolePrompt(role: role) }
        }
        .accessibilityLabel(quick ? "Вложения, голос и роль" : "Вложения и голос")
        .accessibilityIdentifier("ComposerOptions")
    }

    private func dictate() {
        dialogue.stopPreview()
        if !voice.listening { dialogue.refreshRecognizerAvailability() }
        voice.toggle(in: workspace, recognizer: dialogue.recognizer, language: dialogue.recognitionLanguage,
                     microphoneUID: dialogue.microphoneUID)
    }

    @ViewBuilder private var control: some View {
        let action = ComposerAction.resolve(busy: chat.busy, draft: chat.draft, attachments: !chat.attachments.isEmpty,
                                            voiceEnabled: dialogue.enabled && !voice.listening, direct: dialogue.usesGPTLive,
                                            selected: !needsModelSelection)
        if voice.listening {
            RoundButton("mic.slash.fill", "Завершить диктовку", diameter: 32, action: voice.finish)
                .foregroundStyle(Color.accentForeground)
        }
        let voiceBlocked = action == .voice && (workspace.blocked || (!dialogue.usesGPTLive && chat.checkingConversationModel))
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
        let label = chat.busy ? "Остановить ответ" : (needsModelSelection ? "Выбрать модель" : "Отправить")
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

    var percentage: String {
        let value: String
        if fraction == 0 { value = "0" }
        else if fraction < 0.01 { value = "<1" }
        else if fraction < 1 { value = String(min(99, Int((fraction * 100).rounded()))) }
        else { value = "100" }
        return value + "%"
    }

    var remaining: Int { max(0, limit - max(0, tokens)) }

    var compressionThreshold: String {
        guard limit > 0 else { return "—" }
        return "\(Int((Double(softInputLimit) / Double(limit) * 100).rounded()))%"
    }
}

struct ContextDetails: View {
    let usage: ContextUsage
    let compactions: Int
    let autoCompact: Bool?
    let estimated: Bool

    private var tint: Color { usage.tokens >= usage.softInputLimit ? .orange : Color.accentForeground }

    private func count(_ n: Int) -> String {
        n.formatted(.number.locale(Locale(identifier: "ru_RU")))
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value)
        }
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("Контекст").font(.headline)
                if estimated { Text("Оценка").font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 4)
                Text(usage.percentage).font(.headline).foregroundStyle(tint)
            }
            Capsule().fill(.secondary.opacity(0.18))
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(tint).frame(width: proxy.size.width * usage.fraction)
                    }
                }
                .frame(height: 5)
                .accessibilityHidden(true)
            Text("\(count(usage.tokens)) из \(count(usage.limit)) токенов").font(.subheadline)
            Divider()
            row("Свободно", count(usage.remaining))
            if let autoCompact {
                row("Автосжатие", autoCompact ? "От " + usage.compressionThreshold : "Выкл.")
            }
            if compactions > 0 { row("Сжатий", count(compactions)) }
        }
        .font(.callout)
        .monospacedDigit()
        .accessibilityIdentifier("contextDetails")
    }
}

private struct ContextGauge: View {
    let usage: ContextUsage
    let compactions: Int
    let autoCompact: Bool?
    let estimated: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var showing = false

    var body: some View {
        let color = usage.reachedCompactionThreshold ? Color.warningText : .secondary
        Button {
            showing = true
        } label: {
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
                Text(usage.percentage)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(color)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 4)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            if !inside { showing = false }
        }
        .task(id: hovering) {
            guard hovering else { return }
            do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            showing = true
        }
        .task(id: showing) {
            guard showing, !hovering else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if !hovering { showing = false }
        }
        // No key window or modal presentation on hover. The editor retains focus.
        .overlay(alignment: .bottomTrailing) {
            if showing {
                ContextDetails(usage: usage, compactions: compactions, autoCompact: autoCompact, estimated: estimated)
                    .padding(14).frame(width: 228)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(.regularMaterial, in: .rect(cornerRadius: 16))
                    .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.1)) }
                    .shadow(color: .black.opacity(0.16), radius: 10, y: 3)
                    .offset(x: 24, y: -38)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: showing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(estimated ? "Контекст, оценка" : "Контекст")
        .accessibilityValue("\(usage.percentage), \(usage.tokens) из \(usage.limit) токенов. Свободно \(usage.remaining). Сжатий \(compactions)")
        .accessibilityIdentifier("contextUsage")
    }
}
