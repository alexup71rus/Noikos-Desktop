import Foundation

extension ModelCatalog {
    // Credentials and in-flight refreshes are never serialized with the provider list.
    final class ProviderAccess {
        fileprivate let credential: ProviderCredential
        fileprivate var refresh: [UUID: UUID] = [:]

        init(credential: ProviderCredential) { self.credential = credential }
    }

    private var credential: ProviderCredential { providerAccess.credential }

    private func invalidateProviderRequests() {
        providerAccess.refresh.removeAll()
        providerDidChange()
    }

    var providers: [SavedProvider] { providerState.providers }

    var activeProviderID: UUID? { providerState.activeID }
    var remoteProfile: RemoteProfile { providerState.activeProfile }
    var cloudModels: [RemoteProfile] { providerState.active?.models ?? [] }
    var hasProviderKey: Bool { providerState.active?.key(using: credential) != nil }
    var providerConfigured: Bool { providerState.active != nil }
    private var localSelectionAfterProviderChange: String {
        installed.first(where: canUse)?.id ?? ""
    }

    func chatKey(for profile: RemoteProfile, requiresKey: Bool = false) throws -> String? {
        guard let stored = providers.first(where: { $0.id == profile.providerID }),
              profile.base == stored.profile.base, profile.endpoint == stored.profile.endpoint else {
            throw NoikosError("Исходный сервер чата недоступен.")
        }
        let key = stored.key(using: credential)
        if requiresKey && key?.isEmpty != false { throw NoikosError("Верните ключ исходного сервера чата.") }
        if CloudDiscovery.isOpenAI(profile.base), key == nil {
            throw NoikosError("Укажите ключ исходного сервера OpenAI в настройках.")
        }
        return key
    }

    func hasKey(for providerID: UUID) -> Bool {
        providers.first { $0.id == providerID }?.key(using: credential) != nil
    }

    var liveProviders: [SavedProvider] {
        providers.filter { CloudDiscovery.isOpenAI($0.profile.base) }
    }

    func liveProvider(id: UUID?) -> SavedProvider? {
        let available = liveProviders
        if let id { return available.first { $0.id == id } }
        return available.first { $0.id == activeProviderID } ?? (available.count == 1 ? available.first : nil)
    }

