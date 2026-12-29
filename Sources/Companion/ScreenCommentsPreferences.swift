import SwiftUI

/// Shared by the menu, preferences row and detail sheet. Only the user's
/// switch changes the saved preference, even when a prerequisite is missing.
struct ScreenCommentsAvailability {
    enum Issue {
        case companion, voice, checking, model, transport, permission
        var title: String {
            switch self {
            case .companion: "Только по просьбе · персонаж скрыт"
            case .voice: "Нужен режим «Модель чата»"
            case .checking: "Проверяю поддержку изображений…"
            case .model: "Нужна модель с изображениями"
            case .transport: "Нужен HTTPS"
            case .permission: "Нет доступа к экрану"
            }
        }

        var suggestion: String {
            switch self {
            case .companion: "По просьбе можно смотреть и сейчас. Для автоматических проверок включите персонажа."
            case .voice: "Для этих настроек выберите «Голос» → «Модель чата». В GPT Live просмотр включается отдельно."
            case .checking: title
            case .model: "Выберите в «Моделях» модель с поддержкой изображений."
            case .transport: "Для снимков нужен сервер с HTTPS или модель на этом Mac."
            case .permission: "Разрешите запись экрана в macOS. Может понадобиться перезапуск SuperGem."
            }
        }
    }

    let issue: Issue?
    let summary: String

