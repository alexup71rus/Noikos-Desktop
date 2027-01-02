import Foundation
import CryptoKit

protocol ProfileTransport: Sendable {
    func copyProfile(_ local: URL, toPhone: Bool) async throws
}
extension KiwixCable: ProfileTransport {}

// The phone snapshots only the selected section and accepts one matching commit.
// It discards the data after applying it, on interruption, or on leaving the app.
@MainActor
struct ProfileTransfer {
    let roles: AssistantRoles
    let hub: ToolHub
    let phone: any ProfileTransport
    let device: UUID

    private func local(_ section: ProfileSection) throws -> USBProfile {
        switch section {
        case .roles: try roles.synchronizedRoles()
        case .memory: .memory(try hub.synchronizedFacts())
        case .reminders: .reminders(try hub.reminders.synchronizedRecords())
        }
    }

    func sync(_ section: ProfileSection) async throws -> String {
        try Task.checkCancellation()
        let id = UUID()
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "Noikos-Profile-" + id.uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }

        let link = Link(phone: phone, folder: folder, id: id)
        let before = try local(section)
        do {
            try await link.send(section.rawValue)
            guard case .snapshot(let remote) = try await link.receive("reply") else {
                throw NoikosError("Не удалось получить данные с iPhone.")
            }
            // Store only the baseline for this installation, not the contents of the phone.
            let peer = SHA256.hash(data: Data(device.uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
            let key = "deviceSync." + peer + "." + section.rawValue
            let baseline = hub.defaults.data(forKey: key).flatMap {
                try? JSONDecoder().decode(ProfileBaseline.self, from: $0)
            } ?? ProfileBaseline()
            let merged = try baseline.merge(mac: before, phone: remote)
            let data = try JSONEncoder().encode(merged.data)
            guard data.count <= 8_388_608 else { throw NoikosError("Данные не помещаются в пакет синхронизации.") }
            let updated = section == .reminders ? nil : try JSONEncoder().encode(ProfileBaseline(merged.data))
            let changed = !merged.data.matches(before) || !merged.data.matches(remote)
            try await link.send("input", data: data)
            guard try local(section) == before else { throw Self.edited }
            try Task.checkCancellation()
            try await link.send("apply")
            guard case .saved = try await link.receive("ack") else {
                throw NoikosError("iPhone не подтвердил сохранение. Повторите обмен.")
            }
            // Never replace edits made during the trip across the cable.
            guard try local(section) == before else { throw Self.edited }
            switch merged.data {
            case let .roles(entries, defaultID, _): try roles.applySynchronizedRoles(entries, defaultID: defaultID)
            case let .memory(facts): try hub.applySynchronizedFacts(facts)
            case let .reminders(entries):
                if !before.matches(merged.data) { try hub.reminders.applySynchronized(entries) }
            }
            guard try local(section).matches(merged.data) else { throw Self.edited }
            if let updated { hub.defaults.set(updated, forKey: key) }
            await link.finish()
            return merged.summary(changed: changed)
        } catch {
            await link.finish()
            throw error
        }
    }

    private static let edited = NoikosError("Данные на Mac изменились. Повторите синхронизацию.")

    private struct Link: Sendable {
        let phone: any ProfileTransport
        let folder: URL
        let id: UUID
        func file(_ suffix: String) -> URL { folder.appendingPathComponent(id.uuidString + "." + suffix) }

        func send(_ suffix: String, data: Data = Data([1])) async throws {
            try Task.checkCancellation()
            let url = file(suffix)
            try data.write(to: url, options: .atomic)
            try await phone.copyProfile(url, toPhone: true)
        }

        func receive(_ suffix: String) async throws -> USBProfile.Reply {
            let url = file(suffix)
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            repeat {
                try await Task.sleep(for: .milliseconds(200))
                do { try await phone.copyProfile(url, toPhone: false) }
                catch {
                    try Task.checkCancellation()
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                let reply = try USBProfile.read(USBProfile.Reply.self, at: url)
                if case .failed(let reason) = reply { throw NoikosError(reason) }
                return reply
            } while ContinuousClock.now < deadline
            throw NoikosError("iPhone не ответил. Оставьте Noikos открытым на экране и повторите обмен.")
        }

        func finish() async {
            // Clear personal data even when the parent job was cancelled.
            await Task.detached { try? await send("finish") }.value
        }
    }
}
