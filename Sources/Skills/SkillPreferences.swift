import Foundation

struct SkillPreferences {
    private static let directoryKey = "noikos.skills.directory"
    private static let folderDisabledKey = "noikos.skills.disabledByFolder"
    private static let disabledKey = "noikos.skills.disabled"
    private static let selectionPrefix = "noikos.skills.selection."

    let defaults: UserDefaults

    init(defaults: UserDefaults, home: URL = .homeDirectory) {
        self.defaults = defaults
        let legacyPrefix = "supergem.skills."
        for key in ["directory", "disabledByFolder", "disabled", "selection.bundled"] {
            DesktopPreferenceMigration.rename(legacyPrefix + key, to: "noikos.skills." + key, in: defaults)
        }
        let scopes = ["user.", "all."]
        for key in defaults.dictionaryRepresentation().keys
        where scopes.contains(where: { key.hasPrefix(legacyPrefix + "selection." + $0) }) {
            let current = "noikos.skills." + key.dropFirst(legacyPrefix.count)
            DesktopPreferenceMigration.rename(key, to: current, in: defaults)
        }
        if let original = defaults.string(forKey: Self.directoryKey),
           let moved = DesktopPaths.relocatedProjectPath(original, isDirectory: true, home: home) {
            defaults.set(moved, forKey: Self.directoryKey)
        }
        DesktopPreferenceMigration.relocateDictionaryKeys(Self.folderDisabledKey, in: defaults, home: home)
        DesktopPreferenceMigration.relocatePathKeys(
            prefixes: scopes.map { Self.selectionPrefix + $0 }, in: defaults, home: home
        )
    }

    var selectedDirectory: URL? {
        defaults.string(forKey: Self.directoryKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    func setDirectory(_ directory: URL?) {
        defaults.set(directory?.path, forKey: Self.directoryKey)
    }

    private var disabledByFolder: [String: [String]] {
        defaults.dictionary(forKey: Self.folderDisabledKey) as? [String: [String]] ?? [:]
    }

    func disabledIDs(in directory: URL) -> Set<String> {
        Set(defaults.stringArray(forKey: Self.disabledKey) ?? []).union(disabledByFolder[directory.path] ?? [])
    }

    func saveDisabledIDs(_ ids: Set<String>, bundledIDs: Set<String>, directory: URL) {
        // A folder switch must not re-enable a built-in skill the user turned off.
        defaults.set(ids.intersection(bundledIDs).sorted(), forKey: Self.disabledKey)
        var folders = disabledByFolder
        let local = ids.subtracting(bundledIDs)
        folders[directory.path] = local.isEmpty ? nil : local.sorted()
        defaults.set(folders, forKey: Self.folderDisabledKey)
    }

    func selection(in scope: SkillLibrary.Scope, directory: URL) -> [String] {
        defaults.stringArray(forKey: selectionKey(scope, directory: directory)) ?? []
    }

    func saveSelection(_ ids: Set<String>?, in scope: SkillLibrary.Scope, directory: URL) {
        defaults.set(ids?.sorted(), forKey: selectionKey(scope, directory: directory))
    }

    private func selectionKey(_ scope: SkillLibrary.Scope, directory: URL) -> String {
        switch scope {
        case .bundled: Self.selectionPrefix + "bundled"
        case .user: Self.selectionPrefix + "user." + directory.path
        case .all: Self.selectionPrefix + "all." + directory.path
        }
    }
}
