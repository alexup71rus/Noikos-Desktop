import SwiftUI

/// Shared by the menu, preferences row and detail sheet. Only the user's
/// switch changes the saved preference, even when a prerequisite is missing.
struct ScreenCommentsAvailability {
    enum Issue {
        case companion, voice, model, transport, permission, tools
        var title: String {
            switch self {
            case .companion: "Персонаж скрыт"
            case .voice: "Нужен режим «Модель чата»"
            case .model: "Нужна модель с изображениями"
            case .transport: "Нужен HTTPS"
            case .permission: "Нет доступа к экрану"
            case .tools: "Нужны инструменты"
            }
        }

        var suggestion: String {
            switch self {
            case .companion: "Включите показ персонажа на рабочем столе."
            case .voice: "В разделе «Голос» выберите «Модель чата»."
            case .model: "Выберите в «Моделях» модель с поддержкой изображений."
            case .transport: "Для снимков нужен сервер с HTTPS или модель на этом Mac."
            case .permission: "Разрешите запись экрана в macOS. Может понадобиться перезапуск SuperGem."
            case .tools: "Включите инструменты или выберите модель с их поддержкой."
            }
        }
    }

    let canRequest: Bool
    let issue: Issue?
    let summary: String

    @MainActor
    init(comments: ScreenCommentary, dialogue: VoiceDialogue, companion: DesktopCompanion, models: ModelCatalog, chat: ChatSession) {
        canRequest = chat.modelSupportsTools && chat.toolsEnabled && (!models.isRemote || models.remoteProfile.tools)
        if !companion.enabled { issue = .companion }
        else if !dialogue.enabled || dialogue.usesGPTLive { issue = .voice }
        else if !models.hasSelection || !chat.capabilities.vision { issue = .model }
        else if !chat.screenTransportAllowed { issue = .transport }
        else if comments.enabled && !comments.hasAccess { issue = .permission }
        else if !canRequest && comments.settings.requestsOnly == true { issue = .tools }
        else { issue = nil }

        if !comments.enabled && models.isRemote {
            let profile = models.remoteProfile
            summary = "Выкл. · Снимки получит " + (profile.endpoint?.host ?? profile.displayName)
        } else if !comments.enabled { summary = "Выкл." }
        else if let issue { summary = issue.title }
        else if dialogue.active && dialogue.automatic { summary = "Доступно после разговора по кнопке" }
        else if comments.state != .off { summary = comments.state.title }
        else { summary = canRequest ? comments.settings.modeTitle : "Автоматически" }
    }
}

struct ScreenCommentsRow: View {
    @ObservedObject var comments: ScreenCommentary
    @ObservedObject var dialogue: VoiceDialogue
    @ObservedObject var companion: DesktopCompanion
    @ObservedObject var models: ModelCatalog
    @ObservedObject var chat: ChatSession
    @State private var editing = false

    var body: some View {
        let availability = ScreenCommentsAvailability(comments: comments, dialogue: dialogue, companion: companion, models: models, chat: chat)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Комментарии к экрану")
                Text(availability.summary).foregroundStyle(.secondary).font(.callout)
                    .accessibilityIdentifier("ScreenCommentsStatus")
            }
            Spacer()
            if comments.isPaused {
                Button("Возобновить") { comments.setPause(0) }.buttonStyle(AccentLinkStyle())
            } else if comments.state.active {
                Button("Пауза") { comments.setPause(5) }.buttonStyle(AccentLinkStyle())
            }
            Button("Настроить…") { editing = true }
                .accessibilityIdentifier("ScreenCommentsSettings")
            Toggle("Комментарии к экрану", isOn: $comments.enabled)
                .labelsHidden().toggleStyle(.switch)
                .accessibilityIdentifier("ScreenCommentsEnabled")
        }
        .onAppear { comments.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in comments.refreshAccess() }
        .sheet(isPresented: $editing) {
            ScreenCommentsPreferences(comments: comments, dialogue: dialogue, companion: companion,
                                      models: models, chat: chat)
        }
    }
}

struct ScreenCommentsPreferences: View {
    @ObservedObject var comments: ScreenCommentary
    @ObservedObject var dialogue: VoiceDialogue
    @ObservedObject var companion: DesktopCompanion
    @ObservedObject var models: ModelCatalog
    @ObservedObject var chat: ChatSession
    @Environment(\.dismiss) private var dismiss
    @State private var requested = false

    private var settings: ScreenCommentSettings { comments.settings }
    private var requestsOnly: Binding<Bool> {
        Binding(get: { comments.settings.requestsOnly == true }, set: { value in comments.update { $0.requestsOnly = value } })
    }

    private var destination: String {
        if models.isRemote {
            let profile = models.remoteProfile
            return "Снимок, инструкция и недавние реплики отправляются на \(profile.endpoint?.host ?? profile.displayName). Провайдер может брать плату за каждый запрос."
        }
        return "Снимки обрабатываются на этом Mac. Если выбрать облачную модель, они будут отправляться ей."
    }

    private func binding<Value>(_ path: WritableKeyPath<ScreenCommentSettings, Value>) -> Binding<Value> {
        Binding(get: { comments.settings[keyPath: path] },
                set: { value in comments.update { $0[keyPath: path] = value } })
    }

