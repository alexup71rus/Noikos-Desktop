import Foundation

// The phone owns its catalog. Only requests, replies and uncommitted uploads
// cross the USB inbox. Paths for installed ZIMs are always derived from UUIDs.
enum KiwixUSB {
    struct Entry: Codable, Sendable {
        let archive: KiwixArchive
        let sha256: String
    }

    struct Request: Codable, Sendable {
        let id: UUID
        var upload: Entry? = nil
    }

    struct Reply: Codable, Sendable {
        let id: UUID
        let entries: [Entry]
        let availableBytes: Int64
        var error: String? = nil
    }

    // Keep the Mac identity local to the preview. Rechecking it is constant
    // time even for very large ZIMs. iPhone verifies the SHA of the actual copy.
    struct FileStamp: Equatable {
        private let device: dev_t
        private let inode: ino_t
        private let seconds: Int
        private let nanoseconds: Int

        init(_ url: URL, size: Int64) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else {
                throw NoikosError("Файл архива Kiwix недоступен или изменился.")
            }
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    struct Plan {
        let phone: any KiwixUSBTransport
        let downloads: [Entry]
        let uploads: [Entry]

        let sources: [UUID: FileStamp]

        init(phone: any KiwixUSBTransport, mac: [Entry], remote: Reply, sources: [UUID: FileStamp]) throws {
            self.sources = sources
            var onMac = Set(mac.map(\.sha256))
            var onPhone = Set(remote.entries.map(\.sha256))
            var ids = Set<UUID>()
            for entry in remote.entries {
                guard entry.archive.size > 0, ids.insert(entry.archive.id).inserted,
                      entry.sha256.utf8.count == 64, entry.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw NoikosError("Не удалось проверить список архивов iPhone.") }
            }
            self.phone = phone
            downloads = remote.entries.filter { onMac.insert($0.sha256).inserted }
            uploads = mac.filter { onPhone.insert($0.sha256).inserted }
            guard bytes(uploads) <= max(0, remote.availableBytes) else {
                throw NoikosError("На iPhone недостаточно места. Для синхронизации нужно \(ModelFile.format(bytes(uploads))).")
            }
        }

        var count: Int { downloads.count + uploads.count }
        var downloadBytes: Int64 { bytes(downloads) }
        var summary: String {
            [downloads.isEmpty ? nil : "На Mac · \(downloads.count) шт. (\(ModelFile.format(downloadBytes)))",
             uploads.isEmpty ? nil : "На iPhone · \(uploads.count) шт. (\(ModelFile.format(bytes(uploads))))"]
                .compactMap { $0 }.joined(separator: "   ")
        }

        private func bytes(_ entries: [Entry]) -> Int64 {
            entries.reduce(0) { min($0, Int64.max - $1.archive.size) + $1.archive.size }
        }
    }

