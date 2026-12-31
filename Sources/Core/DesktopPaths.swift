import Foundation

enum DesktopPaths {
    static let configuredRootKey = "storage.dataDirectory"
    static let environmentKey = "NOIKOS_DATA_DIR"
    static let portableFolderName = "NoikosData"
    private static let legacyEnvironmentKey = "SUPERGEM_DATA_DIR"
    private static let legacyPortableFolderName = "SuperGemData"

    static let defaultRoot = applicationSupportRoot(in: .applicationSupportDirectory)

    static func applicationSupportRoot(in directory: URL) -> URL {
        #if DEBUG
        let suffix = " Desktop Debug"
        #else
        let suffix = " Desktop"
        #endif
        let legacy = directory.appendingPathComponent("SuperGem" + suffix, isDirectory: true)
        if ModelDownloadStaging.isDirectory(legacy.resolvingSymlinksInPath()) { return legacy }
        return directory.appendingPathComponent("Noikos" + suffix, isDirectory: true)
    }

    static let root: URL = resolveRoot(
        environment: ProcessInfo.processInfo.environment,
        bundleURL: Bundle.main.bundleURL,
        defaults: .standard,
        defaultRoot: defaultRoot
    )

    static var sileroRoot: URL {
        root.appending(path: "Silero", directoryHint: .isDirectory)
    }

    static var recognitionRoot: URL { recognitionRoot(in: root) }

    static func recognitionRoot(in dataRoot: URL) -> URL {
        dataRoot.appending(path: "SpeechRecognition", directoryHint: .isDirectory)
    }

    static var isPortableOverride: Bool {
        portableOverrideRoot(environment: ProcessInfo.processInfo.environment, bundleURL: Bundle.main.bundleURL) != nil
    }

    static var isCustomRoot: Bool {
        root.standardizedFileURL.path != defaultRoot.standardizedFileURL.path
    }

    static func configuredRoot(defaults: UserDefaults = .standard) -> URL? {
        guard let saved = defaults.string(forKey: configuredRootKey),
              saved.hasPrefix("/"), saved != "/", !saved.contains("\0") else { return nil }
        let path = relocatedProjectPath(saved, isDirectory: true) ?? saved
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func setConfiguredRoot(_ url: URL?, defaults: UserDefaults = .standard) throws {
        guard let url else {
            defaults.removeObject(forKey: configuredRootKey)
            return
        }
        let validated = try ModelFolders.validate(url)
        defaults.set(validated.path, forKey: configuredRootKey)
    }

    static func portableOverrideRoot(environment: [String: String], bundleURL: URL) -> URL? {
        for key in [environmentKey, legacyEnvironmentKey] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               raw.hasPrefix("/"), raw != "/", !raw.contains("\0") {
                let path = relocatedProjectPath(raw, isDirectory: true) ?? raw
                return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            }
        }
        if bundleURL.pathExtension == "app" {
            for name in [portableFolderName, legacyPortableFolderName] {
                let adjacent = bundleURL.deletingLastPathComponent()
                    .appendingPathComponent(name, isDirectory: true)
                if ModelDownloadStaging.isDirectory(adjacent) {
                    return adjacent.resolvingSymlinksInPath().standardizedFileURL
                }
            }
        }
        return nil
    }

    static func resolveRoot(environment: [String: String], bundleURL: URL,
                            defaults: UserDefaults, defaultRoot: URL) -> URL {
        if let portable = portableOverrideRoot(environment: environment, bundleURL: bundleURL) {
            return portable
        }
        if let saved = configuredRoot(defaults: defaults), ModelFolders.accessible(saved) {
            return saved.resolvingSymlinksInPath().standardizedFileURL
        }
        return defaultRoot
    }

    static func relocatedProjectPath(
        _ path: String, isDirectory: Bool? = nil, home: URL = .homeDirectory
    ) -> String? {
        let projects = home.appending(path: "Documents/HomeProjects").path
        // Only these two project folders were renamed. Leave other folders and
        // an existing original item alone, including model folders with old names.
        for (oldName, newName) in [("SuperGem", "Noikos"), ("SuperGemDesktop", "NoikosDesktop")] {
            let original = projects + "/" + oldName
            guard path == original || path.hasPrefix(original + "/"),
                  !path.contains("\0"),
                  !path.split(separator: "/").contains(".."),
                  !FileManager.default.fileExists(atPath: path) else { continue }
            let candidate = projects + "/" + newName + path.dropFirst(original.count)
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate, isDirectory: &directory),
                  isDirectory == nil || directory.boolValue == isDirectory else { return nil }
            return candidate
        }
        return nil
    }
}

