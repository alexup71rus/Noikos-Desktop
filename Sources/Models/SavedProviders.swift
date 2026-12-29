import Foundation

struct ProviderCredential {
    static let legacyAccount = "chatProvider"
    var read: (String) -> String?
    var write: (String?, String) throws -> Void

    static let keychain = Self(read: ToolSecrets.get, write: ToolSecrets.set)
}

struct SavedProvider: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var profile: RemoteProfile
    var models: [RemoteProfile]
    fileprivate var credentialID: UUID
    var livePreviewCredentialID: UUID { credentialID }
    fileprivate var legacyKeyPending = false
    // A manually entered model must still work when the server does not list it.
    fileprivate var selectedFromCatalog: Bool?
    var hasCatalogSelection: Bool {
        !profile.model.isEmpty && (selectedFromCatalog ?? models.contains(profile))
    }

    fileprivate var account: String {
        "chatProvider." + id.uuidString + "." + credentialID.uuidString
    }

    func key(using credential: ProviderCredential) -> String? {
        credential.read(account) ?? (legacyKeyPending ? credential.read(ProviderCredential.legacyAccount) : nil)
    }

    func storeKey(_ value: String?, using credential: ProviderCredential) throws {
        try credential.write(value, account)
    }

    func deleteKey(using credential: ProviderCredential) throws {
        try storeKey(nil, using: credential)
        if legacyKeyPending { try credential.write(nil, ProviderCredential.legacyAccount) }
    }

    mutating func select(_ model: RemoteProfile, fromCatalog: Bool) {
        profile = tag(model)
        selectedFromCatalog = fromCatalog
    }

    mutating func refreshModels(_ discovered: [RemoteProfile]) -> Bool {
        let hadCatalogSelection = hasCatalogSelection
        models = discovered.map { tag($0) }
        guard hadCatalogSelection else { return false }
        if let updated = models.first(where: { $0.model == profile.model }) {
            profile = updated
            return false
        }
        let empty = CloudDiscovery.inferred(base: profile.base, model: "")
        select(empty, fromCatalog: false)
        return true
    }

    static func edited(profile: RemoteProfile, name: String, previous: Self?,
                       replaceKey: Bool, invalidatesModels: Bool) -> Self {
        var saved = Self(id: previous?.id ?? UUID(), name: name, profile: profile,
                         models: invalidatesModels ? [] : previous?.models ?? [],
                         credentialID: replaceKey ? UUID() : previous?.credentialID ?? UUID(),
                         legacyKeyPending: !replaceKey && previous?.legacyKeyPending == true)
        saved.profile.providerID = saved.id
        saved.profile.providerSession = nil
        saved.profile.usesLegacyGenerationSettings = previous?.profile.usesLegacyGenerationSettings
        saved.selectedFromCatalog = previous?.hasCatalogSelection == true && previous?.profile == saved.profile
        return saved
    }

    fileprivate func tag(_ value: RemoteProfile, session: UUID? = nil) -> RemoteProfile {
        var value = value
        value.providerID = id
        value.providerSession = session
        value.usesLegacyGenerationSettings = profile.usesLegacyGenerationSettings
        return value
    }
}

struct SavedProviderState: Codable {
    private static let storageKey = "savedCloudProviders"
    var providers: [SavedProvider] = []
    var activeID: UUID?
    var session = UUID()

    var active: SavedProvider? {
        providers.first { $0.id == activeID }
    }

    var activeProfile: RemoteProfile {
        guard let active else { return RemoteProfile() }
        return active.tag(active.profile, session: session)
    }

    static func open(defaults: UserDefaults, credential: ProviderCredential) -> Self {
        var store: Self
        if let data = defaults.data(forKey: storageKey) {
            store = (try? JSONDecoder().decode(Self.self, from: data)) ?? .init()
        } else {
            store = .init()
            guard let legacy = defaults.data(forKey: "remoteProfile"),
                  (try? JSONDecoder().decode(RemoteProfile.self, from: legacy)) != nil else { return store }
            var profile = RemoteProfile.load(defaults: defaults)
            guard let endpoint = profile.endpoint else { return store }
            profile.usesLegacyGenerationSettings = true
            let id = UUID()
            let models = defaults.data(forKey: "cloudModels")
                .flatMap { try? JSONDecoder().decode([RemoteProfile].self, from: $0) } ?? []
            var migrated = SavedProvider(id: id, name: Self.defaultName(for: profile),
                                         profile: profile, models: [], credentialID: UUID(),
                                         legacyKeyPending: true)
            migrated.models = models.filter {
                $0.endpoint == endpoint && CloudDiscovery.isChatModel(base: $0.base, model: $0.model)
            }.map { migrated.tag($0) }
            store.providers = [migrated]
            store.activeID = id
            guard (try? store.persist(in: defaults)) != nil else { return store }
            defaults.removeObject(forKey: "remoteProfile")
            defaults.removeObject(forKey: "cloudModels")
        }
        if let index = store.providers.firstIndex(where: \.legacyKeyPending),
           let old = credential.read(ProviderCredential.legacyAccount) {
            // Commit the new account before releasing the legacy key. A failed
            // Keychain migration can be retried on the next launch.
            let provider = store.providers[index]
            do {
                try credential.write(old, provider.account)
                try credential.write(nil, ProviderCredential.legacyAccount)
                store.providers[index].legacyKeyPending = false
                try store.persist(in: defaults)
            } catch {
                store.providers[index].legacyKeyPending = true
            }
        }
        return store
    }

    func persist(in defaults: UserDefaults) throws {
        let data = try JSONEncoder().encode(self)
        defaults.set(data, forKey: Self.storageKey)
    }

    static func defaultName(for profile: RemoteProfile) -> String {
        CloudDiscovery.isOpenAI(profile.base) ? "OpenAI" : profile.endpoint?.host ?? "Сервер"
    }

    static func key(for profile: RemoteProfile, defaults: UserDefaults = .standard,
                    credential: ProviderCredential = .keychain) throws -> String? {
        guard defaults.string(forKey: "selectedModel") == "external",
              let data = defaults.data(forKey: storageKey),
              let store = try? JSONDecoder().decode(Self.self, from: data),
              let provider = store.active, profile.providerID == provider.id,
              profile.providerSession == store.session, profile.base == provider.profile.base,
              profile.endpoint == provider.profile.endpoint, profile.model == provider.profile.model else {
            throw SuperGemError("Сервер изменился. Выберите модель заново.")
        }
        let key = provider.key(using: credential)
        if CloudDiscovery.isOpenAI(profile.base), key == nil {
            throw SuperGemError("Укажите ключ OpenAI в настройках сервера.")
        }
        return key
    }
}
