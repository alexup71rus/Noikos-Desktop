import Foundation

enum ModelFolders {
    enum Role: String, Identifiable {
        case models = "modelDirectory"
        case adapters = "adapterDirectory"
        var id: String { rawValue }
        var title: String { self == .models ? "Модели и модули зрения" : "Адаптеры LoRA" }
    }

    static func saved(_ role: Role, in defaults: UserDefaults) -> URL? {
        guard let path = defaults.string(forKey: role.rawValue), path.hasPrefix("/"), path != "/" else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func parse(_ path: String) throws -> URL {
        var path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.count >= 2, let first = path.first, first == path.last, first == "'" || first == "\"" {
            path = String(path.dropFirst().dropLast())
        }
        if path.hasPrefix("~/") {
            path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(String(path.dropFirst(2))).path
        }
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw SuperGemError("Укажите полный путь к папке, начиная с / или ~/.")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func accessible(_ directory: URL) -> Bool {
        ModelDownloadStaging.isDirectory(directory) && FileManager.default.isReadableFile(atPath: directory.path)
            && directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path
    }

    static func validate(_ url: URL) throws -> URL {
        guard url.isFileURL, (url.host ?? "").isEmpty else { throw SuperGemError("Выберите локальную папку.") }
        let directory = url.resolvingSymlinksInPath().standardizedFileURL
        guard directory.path != "/", !directory.pathComponents.contains(".staging"), accessible(directory) else {
            throw SuperGemError("Папка недоступна. Проверьте путь и подключение диска.")
        }
        return directory
    }
}
