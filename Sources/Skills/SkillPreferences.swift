import Foundation

struct SkillPreferences {
    private static let directoryKey = "supergem.skills.directory"
    private static let folderDisabledKey = "supergem.skills.disabledByFolder"
    private static let disabledKey = "supergem.skills.disabled"

    let defaults: UserDefaults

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
        case .bundled: "supergem.skills.selection.bundled"
        case .user: "supergem.skills.selection.user." + directory.path
        case .all: "supergem.skills.selection.all." + directory.path
        }
    }
}
