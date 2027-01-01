import AppKit
import CoreServices
import ServiceManagement
import SwiftUI

enum DesktopAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "Системная"
        case .light: "Светлая"
        case .dark: "Тёмная"
        }
    }

    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

struct LoginItemService {
    let status: () -> SMAppService.Status
    let register: () throws -> Void
    let unregister: () throws -> Void

    private static let native = LoginItemService(
        status: { SMAppService.mainApp.status },
        register: { try SMAppService.mainApp.register() },
        unregister: { try SMAppService.mainApp.unregister() }
    )

    static var mainApp: Self {
        guard let id = Bundle.main.bundleIdentifier, Bundle.main.bundleURL.pathExtension == "app",
              let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return native }
        let local = LocalLoginItem(directory: library.appendingPathComponent("LaunchAgents"),
                                   app: Bundle.main.bundleURL, identifier: id)
        try? local.updateInstalledPath()
        return local.service(native: native)
    }
}

@MainActor
final class GeneralSettings: ObservableObject {
    @Published var appearance: DesktopAppearance {
        didSet { defaults.set(appearance.rawValue, forKey: Self.appearanceKey) }
    }
    @Published private(set) var loginItemStatus: SMAppService.Status?
    @Published private(set) var loginItemError: String?

    private let defaults: UserDefaults
    private let loginItem: LoginItemService
    private static let appearanceKey = "desktopAppearance"

    init(defaults: UserDefaults = .standard, loginItem: LoginItemService = .mainApp) {
        self.defaults = defaults
        self.loginItem = loginItem
        appearance = defaults.string(forKey: Self.appearanceKey).flatMap(DesktopAppearance.init(rawValue:)) ?? .system
    }