    static func digest(_ url: URL, size: Int64) async throws -> String {
        try Task.checkCancellation()
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false, size > 0 else {
            throw NoikosError("Файл архива Kiwix недоступен.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.seekToEnd() == size else { throw NoikosError("Размер архива Kiwix изменился.") }
        return try file.sha256FromStart()
    }

    static func verify(_ url: URL, entry: Entry) async throws -> ZIMInfo {
        guard try await digest(url, size: entry.archive.size) == entry.sha256 else {
            throw NoikosError("Копия не совпадает с архивом на iPhone. Повторите синхронизацию.")
        }
        return try ZIMReader.inspect(url)
    }
}

protocol KiwixUSBTransport: Sendable {
    func manifest() async throws -> KiwixUSB.Reply
    func receive(_ entry: KiwixUSB.Entry, to url: URL) async throws
    func send(_ entry: KiwixUSB.Entry, from url: URL) async throws
}

actor KiwixCable: KiwixUSBTransport {
    private static let root = "Library/Application Support/Kiwix/"
    private static let inbox = root + "USB/"
    private static let profileInbox = "Library/Caches/NoikosProfileUSB/"
    private static let openNoikos = "Обновите Noikos на iPhone и держите приложение открытым во время синхронизации."
    private static let reconnect = "Подключите разблокированный iPhone кабелем и откройте на нём Noikos."
    private static let setup = "Для синхронизации установите Xcode и подключите к нему iPhone."
    private var device: UUID?
    private var bundleID: String?
    private var verifiedInbox = false

    static func wiredPhone(_ data: Data) throws -> UUID {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let result = json?["result"] as? [String: Any]
        let devices = result?["devices"] as? [[String: Any]] ?? []
        let phones = devices.compactMap { item -> UUID? in
            guard let hw = item["hardwareProperties"] as? [String: Any],
                  let link = item["connectionProperties"] as? [String: Any],
                  hw["deviceType"] as? String == "iPhone", hw["reality"] as? String == "physical",
                  link["pairingState"] as? String == "paired", link["transportType"] as? String == "wired",
                  let id = item["identifier"] as? String else { return nil }
            return UUID(uuidString: id)
        }
        guard let phone = phones.first else { throw NoikosError(reconnect) }
        guard phones.count == 1 else { throw NoikosError("Оставьте подключённым только один iPhone.") }
        return phone
    }

    func checkCable() async throws -> UUID {
        let data = try await Self.run(["list", "devices"], json: true, failure: Self.setup)
        let phone = try Self.wiredPhone(data)
        guard device == nil || device == phone else { throw NoikosError("Подключён другой iPhone. Повторите сверку.") }
        device = phone
        return phone
    }

    static func noikosID(_ data: Data) throws -> String {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let result = json?["result"] as? [String: Any]
        let apps = result?["apps"] as? [[String: Any]] ?? []
        let ids = apps.compactMap { app -> String? in
            guard app["name"] as? String == "Noikos", app["builtByDeveloper"] as? Bool == true,
                  app["containerAccessible"] as? Bool == true, let id = app["bundleIdentifier"] as? String,
                  !id.isEmpty, !id.hasPrefix("-") else { return nil }
            return id
        }
        guard let id = ids.first else { throw NoikosError("Установите Noikos на iPhone через Xcode и откройте приложение.") }
        guard ids.count == 1 else { throw NoikosError("Найдено несколько сборок Noikos на iPhone. Оставьте одну для синхронизации.") }
        return id
    }

    private func container(_ phone: UUID) async throws -> String {
        if let bundleID { return bundleID }
        let apps = try await Self.run(["device", "info", "apps", "--device", phone.uuidString,
                                       "--require-container-access", "--filter", "name == 'Noikos'"],
                                      json: true, failure: Self.reconnect)
        let id = try Self.noikosID(apps)
        bundleID = id
        return id
    }

    private func verifyInbox(_ phone: UUID) async throws {
        guard !verifiedInbox else { return }
        let id = try await container(phone)
        _ = try await Self.run(["device", "info", "files", "--device", phone.uuidString,
                                "--domain-type", "appDataContainer", "--domain-identifier", id,
                                "--subdirectory", Self.inbox, "--no-recurse"],
                               failure: Self.openNoikos)
        verifiedInbox = true
    }

    private func copy(phone: UUID, toPhone: Bool, local: URL, remote: String, archive: Bool = false) async throws {
        let id = try await container(phone)
        let paths = toPhone ? [local.path, remote] : [remote, local.path]
        _ = try await Self.run(["device", "copy", toPhone ? "to" : "from", "--device", phone.uuidString,
                                "--domain-type", "appDataContainer", "--domain-identifier", id,
                                "--source", paths[0], "--destination", paths[1]],
                               timeout: archive ? 14400 : 20,
                               failure: archive ? "Передача прервана. Проверьте кабель и свободное место." : Self.openNoikos)
    }

    func copyProfile(_ local: URL, toPhone: Bool) async throws {
        let name = local.lastPathComponent
        guard local.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw NoikosError("Некорректное имя файла синхронизации.")
        }
        let phone = try await checkCable()
        try await copy(phone: phone, toPhone: toPhone, local: local, remote: Self.profileInbox + name)
        _ = try await checkCable()
    }

    func manifest() async throws -> KiwixUSB.Reply {
        try await exchange(.init(id: UUID()))
    }

    func receive(_ entry: KiwixUSB.Entry, to url: URL) async throws {
        let phone = try await checkCable()
        try await copy(phone: phone, toPhone: false, local: url,
                       remote: Self.root + entry.archive.id.uuidString + ".zim", archive: true)
        _ = try await checkCable()
    }

    func send(_ entry: KiwixUSB.Entry, from url: URL) async throws {
        let request = KiwixUSB.Request(id: UUID(), upload: entry)
        let phone = try await checkCable()
        try await verifyInbox(phone)
        try await copy(phone: phone, toPhone: true, local: url,
                       remote: Self.inbox + request.id.uuidString + ".upload", archive: true)
        let reply = try await exchange(request)
        guard reply.entries.contains(where: { $0.sha256 == entry.sha256 }) else {
            throw NoikosError("iPhone не подтвердил добавление архива.")
        }
    }

    private func exchange(_ request: KiwixUSB.Request) async throws -> KiwixUSB.Reply {
        let phone = try await checkCable()
        try await verifyInbox(phone)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appending(path: "Noikos-Kiwix-" + request.id.uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let outbox = scratch.appending(path: "request.json")
        try JSONEncoder().encode(request).write(to: outbox)
        try await copy(phone: phone, toPhone: true, local: outbox, remote: Self.inbox + "request.json")
        // The phone hashes the full upload before committing it. Allow a
        // larger verification window for multi-gigabyte offline libraries.
        let extra = min(14_400, (request.upload?.archive.size ?? 0) / 32_000_000)
        let deadline = ContinuousClock.now.advanced(by: .seconds(300 + extra))
        var previousCheck = ContinuousClock.now
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(650))
            if previousCheck.duration(to: .now) > .seconds(5) {
                _ = try await checkCable()
                previousCheck = .now
            }
            let url = scratch.appending(path: "reply.json")
            defer { try? fm.removeItem(at: url) }
            do {
                try await copy(phone: phone, toPhone: false, local: url, remote: Self.inbox + "reply.json")
            } catch {
                try Task.checkCancellation()
                continue
            }
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16_777_216 else {
                throw NoikosError("Список архивов iPhone слишком большой.")
            }
            let reply = try JSONDecoder().decode(KiwixUSB.Reply.self, from: Data(contentsOf: url))
            guard reply.id == request.id else { continue }
            if let error = reply.error { throw NoikosError(error) }
            _ = try await checkCable()
            return reply
        }
        throw NoikosError("Нет ответа от iPhone. Держите Noikos открытым на экране и повторите сверку.")
    }

    private static func run(_ args: [String], json: Bool = false, timeout: Int = 20, failure: String) async throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = ["devicectl"] + args + ["--timeout", String(timeout)] + (json ? ["--json-output", "-"] : ["--quiet"])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw NoikosError(setup) }
        return try await withTaskCancellationHandler {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try Task.checkCancellation()
            guard process.terminationStatus == 0 else { throw NoikosError(failure) }
            return data
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
