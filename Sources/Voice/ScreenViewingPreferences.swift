import SwiftUI

/// Shared by the menu and the screen preferences. Only the user's
/// switch changes the saved preference, even when a prerequisite is missing.
struct ScreenViewingAvailability {
    enum Issue {
        case voice, checking, model, transport, permission, nextChat
        var title: String {
            switch self {
            case .voice: "Нужен режим «Модель чата»"
            case .checking: "Проверяю поддержку изображений…"
            case .model: "Нужна модель с изображениями"
            case .transport: "Нужен HTTPS"
            case .permission: "Нет доступа к экрану"
            case .nextChat: "В этом чате выключено"
            }
        }

        var suggestion: String {
            switch self {
            case .voice: "Для этих настроек выберите «Голос» → «Модель чата». В GPT Live просмотр включается отдельно."
            case .checking: title
            case .model: "Выберите в «Моделях» модель с поддержкой изображений."
            case .transport: "Для снимков нужен сервер с HTTPS или модель на этом Mac."
            case .permission: "Разрешите запись экрана в macOS. Может понадобиться перезапуск Noikos."
            case .nextChat: "Для просмотра экрана начните новый чат."
            }
        }
    }

    let issue: Issue?
    let summary: String

    @MainActor
    init(viewing: ScreenViewing, dialogue: VoiceDialogue, models: ModelCatalog, chat: ChatSession) {
        if !dialogue.enabled || dialogue.usesGPTLive { issue = .voice }
        else if chat.loadingHistory || chat.checkingConversationModel ||
                    (chat.configuration == nil && ScreenViewing.checkingVision(models)) { issue = .checking }
        else if !chat.hasConversationModel || !chat.conversationCapabilities.vision { issue = .model }
        else if !chat.screenTransportAllowed { issue = .transport }
        else if viewing.enabled && !viewing.hasAccess { issue = .permission }
        else if viewing.enabled && !viewing.enabled(in: chat) { issue = .nextChat }
        else { issue = nil }

        let host = chat.conversationRemote.map { $0.endpoint?.host ?? $0.displayName }
        if !viewing.enabled, let host { summary = "Выкл. · Снимки получит " + host }
        else if !viewing.enabled { summary = "Выкл." }
        else if let issue { summary = issue.title }
        else if let pause = viewing.comments?.pause { summary = pause.title }
        else if viewing.comments != nil { summary = viewing.alongside == nil ? "С комментариями" : "Побыть рядом и комментировать" }
        else if viewing.alongside != nil { summary = "Побыть рядом" }
        else { summary = "Только по просьбе" }
    }
}

struct ScreenPermissionButton: View {
    var refresh: () -> Void
    @State private var requested = false

    var body: some View {
        Button(requested ? "Открыть настройки macOS…" : "Разрешить доступ к экрану…") {
            if requested {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            } else {
                requested = true
                _ = ScreenSnapshot.requestAccess()
                refresh()
            }
        }
    }
}

struct ScreenViewingSettingsLink: View {
    var open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Label("Настройки экрана", systemImage: "display")
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AccentLinkStyle())
        .accessibilityIdentifier("ScreenViewingSettings")
    }
}

struct ScreenViewingPreferences: View {
    @ObservedObject var viewing: ScreenViewing
    @ObservedObject var dialogue: VoiceDialogue
    @ObservedObject var models: ModelCatalog
    @ObservedObject var chat: ChatSession
    @State private var editingPrompt = false

    private var destination: String {
        if let profile = chat.conversationRemote {
            let target = profile.endpoint?.host ?? profile.displayName
            return "Снимок и историю чата получает \(target). Запросы могут быть платными."
        }
        return "Снимки обрабатываются на этом Mac."
    }

    var body: some View {
        let availability = ScreenViewingAvailability(viewing: viewing, dialogue: dialogue, models: models, chat: chat)
        Form {
            if dialogue.enabled && dialogue.usesGPTLive {
                Section("GPT Live") {
                    LiveScreenRow(settings: dialogue.liveScreen)
                }
                .disabled(dialogue.active)
            }
            Section("Модель чата") {
                Toggle("Просмотр экрана", isOn: $viewing.enabled)
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("EnableScreenViewing")
                modelDetails(availability.issue)
            }
            commentarySection(availability)
            captureSettings(availability)
        }
        .formStyle(.grouped)
        .sheet(isPresented: $editingPrompt) {
            ScreenCommentPromptEditor(viewing: viewing)
        }
        .onAppear { viewing.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in viewing.refreshAccess() }
    }

    private func commentarySection(_ availability: ScreenViewingAvailability) -> some View {
        let target = viewing.target(for: chat)
        return Section("Комментарии к экрану") {
            HStack {
                Toggle("Комментировать вслух", isOn: Binding(
                    get: { viewing.comments != nil },
                    set: { enabled in
                        if enabled { viewing.startComments(for: target) }
                        else { viewing.endComments() }
                    }
                ))
                .toggleStyle(.checkbox)
                .disabled(viewing.comments == nil && (!viewing.enabled || availability.issue != nil))
                .accessibilityLabel("Комментировать экран вслух")
                .accessibilityIdentifier("ScreenComments")
                Spacer()
                Button("Промпт…") { editingPrompt = true }
                    .accessibilityIdentifier("EditScreenCommentPrompt")
            }
            CommentIntervalSlider(interval: $viewing.commentInterval)
            Picker("Передавать в чат", selection: $viewing.commentContextLimit) {
                ForEach(ScreenViewingSettings.commentContextChoices, id: \.self) { limit in
                    Text(contextChoiceTitle(limit)).tag(limit)
                }
            }
            .help("Сколько последних комментариев передавать модели чата.")
            .accessibilityIdentifier("ScreenCommentContextLimit")
            if let comments = viewing.comments { ScreenCommentWarning(comments: comments) }
        }
    }

