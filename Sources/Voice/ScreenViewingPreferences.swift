import SwiftUI

/// Shared by the menu, preferences row and detail sheet. Only the user's
/// switch changes the saved preference, even when a prerequisite is missing.
struct ScreenViewingAvailability {
    enum Issue {
        case voice, checking, model, transport, permission
        var title: String {
            switch self {
            case .voice: "Нужен режим «Модель чата»"
            case .checking: "Проверяю поддержку изображений…"
            case .model: "Нужна модель с изображениями"
            case .transport: "Нужен HTTPS"
            case .permission: "Нет доступа к экрану"
            }
        }

        var suggestion: String {
            switch self {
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
    init(viewing: ScreenViewing, dialogue: VoiceDialogue, models: ModelCatalog, chat: ChatSession) {
        if !dialogue.enabled || dialogue.usesGPTLive { issue = .voice }
        else if ScreenViewing.checkingVision(models) { issue = .checking }
        else if !models.hasSelection || !chat.capabilities.vision { issue = .model }
        else if !chat.screenTransportAllowed { issue = .transport }
        else if viewing.enabled && !viewing.hasAccess { issue = .permission }
        else { issue = nil }

        if !viewing.enabled && models.isRemote {
            let profile = models.remoteProfile
            summary = "Выкл. · Снимки получит " + (profile.endpoint?.host ?? profile.displayName)
        } else if !viewing.enabled { summary = "Выкл." }
        else if let issue { summary = issue.title }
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

struct ScreenViewingRow: View {
    @ObservedObject var viewing: ScreenViewing
    @ObservedObject var dialogue: VoiceDialogue
    @ObservedObject var models: ModelCatalog
    @ObservedObject var chat: ChatSession
    @State private var editing = false

    var body: some View {
        let availability = ScreenViewingAvailability(viewing: viewing, dialogue: dialogue, models: models, chat: chat)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Просмотр экрана")
                Text(availability.summary).foregroundStyle(.secondary).font(.callout)
                    .accessibilityIdentifier("ScreenViewingStatus")
            }
            Spacer()
            Button("Настроить…") { editing = true }
                .accessibilityIdentifier("ScreenViewingSettings")
            Toggle("Просмотр экрана", isOn: $viewing.enabled)
                .labelsHidden().toggleStyle(.switch)
                .accessibilityIdentifier("ScreenViewingEnabled")
        }
        .onAppear { viewing.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in viewing.refreshAccess() }
        .sheet(isPresented: $editing) {
            ScreenViewingPreferences(viewing: viewing, dialogue: dialogue, models: models, chat: chat)
        }
    }
}

struct ScreenViewingPreferences: View {
    @ObservedObject var viewing: ScreenViewing
    @ObservedObject var dialogue: VoiceDialogue
    @ObservedObject var models: ModelCatalog
    @ObservedObject var chat: ChatSession
    @Environment(\.dismiss) private var dismiss

    private var destination: String {
        if models.isRemote {
            let profile = models.remoteProfile
            let target = profile.endpoint?.host ?? profile.displayName
            return "При просмотре снимок и недавние реплики получает \(target). Модель может отдельно проверять смысл каждой голосовой реплики. Запросы могут быть платными."
        }
        return "Снимки обрабатываются на этом Mac."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Просмотр экрана", systemImage: "display").font(.title3.bold())
                Spacer()
                Toggle(isOn: $viewing.enabled) {
                    Text(viewing.enabled ? "Включено" : "Выключено")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(viewing.enabled ? Color.accentForeground : Color.secondary)
                }
                    .toggleStyle(.switch)
                    .accessibilityLabel("Просмотр экрана")
                    .accessibilityIdentifier("EnableScreenViewing")
            }
            ViewThatFits(in: .vertical) {
                settingsForm.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    settingsForm.padding(.horizontal, 2)
                }
            }
            .frame(maxHeight: 462)
            HStack {
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 500)
        .onAppear { viewing.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in viewing.refreshAccess() }
    }

    private var settingsForm: some View {
        let availability = ScreenViewingAvailability(viewing: viewing, dialogue: dialogue, models: models, chat: chat)
        let requestScope = Binding(get: { viewing.settings.requestScope },
                                   set: { value in viewing.update { $0.requestScope = value } })
        return VStack(alignment: .leading, spacing: 10) {
            Text("SuperGem смотрит на экран по просьбе. Скажите «Посмотри на экран» в Live или удерживая клавишу разговора.")
                .font(.callout).foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 5) {
                Text("Область снимка").fontWeight(.medium).accessibilityAddTraits(.isHeader)
                ChoiceBar(title: "Область снимка", choices: [.display, .window], selection: requestScope, compact: true) { scope in
                    Text(scope.title)
                }
                .accessibilityIdentifier("ScreenRequestScope")
                Text("«Весь экран» снимает дисплей под указателем, включая уведомления. Сам указатель скрыт. «Активное окно» показывает одно окно другого приложения, даже его перекрытые части.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            modelDetails(availability.issue)
        }
    }

    private func modelDetails(_ issue: ScreenViewingAvailability.Issue?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Label(models.isRemote ? models.remoteProfile.displayName : models.current?.title ?? "Модель не выбрана",
                      systemImage: models.isRemote ? "cloud" : "desktopcomputer")
                    .fontWeight(.medium).foregroundStyle(Color.accentForeground).lineLimit(1).truncationMode(.middle)
                if !models.isRemote, chat.capabilities.vision {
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
        .padding(9)
        .background(Color.accentForeground.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }
}