    @MainActor
    init(comments: ScreenCommentary, dialogue: VoiceDialogue, companion: DesktopCompanion, models: ModelCatalog, chat: ChatSession) {
        if !dialogue.enabled || dialogue.usesGPTLive { issue = .voice }
        else if ScreenCommentary.checkingVision(models) { issue = .checking }
        else if !models.hasSelection || !chat.capabilities.vision { issue = .model }
        else if !chat.screenTransportAllowed { issue = .transport }
        else if comments.enabled && !comments.hasAccess { issue = .permission }
        else if !companion.enabled && comments.settings.requestsOnly != true { issue = .companion }
        else { issue = nil }

        if !comments.enabled && models.isRemote {
            let profile = models.remoteProfile
            summary = "Выкл. · Снимки получит " + (profile.endpoint?.host ?? profile.displayName)
        } else if !comments.enabled { summary = "Выкл." }
        else if let issue { summary = issue.title }
        else if comments.isPaused, let until = comments.pauseUntil {
            summary = "Пауза до " + until.formatted(date: .omitted, time: .shortened)
        }
        else if dialogue.active && dialogue.automatic { summary = "Во время Live — только по просьбе" }
        else if comments.state.active { summary = comments.checkStatus ?? comments.state.title }
        else if comments.settings.requestsOnly == true { summary = comments.settings.modeTitle }
        else if chat.busy || dialogue.active { summary = "Следующая проверка после ответа" }
        else if let last = comments.lastCheck { summary = last }
        else { summary = "Автоматические комментарии включены" }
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

struct ScreenCommentsRow: View {
    @ObservedObject var comments: ScreenCommentary
    @ObservedObject var dialogue: VoiceDialogue
    @ObservedObject var companion: DesktopCompanion
    @ObservedObject var models: ModelCatalog
    @ObservedObject var chat: ChatSession
    var title = "Комментарии к экрану"
    @State private var editing = false

    var body: some View {
        let availability = ScreenCommentsAvailability(comments: comments, dialogue: dialogue, companion: companion, models: models, chat: chat)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(availability.summary).foregroundStyle(.secondary).font(.callout)
                    .accessibilityIdentifier("ScreenCommentsStatus")
            }
            Spacer()
            if comments.isPaused {
                Button("Возобновить") { comments.setPause(0) }.buttonStyle(AccentLinkStyle())
            }
            Button("Настроить…") { editing = true }
                .accessibilityIdentifier("ScreenCommentsSettings")
            Toggle(title, isOn: $comments.enabled)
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

    private var settings: ScreenCommentSettings { comments.settings }
    private var requestsOnly: Binding<Bool> {
        Binding(get: { comments.settings.requestsOnly == true }, set: { value in comments.update { $0.requestsOnly = value } })
    }

    private var destination: String {
        if models.isRemote {
            let profile = models.remoteProfile
            let target = profile.endpoint?.host ?? profile.displayName
            return "При просмотре снимок и недавние реплики получает \(target). Модель может отдельно проверять смысл каждой голосовой реплики. Запросы могут быть платными."
        }
        return "Снимки обрабатываются на этом Mac."
    }

    private func binding<Value>(_ path: WritableKeyPath<ScreenCommentSettings, Value>) -> Binding<Value> {
        Binding(get: { comments.settings[keyPath: path] },
                set: { value in comments.update { $0[keyPath: path] = value } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Просмотр экрана", systemImage: "display").font(.title3.bold())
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
            ViewThatFits(in: .vertical) {
                settingsForm.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    settingsForm.padding(.horizontal, 2)
                }
            }
            .frame(maxHeight: 462)
            HStack {
                if comments.isPaused, let until = comments.pauseUntil {
                    Text("Пауза до \(until.formatted(date: .omitted, time: .shortened))").foregroundStyle(.secondary)
                    Button("Возобновить") { comments.setPause(0) }
                }
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 500)
        .onAppear { comments.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in comments.refreshAccess() }
    }

    private var settingsForm: some View {
        let availability = ScreenCommentsAvailability(comments: comments, dialogue: dialogue, companion: companion, models: models, chat: chat)
        let automatic = !requestsOnly.wrappedValue
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                ChoiceBar(title: "Когда смотреть на экран", choices: [false, true], selection: requestsOnly, compact: true) { only in
                    Text(only ? "Только по просьбе" : "По просьбе и автоматически")
                }
                .accessibilityIdentifier("ScreenLookMode")
                Text(automatic
                     ? "Скажите «Посмотри» в Live или удерживая клавишу разговора. Между разговорами персонаж может комментировать экран сам."
                     : "Скажите «Посмотри» в Live или удерживая клавишу разговора. Персонажа можно скрыть.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Область снимка").fontWeight(.medium).accessibilityAddTraits(.isHeader)
                scope("По просьбе", \.requestScope)
                    .accessibilityIdentifier("ScreenRequestScope")
                if automatic {
                    scope("Автоматически", \.automaticScope)
                        .accessibilityIdentifier("ScreenAutomaticScope")
                }
                Text("«Весь экран» снимает дисплей под указателем, включая уведомления. Сам указатель скрыт. «Активное окно» показывает одно окно другого приложения, даже его перекрытые части.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            modelDetails(availability.issue)

            if automatic {
                VStack(alignment: .leading, spacing: 6) {
                    time("Мин. интервал", \.minimum)
                    time("Макс. интервал", \.maximum, lower: settings.minimum)
                    Text("После ответа отсчёт начинается заново. Модель может промолчать.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                promptEditor
            }

            if comments.enabled, availability.issue == nil, !comments.isPaused, automatic {
                VStack(alignment: .leading, spacing: 2) {
                    Text(availability.summary).accessibilityIdentifier("ScreenCheckStatus")
                    if let last = comments.lastCheck, last != availability.summary {
                        Text(last)
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func scope(_ title: String, _ path: WritableKeyPath<ScreenCommentSettings, ScreenScope>) -> some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 108, alignment: .leading).accessibilityHidden(true)
            ChoiceBar(title: "Область снимка. \(title)", choices: [.display, .window], selection: binding(path), compact: true) { scope in
                Text(scope.title)
            }
        }
    }

    private func modelDetails(_ issue: ScreenCommentsAvailability.Issue?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Label(models.isRemote ? models.remoteProfile.displayName : models.current?.title ?? "Модель не выбрана",
                      systemImage: models.isRemote ? "cloud" : "desktopcomputer")
                    .fontWeight(.medium).foregroundStyle(Color.accentForeground).lineLimit(1).truncationMode(.middle)
                if !models.isRemote, chat.capabilities.vision {
                    Spacer()
                    let profiles = ScreenCaptureDefaults.current
                    Picker("Детализация снимков", selection: Binding(
                        get: { comments.settings.highDetailOnMac == true },
                        set: { value in comments.update { $0.highDetailOnMac = value } }
                    )) {
                        Text(verbatim: "Быстрее · \(profiles.localRequest.maximumPixelSize) пкс").tag(false)
                        Text(verbatim: "Мелкий текст · \(profiles.request.maximumPixelSize) пкс").tag(true)
                    }
                    .labelsHidden().fixedSize()
                    .help("Длинная сторона снимка по просьбе. Фоновые проверки всегда используют компактный размер для скорости и экономии контекста.")
                    .accessibilityIdentifier("LocalScreenDetail")
                }
            }
            Text(destination).foregroundStyle(.secondary)
            if let issue {
                Text(issue.suggestion).fontWeight(.medium)
                if issue == .permission {
                    ScreenPermissionButton { comments.refreshAccess() }
                }
            }
        }
        .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(Color.accentForeground.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Инструкция для фоновых комментариев").fontWeight(.medium)
                Spacer()
                Button("Сбросить") { comments.update { $0.prompt = ScreenCommentSettings.standardPrompt } }
                    .disabled(settings.prompt == ScreenCommentSettings.standardPrompt).buttonStyle(AccentLinkStyle())
            }
            TextEditor(text: binding(\.prompt))
                .font(.body).scrollContentBackground(.hidden).padding(5).frame(height: 64)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.25)))
                .accessibilityLabel("Инструкция для фоновых комментариев")
        }
    }

    private func time(_ title: String, _ path: WritableKeyPath<ScreenCommentSettings, Int>,
                      lower: Int = ScreenCommentDefaults.current.settings.intervalFloor) -> some View {
        let upper = ScreenCommentDefaults.current.settings.intervalCeiling
        let step = ScreenCommentDefaults.current.settings.intervalStep
        let sliderLower = lower == upper ? upper - step : lower
        let value = settings[keyPath: path]
        let label = [value >= 60 ? "\(value / 60) мин" : "", value % 60 != 0 ? "\(value % 60) с" : ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
        return HStack(spacing: 10) {
            Text(title).frame(width: 108, alignment: .leading)
            Slider(value: Binding(get: { Double(comments.settings[keyPath: path]) },
                                  set: { new in comments.update { $0[keyPath: path] = Int(new.rounded()) } }),
                   in: Double(sliderLower)...Double(upper), step: Double(step))
                .disabled(lower == upper)
                .accessibilityLabel(title).accessibilityValue(label)
            Text(label).monospacedDigit().frame(width: 84, alignment: .trailing)
        }
    }
}