enum DesktopPreferenceMigration {
    static func rename(_ oldKey: String, to newKey: String, in defaults: UserDefaults) {
        guard let value = defaults.object(forKey: oldKey) else { return }
        if defaults.object(forKey: newKey) == nil { defaults.set(value, forKey: newKey) }
        defaults.removeObject(forKey: oldKey)
    }

    static func relocatePaths(in defaults: UserDefaults, home: URL = .homeDirectory) {
        for key in [DesktopPaths.configuredRootKey, ModelFolders.Role.models.rawValue, ModelFolders.Role.adapters.rawValue] {
            if let original = defaults.string(forKey: key),
               let moved = DesktopPaths.relocatedProjectPath(original, isDirectory: true, home: home) {
                defaults.set(moved, forKey: key)
            }
        }
        relocatePathKeys(prefixes: ["folderModels."], in: defaults, home: home)
        relocateCompanionPaths(in: defaults, home: home)
    }

    static func relocateCompanionPaths(in defaults: UserDefaults, home: URL = .homeDirectory) {
        if let original = defaults.string(forKey: "companion.selection"),
           let moved = DesktopPaths.relocatedProjectPath(original, home: home) {
            defaults.set(moved, forKey: "companion.selection")
        }
        if let recent = defaults.stringArray(forKey: "companion.recent") {
            let updated = recent.map { DesktopPaths.relocatedProjectPath($0, home: home) ?? $0 }
            if updated != recent {
                var seen = Set<String>()
                defaults.set(updated.filter { seen.insert($0).inserted }, forKey: "companion.recent")
            }
        }
        relocateDictionaryKeys("companion.physics", in: defaults, home: home)
        relocateDictionaryKeys("companion.repeatingActions", in: defaults, home: home)
        relocatePathKeys(prefixes: ["companion.height.model.", "companion.events."], in: defaults, home: home)
    }

    static func relocateDictionaryKeys(_ key: String, in defaults: UserDefaults, home: URL) {
        guard var map = defaults.dictionary(forKey: key) else { return }
        var changed = false
        for (original, value) in map {
            guard let moved = DesktopPaths.relocatedProjectPath(original, home: home) else { continue }
            if map[moved] == nil { map[moved] = value }
            map.removeValue(forKey: original)
            changed = true
        }
        if changed { defaults.set(map, forKey: key) }
    }

    static func relocatePathKeys(prefixes: [String], in defaults: UserDefaults, home: URL) {
        for key in defaults.dictionaryRepresentation().keys {
            guard let prefix = prefixes.first(where: { key.hasPrefix($0) }),
                  let moved = DesktopPaths.relocatedProjectPath(String(key.dropFirst(prefix.count)), home: home)
            else { continue }
            rename(key, to: prefix + moved, in: defaults)
        }
    }

    static func migrateWindowFrames(in defaults: UserDefaults) {
        for name in ["Main", "Settings"] {
            rename("NSWindow Frame SuperGem " + name, to: "NSWindow Frame Noikos " + name, in: defaults)
        }
    }
}

struct DesktopCompute: Sendable {
    enum Mode: String, CaseIterable, Codable, Sendable {
        case cpu = "CPU"
        case gpu = "GPU"
        case hybrid = "CPU + GPU"

        var usesGPU: Bool { self != .cpu }
        var usesCPUThreads: Bool { self != .gpu }
    }

    private static let modePreferencePrefix = "local.compute."

    static func mode(for modelID: String, defaults: UserDefaults = .standard) -> Mode {
        defaults.string(forKey: modePreferencePrefix + modelID).flatMap(Mode.init(rawValue:)) ?? .gpu
    }

    static func setMode(_ mode: Mode, for modelID: String, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: modePreferencePrefix + modelID)
    }

    static let maximum = max(1, ProcessInfo.processInfo.activeProcessorCount)
    static let defaultThreads = min(8, maximum)
    private static let preference = "local.cpuThreads"

    let mode: Mode
    let threads: Int32

    init(mode: Mode = .gpu, threads: Int = defaultThreads) {
        self.mode = mode
        self.threads = Int32(min(max(1, threads), Self.maximum))
    }

    static func load(for modelID: String, defaults: UserDefaults = .standard) -> Self {
        let mode = mode(for: modelID, defaults: defaults)
        // Keep the old global setting as the fallback, including for Metal's CPU work.
        let legacy = defaults.integer(forKey: preference)
        let fallback = (1...maximum).contains(legacy) ? legacy : defaultThreads
        let value = defaults.integer(forKey: preference + "." + modelID)
        return Self(mode: mode, threads: mode.usesCPUThreads && value > 0 ? value : fallback)
    }

    static func setThreads(_ count: Int, for modelID: String, defaults: UserDefaults = .standard) {
        guard (1...maximum).contains(count) else { return }
        defaults.set(count, forKey: preference + "." + modelID)
    }
}
