import Foundation
import Combine
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif

@MainActor
final class DeviceSync: ObservableObject {
    enum Part: String, CaseIterable, Identifiable {
        case search, kiwix, roles, memory, reminders
        var id: String { rawValue }
        var title: String {
            switch self {
            case .search: "Поиск и новости"
            case .kiwix: "Архивы Kiwix"
            case .roles: "Роли"
            case .memory: "Память"
            case .reminders: "Напоминания"
            }
        }
        var available: Bool {
#if NOIKOS_SEARCH_USB_SYNC
            true
#else
            self != .search
#endif
        }
    }

    enum Result: Equatable {
        case done(String)
        case failed(String)
    }

    typealias Report = @MainActor (String) -> Void
    typealias Transfer = @MainActor (Part, @escaping Report) async throws -> String
    typealias Connect = @MainActor () async throws -> Transfer

    private let defaults: UserDefaults
    private let connect: Connect
    private static let key = "deviceSync.sections"
    private var task: Task<Void, Never>?
    @Published private(set) var chosen: Set<Part>
    @Published private(set) var results: [Part: Result] = [:]
    @Published private(set) var current: Part?
    @Published private(set) var progress: String?
    @Published private(set) var problem: String?
    @Published private(set) var stopping = false
    @Published private(set) var updated: [Part: Date] = [:]

    var running: Bool { progress != nil }
    var finishedCount: Int { results.count }
    var failedCount: Int { results.values.filter { if case .failed = $0 { return true }; return false }.count }

    init(defaults: UserDefaults, connect: @escaping Connect) {
        self.defaults = defaults
        self.connect = connect
        let saved = defaults.stringArray(forKey: Self.key)?.compactMap(Part.init(rawValue:)) ?? [.search, .kiwix]
        chosen = Set(saved.filter(\.available))
        for part in Part.allCases {
            updated[part] = defaults.object(forKey: "deviceSync.last." + part.rawValue) as? Date
        }
    }

    convenience init(hub: ToolHub, roles: AssistantRoles, defaults: UserDefaults) {
        self.init(defaults: defaults) {
            let cable = KiwixCable()
            let device = try await cable.checkCable()
            let profile = ProfileTransfer(roles: roles, hub: hub, phone: cable, device: device)
            return { part, report in
                switch part {
                case .search:
#if canImport(NoikosSearchKit) && NOIKOS_SEARCH_USB_SYNC
                    return try await NoikosSearchUSB.sync(database: hub.searchDatabase, device: device, report: report)
#else
                    throw NoikosError("Обновите Noikos Search.")
#endif
                case .kiwix: return try await hub.kiwix.syncUSB(phone: cable, report: report)
                case .roles: return try await profile.sync(.roles)
                case .memory: return try await profile.sync(.memory)
                case .reminders:
                    report("Сверяю напоминания…")
                    return try await profile.sync(.reminders)
                }
            }
        }
    }

    func choose(_ part: Part, _ enabled: Bool) {
        guard !running, part.available else { return }
        if enabled { chosen.insert(part) } else { chosen.remove(part) }
        defaults.set(chosen.map(\.rawValue).sorted(), forKey: Self.key)
        problem = nil
        results = [:]
    }

    func start() {
        guard !running, !chosen.isEmpty else { return }
        let parts = Part.allCases.filter { chosen.contains($0) }
        results = [:]
        problem = nil
        progress = "Подключаюсь к iPhone…"
        task = Task {
            defer {
                current = nil
                stopping = false
                progress = nil
                task = nil
            }
            do {
                try Task.checkCancellation()
                let transfer = try await connect()
                for part in parts {
                    try Task.checkCancellation()
                    current = part
                    progress = "Сверяю данные…"
                    do {
                        let summary = try await transfer(part) { [weak self = self] value in
                            guard let self, self.current == part, !self.stopping else { return }
                            self.progress = value
                        }
                        results[part] = .done(summary)
                        let now = Date()
                        defaults.set(now, forKey: "deviceSync.last." + part.rawValue)
                        updated[part] = now
                    } catch {
                        guard !Task.isCancelled, !(error is CancellationError) else { throw CancellationError() }
                        results[part] = .failed(error.localizedDescription)
                    }
                }
            } catch {
                problem = Task.isCancelled || error is CancellationError
                    ? "Синхронизация остановлена. Переданные данные сохранены."
                    : error.localizedDescription
            }
        }
    }

    func cancel() {
        guard running, !stopping else { return }
        stopping = true
        progress = "Останавливаю…"
        task?.cancel()
    }

    func waitUntilFinished() async {
        await task?.value
    }
}