    private func contextChoiceTitle(_ limit: Int) -> String {
        switch limit {
        case 0: "Все"
        case 1: "Последний"
        default: "Последние \(limit)"
        }
    }

    private func captureSettings(_ availability: ScreenViewingAvailability) -> some View {
        let target = viewing.target(for: chat)
        let requestScope = Binding(get: { viewing.settings.requestScope },
                                   set: { value in viewing.update { $0.requestScope = value } })
        let alongside = Binding(get: { viewing.alongside != nil }, set: { enabled in
            if enabled { viewing.startAlongside(for: target) }
            else { viewing.endAlongside() }
        })
        return Section("Снимки для модели чата") {
            VStack(alignment: .leading, spacing: 5) {
                Text("Область снимка").fontWeight(.medium).accessibilityAddTraits(.isHeader)
                ChoiceBar(title: "Область снимка", choices: [.display, .window], selection: requestScope, compact: true) { scope in
                    Text(scope.title)
                }
                .accessibilityIdentifier("ScreenRequestScope")
                Text(viewing.settings.requestScope == .display
                     ? "Дисплей под указателем мыши, включая уведомления."
                     : "Активное окно другого приложения, включая перекрытые части.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Голосовой разговор").fontWeight(.medium).accessibilityAddTraits(.isHeader)
                ChoiceBar(title: "Голосовой разговор", choices: [false, true], selection: alongside, compact: true) { enabled in
                    Text(enabled ? "Побыть рядом" : "По просьбе")
                }
                .disabled(viewing.alongside == nil && (!viewing.enabled || availability.issue != nil))
                .accessibilityIdentifier("ScreenAlongside")
                Text(viewing.alongside == nil
                     ? "Скажите «Посмотри на экран», когда нужен снимок."
                     : "Снимок на каждую голосовую реплику, включая Live.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func modelDetails(_ issue: ScreenViewingAvailability.Issue?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Label(chat.conversationRemote?.displayName ?? chat.conversationModel?.title ?? "Модель не выбрана",
                      systemImage: chat.conversationRemote != nil ? "cloud" : "desktopcomputer")
                    .fontWeight(.medium).foregroundStyle(Color.accentForeground).lineLimit(1).truncationMode(.middle)
                if chat.conversationRemote == nil, chat.conversationCapabilities.vision {
                    Spacer()
                    let profiles = ScreenCaptureDefaults.current
                    Picker("Детализация снимков", selection: Binding(
                        get: { viewing.settings.highDetailOnMac == true },
                        set: { value in viewing.update { $0.highDetailOnMac = value } }
                    )) {
                        Text(verbatim: "Быстрее · \(profiles.localRequest.maximumPixelSize) пкс").tag(false)
                        Text(verbatim: "Мелкий текст · \(profiles.request.maximumPixelSize) пкс").tag(true)
                    }
                    .labelsHidden().fixedSize()
                    .help("Размер длинной стороны снимка.")
                    .accessibilityIdentifier("LocalScreenDetail")
                }
            }
            Text(destination).foregroundStyle(.secondary)
            if let issue {
                Text(issue.suggestion).fontWeight(.medium)
                if issue == .permission {
                    ScreenPermissionButton { viewing.refreshAccess() }
                }
            }
        }
        .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LiveScreenRow: View {
    @ObservedObject var settings: GPTLiveScreenSettings
    @State private var authorized = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Смотреть на экран по просьбе", isOn: $settings.enabled)
                .toggleStyle(.switch).accessibilityIdentifier("GPTLiveScreen")
            Text("OpenAI проверит текст просьбы и получит один снимок дисплея под указателем мыши, включая уведомления. Возможна дополнительная оплата.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if settings.enabled && !authorized {
                ScreenPermissionButton { authorized = settings.hasAccess }
            }
        }
        .onAppear { authorized = settings.enabled && settings.hasAccess }
        .onChange(of: settings.enabled) { _, value in authorized = value && settings.hasAccess }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            authorized = settings.enabled && settings.hasAccess
        }
    }
}

private struct ScreenCommentWarning: View {
    @ObservedObject var comments: ScreenCommentary
    var body: some View {
        if let message = comments.failure {
            HStack {
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Spacer()
                Button("Повторить") { comments.retry() }
                    .accessibilityIdentifier("RetryScreenComments")
            }.font(.callout)
        } else if let pause = comments.pause {
            Label(pause.title, systemImage: "pause.circle").font(.callout).foregroundStyle(.secondary)
        } else if let message = comments.warning {
            Label(message, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
        } else if let result = comments.lastCheck {
            Label(result, systemImage: "clock").font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct ScreenCommentPromptEditor: View {
    let viewing: ScreenViewing
    @State private var text: String
    @Environment(\.dismiss) private var dismiss
    private let config = ScreenRequestDefaults.current.comments

    init(viewing: ScreenViewing) {
        self.viewing = viewing
        _text = State(initialValue: viewing.commentPrompt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Комментарии к экрану", systemImage: "text.bubble").font(.title3.bold())
            TextEditor(text: $text)
                .font(.body).scrollContentBackground(.hidden).padding(8)
                .frame(height: 154)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel("Промпт комментариев")
            HStack {
                Button("По умолчанию") { text = config.prompt }
                    .disabled(text == config.prompt)
                Spacer()
                if text.count > config.promptLimit - 80 {
                    Text("\(text.count) / \(config.promptLimit)").font(.caption).monospacedDigit()
                        .foregroundStyle(text.count > config.promptLimit ? Color.red : Color.secondary)
                }
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    viewing.setCommentPrompt(text)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > config.promptLimit)
            }
        }
        .padding(18).frame(width: 480)
    }
}
