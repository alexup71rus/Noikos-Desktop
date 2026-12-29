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
        return LocalLoginItem(directory: library.appendingPathComponent("LaunchAgents"),
                              app: Bundle.main.bundleURL, identifier: id).service(native: native)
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
    @ObservedObject var settings: GeneralSettings
    @ObservedObject var chat: ChatSession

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
            }
            RolePreferences(roles: chat.roles, chat: chat)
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
