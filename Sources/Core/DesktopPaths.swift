import Foundation

enum DesktopPaths {
    static let configuredRootKey = "storage.dataDirectory"
    static let environmentKey = "SUPERGEM_DATA_DIR"
    static let portableFolderName = "SuperGemData"

    static var defaultRoot: URL {
        #if DEBUG
        let name = "SuperGem Desktop Debug"
        #else
        let name = "SuperGem Desktop"
        #endif
        return URL.applicationSupportDirectory.appendingPathComponent(name, isDirectory: true)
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

    static var isPortableOverride: Bool {
        portableOverrideRoot(environment: ProcessInfo.processInfo.environment, bundleURL: Bundle.main.bundleURL) != nil
    }

    static var isCustomRoot: Bool {
        root.standardizedFileURL.path != defaultRoot.standardizedFileURL.path
    }

    static func configuredRoot(defaults: UserDefaults = .standard) -> URL? {
        guard let path = defaults.string(forKey: configuredRootKey), path.hasPrefix("/"), path != "/" else { return nil }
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
        if let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/"), raw != "/", !raw.contains("\0") {
            return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        }
        if bundleURL.pathExtension == "app" {
            let adjacent = bundleURL.deletingLastPathComponent()
                .appendingPathComponent(portableFolderName, isDirectory: true)
            if ModelDownloadStaging.isDirectory(adjacent) {
                return adjacent.resolvingSymlinksInPath().standardizedFileURL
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
}

struct DesktopCompute: Sendable {
    enum Mode: String, CaseIterable, Sendable {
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