    func liveKey(id: UUID?) throws -> String {
        guard let provider = liveProvider(id: id), let key = provider.key(using: credential),
              !key.isEmpty, key.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw NoikosError("Для GPT Live выберите сервер с ключом OpenAI в настройках голоса.")
        }
        return key
    }

    func selectRemote(_ profile: RemoteProfile) throws {
        guard let id = activeProviderID else { throw Self.staleProvider }
        try selectRemote(profile, providerID: id, requireSavedModel: false)
    }

    func selectRemote(_ profile: RemoteProfile, providerID: UUID) throws {
        try selectRemote(profile, providerID: providerID, requireSavedModel: true)
    }

    private func selectRemote(_ profile: RemoteProfile, providerID: UUID, requireSavedModel: Bool) throws {
        guard let index = providers.firstIndex(where: { $0.id == providerID }) else { throw Self.staleProvider }
        let provider = providers[index]
        guard !profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              profile.endpoint != nil, profile.base == provider.profile.base,
              profile.providerID == nil || profile.providerID == providerID else { throw Self.staleProvider }
        guard profile.model.rangeOfCharacter(from: .controlCharacters) == nil,
              CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            throw NoikosError("Эта модель не поддерживает чат.")
        }
        if CloudDiscovery.isOpenAI(profile.base), provider.key(using: credential) == nil {
            throw NoikosError("В настройках сервера укажите API-ключ OpenAI.")
        }
        var model = profile
        if requireSavedModel {
            let saved = provider.profile.model == profile.model ? provider.profile
                : provider.models.first(where: { $0.model == profile.model })
            guard let saved else { throw Self.staleProvider }
            model = saved
        }
        var next = providerState
        let changedProvider = next.activeID != providerID
        let changedModel = next.active?.profile.model != model.model
        if changedProvider || changedModel { next.session = UUID() }
        next.activeID = providerID
        next.providers[index].select(model, fromCatalog: requireSavedModel &&
            (provider.profile.model != model.model || provider.hasCatalogSelection))
        try publishProviders(next)
        if changedProvider { invalidateProviderRequests() }
        selection = Self.remote
    }

    func saveProvider(_ profile: RemoteProfile, newKey: String?) throws {
        try saveProvider(profile, newKey: newKey,
                         name: providerState.active?.name ?? SavedProviderState.defaultName(for: profile),
                         editing: activeProviderID)
    }

    @discardableResult
    func saveProvider(_ profile: RemoteProfile, newKey: String?, name: String, editing id: UUID?) throws -> UUID {
        guard let endpoint = profile.endpoint else {
            throw NoikosError("Укажите полный HTTPS-адрес API или адрес сервера в локальной сети.")
        }
        guard profile.model.rangeOfCharacter(from: .controlCharacters) == nil,
              profile.model.isEmpty || CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            throw NoikosError("Для переписки нужна чат-модель.")
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw NoikosError("Введите название сервера.")
        }
        let value = newKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value?.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw NoikosError("Проверьте формат ключа API.")
        }
        let index = id.flatMap { id in providers.firstIndex { $0.id == id } }
        if id != nil && index == nil { throw Self.staleProvider }
        let previous = index.map { providers[$0] }
        let changedEndpoint = previous?.profile.endpoint != endpoint
        let changedBase = previous?.profile.base != profile.base
        let replaceKey = value != nil || changedEndpoint
        let invalidatesModels = changedBase || replaceKey

        let saved = SavedProvider.edited(profile: profile, name: name, previous: previous,
                                         replaceKey: replaceKey, invalidatesModels: invalidatesModels)

        var next = providerState
        if let index { next.providers[index] = saved }
        else { next.providers.append(saved) }
        if next.activeID == nil { next.activeID = saved.id }
        let changedActive = next.activeID == saved.id && (previous == nil || changedEndpoint || changedBase
            || replaceKey || previous?.profile.model != profile.model)
        if changedActive { next.session = UUID() }

        if let value, !value.isEmpty { try saved.storeKey(value, using: credential) }
        do {
            if let previous, replaceKey { try previous.deleteKey(using: credential) }
            if changedActive && selection == Self.remote { selection = localSelectionAfterProviderChange }
            try publishProviders(next)
        } catch {
            if let value, !value.isEmpty { try? saved.storeKey(nil, using: credential) }
            throw error
        }
        if invalidatesModels { providerAccess.refresh.removeValue(forKey: saved.id) }
        if changedActive { providerDidChange() }
        return saved.id
    }

    func activateProvider(_ id: UUID) throws {
        guard providers.contains(where: { $0.id == id }) else { throw Self.staleProvider }
        guard activeProviderID != id else { return }
        var next = providerState
        next.activeID = id
        next.session = UUID()
        if selection == Self.remote { selection = localSelectionAfterProviderChange }
        try publishProviders(next)
        invalidateProviderRequests()
    }

    func removeProvider(_ id: UUID) throws {
        guard let provider = providers.first(where: { $0.id == id }) else { throw Self.staleProvider }
        var next = providerState
        next.providers.removeAll { $0.id == id }
        let wasActive = next.activeID == id
        if wasActive {
            next.activeID = next.providers.first?.id
            next.session = UUID()
        }
        try provider.deleteKey(using: credential)
        if wasActive && selection == Self.remote { selection = localSelectionAfterProviderChange }
        try publishProviders(next)
        providerAccess.refresh.removeValue(forKey: id)
        if wasActive { providerDidChange() }
    }

    func refreshCloudModels(configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard let id = activeProviderID else { throw NoikosError("Сначала сохраните настройки сервера.") }
        try await refreshCloudModels(for: id, configuration: configuration)
    }

    func refreshCloudModels(for id: UUID, configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard let provider = providers.first(where: { $0.id == id }) else { throw Self.staleProvider }
        let token = UUID()
        let key = provider.key(using: credential)
        if CloudDiscovery.isOpenAI(provider.profile.base), key == nil {
            throw NoikosError("Укажите ключ OpenAI в настройках сервера.")
        }
        providerAccess.refresh[id] = token
        defer { if providerAccess.refresh[id] == token { providerAccess.refresh.removeValue(forKey: id) } }
        let models = try await CloudDiscovery.list(base: provider.profile.base, key: key, configuration: configuration)
        try Task.checkCancellation()
        guard providerAccess.refresh[id] == token, let index = providers.firstIndex(where: { $0.id == id }) else {
            throw CancellationError()
        }
        var next = providerState
        // Selection may have changed while the server was answering. Resolve
        // against the current profile, keeping manual IDs and overrides intact.
        let lostSelection = next.providers[index].refreshModels(models)
        let lostActiveModel = lostSelection && next.activeID == id
        if lostActiveModel { next.session = UUID() }
        try publishProviders(next)
        if lostActiveModel {
            if selection == Self.remote { selection = "" }
            providerDidChange()
        }
    }

    private static var staleProvider: NoikosError {
        NoikosError("Этот список устарел. Обновите модели сервера.")
    }
}