    var body: some View {
        let availability = ScreenCommentsAvailability(comments: comments, dialogue: dialogue, companion: companion, models: models, chat: chat)
        let canRequest = availability.canRequest
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Комментарии к экрану", systemImage: "macwindow").font(.title3.bold())
                Spacer()
                Toggle(isOn: $comments.enabled) {
                    Text(comments.enabled ? "Включено" : "Выключено")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(comments.enabled ? Color.accentForeground : Color.secondary)
                }
                    .toggleStyle(.switch)
                    .accessibilityLabel("Комментарии к экрану")
                    .accessibilityIdentifier("EnableScreenComments")
            }
            if canRequest {
                ChoiceBar(title: "Когда смотреть на экран", choices: [false, true], selection: requestsOnly, compact: true) { only in
                    Text(only ? "Только по просьбе" : "По просьбе и автоматически")
                }
                .accessibilityIdentifier("ScreenLookMode")
                Text(comments.enabled
                     ? "В нужном окне удерживайте клавишу разговора и скажите «Посмотри». В чате останется только текст."
                     : "Включите комментарии, чтобы персонаж мог видеть активное окно при разговоре по кнопке.")
            } else {
                Text("Для просмотра по просьбе нужны инструменты. Автоматические комментарии работают без них.")
                if requestsOnly.wrappedValue {
                    Button("Перейти к автоматическим комментариям") { requestsOnly.wrappedValue = false }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Label(models.isRemote ? models.remoteProfile.displayName : models.current?.title ?? "Модель не выбрана",
                      systemImage: models.isRemote ? "cloud" : "desktopcomputer")
                    .fontWeight(.medium).foregroundStyle(Color.accentForeground).lineLimit(1).truncationMode(.middle)
                Text(destination).foregroundStyle(.secondary)
                if let issue = availability.issue {
                    Text(issue.suggestion).fontWeight(.medium)
                    if issue == .permission {
                        Button(requested ? "Открыть настройки macOS…" : "Разрешить доступ к экрану…") {
                            if requested {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                    NSWorkspace.shared.open(url)
                                }
                            } else {
                                requested = true
                                _ = ScreenSnapshot.requestAccess()
                                comments.refreshAccess()
                            }
                        }
                    }
                }
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.accentForeground.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            if let status = comments.checkStatus {
                Text(status).font(.callout).foregroundStyle(.secondary)
                if let last = comments.lastCheck, last != status {
                    Text(last).font(.callout).foregroundStyle(.secondary)
                }
            }
            if !requestsOnly.wrappedValue {
                VStack(alignment: .leading, spacing: 9) {
                    time("Время работы", \.duration, limit: 600)
                    Divider()
                    time("Мин. интервал", \.minimum, limit: settings.duration)
                    time("Макс. интервал", \.maximum, limit: settings.duration, lower: settings.minimum)
                    Text("Первая проверка через \(interval) после ответа. Время работы ограничивает всю серию проверок.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                promptEditor
            }
            HStack {
                if comments.isPaused, let until = comments.pauseUntil {
                    Text("Пауза до \(until.formatted(date: .omitted, time: .shortened))").foregroundStyle(.secondary)
                    Button("Возобновить") { comments.setPause(0) }
                } else if comments.state.active {
                    Button("Пауза на 5 минут") { comments.setPause(5) }
                } else if comments.enabled && canRequest && !requestsOnly.wrappedValue {
                    Text("Разовая просьба работает и во время паузы.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(22).frame(width: 500)
        .onAppear { comments.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in comments.refreshAccess() }
    }

    private var interval: String {
        settings.minimum == settings.maximum ? "\(settings.minimum) с" : "\(settings.minimum)–\(settings.maximum) с"
    }

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Автоматические комментарии").fontWeight(.medium)
                Spacer()
                Button("Сбросить") { comments.update { $0.prompt = ScreenCommentSettings.standardPrompt } }
                    .disabled(settings.prompt == ScreenCommentSettings.standardPrompt).buttonStyle(AccentLinkStyle())
            }
            TextEditor(text: binding(\.prompt))
                .font(.body).scrollContentBackground(.hidden).padding(5).frame(height: 75)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.25)))
                .accessibilityLabel("Как комментировать")
        }
    }

    private func time(_ title: String, _ path: WritableKeyPath<ScreenCommentSettings, Int>,
                      limit: Int, lower: Int = 15) -> some View {
        let value = settings[keyPath: path]
        let label = [value >= 60 ? "\(value / 60) мин" : "", value % 60 != 0 ? "\(value % 60) с" : ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
        return HStack(spacing: 10) {
            Text(title).frame(width: 108, alignment: .leading)
            Slider(value: Binding(get: { Double(comments.settings[keyPath: path]) },
                                  set: { new in comments.update { $0[keyPath: path] = Int(new.rounded()) } }),
                   in: Double(lower)...Double(max(lower + 5, limit)), step: 5)
                .disabled(lower == limit)
                .accessibilityLabel(title).accessibilityValue(label)
            Text(label).monospacedDigit().frame(width: 84, alignment: .trailing)
        }
    }
}