    static func launchedAtLogin(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventClass == kCoreEventClass && event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func refreshLoginItem() {
        let status = loginItem.status()
        if status != loginItemStatus {
            loginItemStatus = status
            loginItemError = nil
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        refreshLoginItem()
        loginItemError = nil
        do {
            switch (enabled, loginItemStatus) {
            case (true, .notRegistered): try loginItem.register()
            case (false, .enabled), (false, .requiresApproval): try loginItem.unregister()
            default: return
            }
            refreshLoginItem()
        } catch {
            refreshLoginItem()
            let applied = enabled ? loginItemStatus == .enabled || loginItemStatus == .requiresApproval
                                  : loginItemStatus == .notRegistered
            if !applied { loginItemError = error.localizedDescription }
        }
    }
}

struct GeneralPreferences: View {
    static let mobileRepository = URL(string: "https://github.com/alexup71rus/Noikos")!

    @ObservedObject var settings: GeneralSettings
    @ObservedObject var chat: ChatSession
    var models: ModelCatalog? = nil
    var kiwix: KiwixStore? = nil

    var body: some View {
        Form {
            Section("Приложение") {
                LabeledContent("Тема") {
                    ChoiceBar(title: "Тема", choices: DesktopAppearance.allCases,
                              selection: $settings.appearance, compact: true) { appearance in
                        Text(appearance.title)
                    }
                    .frame(width: 302)
                    .accessibilityIdentifier("ApplicationAppearance")
                }
                loginItemControls
                if let error = settings.loginItemError {
                    Text("Не удалось изменить автозапуск. \(error)")
                        .font(.callout).foregroundStyle(Color.errorText)
                }
                Link(destination: Self.mobileRepository) {
                    HStack(spacing: 6) {
                        Label("Мобильная версия", systemImage: "iphone")
                        Spacer()
                        Text("GitHub")
                        Image(systemName: "arrow.up.right").font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Color.accentForeground)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("MobileRepository")
                .accessibilityLabel("Мобильная версия Noikos на GitHub")
            }
            StoragePreferencesSection(chat: chat, models: models, kiwix: kiwix)
            RolePreferences(roles: chat.roles)
        }
        .formStyle(.grouped)
        .onAppear(perform: settings.refreshLoginItem)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            settings.refreshLoginItem()
        }
    }

    @ViewBuilder
    private var loginItemControls: some View {
        switch settings.loginItemStatus {
        case .requiresApproval:
            LabeledContent("Запускать при входе", value: "Требуется разрешение macOS")
            HStack {
                Button("Открыть системные настройки…", action: SMAppService.openSystemSettingsLoginItems)
                Spacer()
                Button("Отменить автозапуск") { settings.setLaunchAtLogin(false) }
            }
        case .enabled, .notRegistered, nil:
            Toggle("Запускать при входе", isOn: Binding(get: { settings.loginItemStatus == .enabled },
                                                       set: settings.setLaunchAtLogin))
                .toggleStyle(.switch)
                .disabled(settings.loginItemStatus == nil)
                .accessibilityIdentifier("LaunchAtLogin")
        case .some:
            LabeledContent("Запускать при входе", value: "Недоступно")
        }
    }
}

private struct StoragePreferencesSection: View {
    @ObservedObject var chat: ChatSession
    var models: ModelCatalog?
    var kiwix: KiwixStore?
    @State private var filePanel = FilePanelHost()
    @State private var editing = false
    @State private var path = ""
    @State private var problem: String?
    @State private var pendingRoot: URL?
    @State private var settingsRestored = false
    @State private var separateSettings = false
    @State private var storageExpanded = false
    @State private var summary: StorageMaintenance.Summary?
    @State private var scanning = false
    @State private var statusMessage: String?

    private var activeRoot: URL { DesktopPaths.root }
    private var displayedRoot: URL { pendingRoot ?? activeRoot }
    private var needsRestart: Bool { pendingRoot != nil || settingsRestored }

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(DesktopPaths.isPortableOverride ? "Папка данных (портативный режим)" : "Папка данных")
                    Text(displayedRoot.path)
                        .lineLimit(1).truncationMode(.middle)
                        .font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled).help(displayedRoot.path)
                    if needsRestart {
                        Text("Новый путь начнёт действовать после перезапуска Noikos.")
                            .font(.caption).foregroundStyle(Color.warningText)
                    }
                }
                Spacer(minLength: 4)
                Button { NSWorkspace.shared.open(activeRoot) } label: { Image(systemName: "folder") }
                    .help("Открыть в Finder").accessibilityLabel("Открыть папку данных в Finder")
                if !DesktopPaths.isPortableOverride {
                    Button("Изменить…") {
                        path = displayedRoot.path
                        problem = nil
                        editing = true
                    }
                }
            }
            DisclosureGroup(isExpanded: $storageExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    if let summary {
                        ForEach(summary.categories.filter { $0.bytes > 0 }) { item in
                            HStack {
                                Text(item.title)
                                Spacer()
                                Text(ModelFile.format(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
                            }.font(.callout)
                        }
                        HStack {
                            Text("Временные и незавершённые")
                            Spacer()
                            Text(ModelFile.format(summary.temporaryBytes)).monospacedDigit().foregroundStyle(.secondary)
                        }.font(.callout)
                        if summary.oldAttachmentsBytes > 0 {
                            HStack {
                                Text("Вложения старше \(StorageMaintenance.defaultAttachmentRetentionDays) дн.")
                                Spacer()
                                Text(ModelFile.format(summary.oldAttachmentsBytes)).monospacedDigit().foregroundStyle(.secondary)
                            }.font(.callout)
                        }
                        Divider()
                        HStack {
                            Text("Всего").fontWeight(.medium)
                            Spacer()
                            Text(ModelFile.format(summary.totalBytes)).monospacedDigit().fontWeight(.medium)
                        }.font(.callout)
                    } else if scanning {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Подсчёт размера…").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 8) {
                        Button("Обновить") { refreshUsage() }
                            .disabled(scanning)
                        Button("Очистить временные") { cleanTemporary() }
                            .disabled(scanning)
                        if (summary?.oldAttachmentsBytes ?? 0) > 0 {
                            Button("Удалить старые вложения") { cleanOldAttachments() }
                                .disabled(scanning || chat.localGenerationActive || chat.loadingHistory)
                        }
                        Spacer()
                    }.controlSize(.small)
                    HStack(spacing: 8) {
                        Button("Сохранить Settings.json") { exportSettings() }
                        Button("Восстановить Settings.json") { restoreSettings() }
                            .disabled(!FileManager.default.fileExists(atPath: PortableSettings.fileURL(in: activeRoot).path))
                        Spacer()
                    }.controlSize(.small)
                    if separateSettings {
                        Text("В папке другая копия настроек. При выходе она сохранится без изменений. «Сохранить» заменит её настройками этого Mac, включая факты и роли.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let statusMessage {
                        Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 6)
            } label: {
                Text("Занятое место и очистка")
            }
            .onChange(of: storageExpanded) { _, expanded in
                if expanded {
                    separateSettings = !PortableSettings.canAutosave(from: .standard, to: activeRoot)
                    if summary == nil { refreshUsage() }
                }
            }
        } header: {
            Text("Данные и переносимость")
        } footer: {
            Text("Все чаты, базы Kiwix, голоса, персонажи и переносимый Settings.json хранятся в папке данных. Для портативного запуска с внешнего диска создайте рядом с приложением папку NoikosData или задайте NOIKOS_DATA_DIR.")
        }
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Папка данных Noikos").font(.headline)
                Text("Выберите папку для хранения чатов, баз Kiwix, голосов, персонажей и настроек. Существующие файлы автоматически не перемещаются; перенесите их вручную перед перезапуском.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    TextField("Полный путь к папке", text: $path)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: path) { _, _ in problem = nil }
                    Button("Обзор…") { browse() }
                }
                if let problem { Text(problem).foregroundStyle(Color.errorText).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Button("По умолчанию") { apply(nil) }
                    Spacer()
                    Button("Отмена") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Применить") {
                        do { apply(try ModelFolders.parse(path)) }
                        catch { problem = error.localizedDescription }
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 530)
            .background(filePanel)
        }
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true
        panel.prompt = "Выбрать"
        if let url = try? ModelFolders.parse(path), ModelFolders.accessible(url) { panel.directoryURL = url }
        filePanel.present(panel) { path = $0.path }
    }

    private func apply(_ url: URL?) {
        do {
            try DesktopPaths.setConfiguredRoot(url)
            let nextRoot = DesktopPaths.configuredRoot() ?? DesktopPaths.defaultRoot
            pendingRoot = nextRoot.standardizedFileURL.path == activeRoot.standardizedFileURL.path ? nil : nextRoot
            editing = false
        } catch { problem = error.localizedDescription }
    }

    private func refreshUsage() {
        scanning = true
        let root = activeRoot
        let modelsDir = models?.directory ?? ModelFile.directory
        let adaptersDir = models?.adapterDirectory ?? ModelStudioAdapter.directory
        Task {
            let result = await Task.detached(priority: .utility) {
                StorageMaintenance.scan(dataRoot: root, modelsDirectory: modelsDir, adapterDirectory: adaptersDir)
            }.value
            summary = result
            scanning = false
        }
    }

    private func cleanTemporary() {
        scanning = true
        let root = activeRoot
        let modelsDir = models?.directory ?? ModelFile.directory
        let adaptersDir = models?.adapterDirectory ?? ModelStudioAdapter.directory
        let canCleanStaging = models?.downloading == nil && models?.paused.isEmpty != false
        let canCleanKiwix = kiwix?.busy != true
        Task {
            let reclaimed = await Task.detached(priority: .utility) {
                StorageMaintenance.cleanTemporaryData(
                    dataRoot: root,
                    modelsDirectory: modelsDir,
                    cleanModelStaging: canCleanStaging,
                    cleanKiwixPartial: canCleanKiwix
                )
            }.value
            let updated = await Task.detached(priority: .utility) {
                StorageMaintenance.scan(dataRoot: root, modelsDirectory: modelsDir, adapterDirectory: adaptersDir)
            }.value
            summary = updated
            statusMessage = reclaimed > 0
                ? "Освобождено \(ModelFile.format(reclaimed))."
                : "Лишних временных файлов не найдено."
            scanning = false
        }
    }

    private func exportSettings() {
        do {
            let file = try PortableSettings.export(from: .standard, to: activeRoot)
            separateSettings = false
            statusMessage = "Настройки сохранены в \(file.lastPathComponent)."
        } catch {
            statusMessage = "Не удалось сохранить настройки: \(error.localizedDescription)"
        }
    }

    private func restoreSettings() {
        do {
            let count = try PortableSettings.restore(into: .standard, from: activeRoot)
            settingsRestored = true
            separateSettings = false
            statusMessage = "Восстановлено параметров: \(count). Перезапустите Noikos."
        } catch {
            statusMessage = "Не удалось восстановить настройки: \(error.localizedDescription)"
        }
    }

    private func cleanOldAttachments() {
        scanning = true
        let root = activeRoot
        let modelsDir = models?.directory ?? ModelFile.directory
        let adaptersDir = models?.adapterDirectory ?? ModelStudioAdapter.directory
        Task {
            let result: StorageMaintenance.AttachmentCleanup
            do { result = try await chat.cleanOldAttachments(in: root) }
            catch {
                statusMessage = error.localizedDescription
                scanning = false
                return
            }
            let updated = await Task.detached(priority: .utility) {
                StorageMaintenance.scan(dataRoot: root, modelsDirectory: modelsDir, adapterDirectory: adaptersDir)
            }.value
            summary = updated
            if result.incomplete {
                statusMessage = "Удалось освободить \(ModelFile.format(result.reclaimed)). Часть вложений не удалось удалить."
            } else {
                statusMessage = result.reclaimed > 0
                    ? "Освобождено \(ModelFile.format(result.reclaimed))."
                    : "Старых вложений не найдено."
            }
            scanning = false
        }
    }
}
