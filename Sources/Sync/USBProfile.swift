import Foundation

// The cable only carries the requested data. No defaults domain, chat snapshot or API credentials.
enum ProfileSection: String, CaseIterable {
    case roles, memory, reminders
}

enum USBProfile: Codable, Equatable {
    typealias Role = AssistantRole

    case roles([Role], defaultID: String, stock: Set<String>)
    case memory([PersonalFact])
    case reminders([NoikosReminder])

    var section: ProfileSection {
        switch self {
        case .roles: .roles
        case .memory: .memory
        case .reminders: .reminders
        }
    }

    static func == (lhs: USBProfile, rhs: USBProfile) -> Bool {
        switch (lhs, rhs) {
        case (.roles(let a, let first, let localStock), .roles(let b, let second, let remoteStock)):
            a == b && first == second && localStock == remoteStock
        case (.memory(let a), .memory(let b)): a == b
        case (.reminders(let a), .reminders(let b)):
            a.sorted { $0.id.uuidString < $1.id.uuidString } == b.sorted { $0.id.uuidString < $1.id.uuidString }
        default: false
        }
    }

    // Preset flags and the presentation order of roles belong to the device.
    func matches(_ other: USBProfile) -> Bool {
        if case .roles(let a, let first, _) = self, case .roles(let b, let second, _) = other {
            return first == second && a.sorted { $0.id < $1.id } == b.sorted { $0.id < $1.id }
        }
        return self == other
    }

    enum Reply: Codable {
        case snapshot(USBProfile)
        case saved
        case failed(String)
    }

    static func read<Value: Decodable>(_ type: Value.Type, at file: URL) throws -> Value {
        let handle = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard handle >= 0 else { throw NoikosError("Не удалось открыть пакет синхронизации.") }
        let input = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(handle, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...8_388_608).contains(info.st_size),
              let data = try input.read(upToCount: Int(info.st_size)), data.count == info.st_size,
              let value = try? JSONDecoder().decode(type, from: data) else {
            throw NoikosError("Не удалось прочитать данные. Обновите Noikos на обоих устройствах.")
        }
        return value
    }
}
