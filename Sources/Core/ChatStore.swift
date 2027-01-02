import Foundation

struct SpokenScreenComments: Codable {
    var selection: String
    var remarks: [ScreenRemark]

    init(selection: String, remarks: [ScreenRemark] = []) {
        self.selection = selection
        self.remarks = remarks
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        selection = try values.decode(String.self, forKey: .selection)
        if let saved = try values.decodeIfPresent([ScreenRemark].self, forKey: .remarks) {
            remarks = saved
        } else {
            enum Legacy: CodingKey { case lines }
            let old = try decoder.container(keyedBy: Legacy.self)
            remarks = try old.decode([String].self, forKey: .lines).map { ScreenRemark($0) }
        }
    }

    func forQuestion(selection: String, limit: Int) -> [ScreenRemark] {
        var result = remarks
        let start = selection != self.selection ? result.count : limit == 0 ? 0 : max(0, result.count - limit)
        for i in 0..<start { result[i].included = false }
        return result
    }
}

struct ChatSnapshot {
    var items: [ChatItem]
    var contextStart: Int
    var currentScope: String
    var memory: ContextMemory
    var usage: Int
    var generating: Bool
    var usageIsEstimate: Bool?
    var recoveryNotice: String?
    var configuration: ChatConfiguration?
    var pendingComments: SpokenScreenComments?

    private static func editRemark(_ original: ChatItem, to text: String?, in remarks: inout [ScreenRemark]) throws {
        guard let i = remarks.firstIndex(where: { $0.id == original.id }),
              remarks[i].text == original.text, remarks[i].editedAt == original.editedAt else {
            throw NoikosError("Комментарий уже изменён или удалён. Откройте его заново.")
        }
        if let text {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NoikosError("Введите текст сообщения.")
            }
            remarks[i].text = text
            remarks[i].editedAt = Date()
        } else {
            remarks.remove(at: i)
        }
    }

    mutating func changeMessage(_ original: ChatItem, to text: String?) throws -> Range<Int> {
        if !generating, original.screenComment == true {
            if var pending = pendingComments, pending.remarks.contains(where: { $0.id == original.id }) {
                try Self.editRemark(original, to: text, in: &pending.remarks)
                pendingComments = pending.remarks.isEmpty ? nil : pending
                return items.count..<items.count
            }
            if let row = items.firstIndex(where: { $0.screenRemarks?.contains(where: { $0.id == original.id }) == true }),
               var remarks = items[row].screenRemarks {
                try Self.editRemark(original, to: text, in: &remarks)
                items[row].screenRemarks = remarks.isEmpty ? nil : remarks
                return finishChange(start: row)
            }
            // Pre-1.2.54 comments were standalone assistant rows.
        }
        guard !generating, let row = items.firstIndex(where: { $0.id == original.id }),
              items[row].removed != true, items[row].editedAt == original.editedAt,
              items[row].text == original.text else {
            throw NoikosError("Сообщение уже изменено или удалено. Откройте его заново.")
        }
        let start = row - row % 2
        let answer = start + 1
        guard items.indices.contains(answer) else { throw NoikosError("История чата неполная.") }
        if let text {
            guard items[row].canEdit, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NoikosError("Введите текст сообщения.")
            }
            items[row].text = text
            items[row].editedAt = Date()
            if items[row].user {
                items[row].context = text
                items[row].automaticPhotoRequest = nil
            } else {
                items[row].problem = nil
                items[row].interruption = nil
                items[row].toolResponseFailed = false
                items[row].decode = nil
            }
        } else {
            items[row] = ChatItem(user: items[row].user, removed: true, screenRemarks: items[row].screenRemarks)
        }

        // Keep displayed sources, cards and activity on the surviving reply.
        // Its old tool arguments and model traces no longer describe this exchange.
        items[answer].context = ""
        items[answer].toolTurns = []
        items[answer].recentCard = nil
        items[answer].generationByStep = nil
        items[answer].guidanceByStep = nil
        items[answer].toolNamesByStep = nil
        items[answer].modelSHA256 = nil
        return finishChange(start: start)
    }

    private mutating func finishChange(start: Int) -> Range<Int> {
        let answer = start + 1
        if items[start].removed == true && items[answer].removed == true && items[start].screenRemarks == nil {
            items.removeSubrange(start...answer)
            if start < contextStart { contextStart -= 2 }
        }
        // A recap can contain verbatim text. Rebuild only from the active
        // provider's scope, never from earlier conversations with another provider.
        if start < memory.start { memory = ContextMemory(start: contextStart) }
        if items.isEmpty {
            currentScope = ""
            configuration = nil
        }
        usage = 0
        return start..<(answer + 1)
    }

    mutating func markInterrupted() {
        guard generating, let index = items.indices.last, !items[index].user else { return }
        items[index].status = nil
        items[index].isReasoning = false
        items[index].markInterrupted(.closed)
        items[index].recoverInterruptedActivities()
        generating = false
    }
}

final class ChatStore: @unchecked Sendable {
    private struct Row: Codable {
        var item: ChatItem
        var photos: [UUID]
    }

    private struct Manifest: Codable {
        var version = 1
        var rows: [UUID]
        var messageIDs: [UUID]?
        var contextStart: Int
        var currentScope: String
        var memory: ContextMemory
        var usage: Int
        var generating: Bool
        var usageIsEstimate: Bool?
        var configuration: ChatConfiguration?
        var pendingComments: SpokenScreenComments?

        var valid: Bool {
            (!rows.isEmpty || (!generating && pendingComments?.remarks.isEmpty == false)) &&
                rows.count.isMultiple(of: 2) && Set(rows).count == rows.count &&
                (messageIDs.map { $0.count == rows.count && Set($0).count == rows.count } ?? true) &&
                (0...rows.count).contains(contextStart) && contextStart.isMultiple(of: 2) &&
                (contextStart...rows.count).contains(memory.start) && memory.start.isMultiple(of: 2)
        }
    }

    private let directory: URL
    private let queue = DispatchQueue(label: "Noikos.chat-history", qos: .utility)
    // Access only on queue.
    private var manifest: Manifest?
    private var firstUncommittedRow: Int?
    private var pendingMirror: Data?

    struct MirrorFailure: LocalizedError {
        var errorDescription: String? { "Чат сохранён, но не удалось обновить резервную копию." }
    }

    private func updateMirror(_ data: Data) -> Bool {
        let saved = (try? data.write(to: backupURL, options: .atomic)) != nil
        pendingMirror = saved ? nil : data
        return saved
    }
    private var loadFailed = false
    // Keep references to unreadable rows while their neighbours are edited. The
    // original files may become readable again and must not be overwritten.
    private var damagedRows: [UUID: UUID] = [:]
    private var recoveredRowID: UUID?

    init(directory: URL = DesktopPaths.root.appending(path: "ChatHistory", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    func load() throws -> ChatSnapshot? {
        try queue.sync { try loadOnQueue() }
    }

    static let previewCount = 24

    func loadInBackground(showRecent: @escaping @MainActor @Sendable ([ChatItem]) -> Void) async throws -> ChatSnapshot? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let result = Result {
                    try self.loadOnQueue { recent in
                        DispatchQueue.main.async { showRecent(recent) }
                    }
                }
                continuation.resume(with: result)
            }
        }
    }

    private func loadOnQueue(showRecent: (([ChatItem]) -> Void)? = nil) throws -> ChatSnapshot? {
        do {
            loadFailed = false
            return try restore(showRecent: showRecent)
        } catch {
            loadFailed = true
            throw error
        }
    }

    // Only absence is recoverable here. An I/O error must never cause a
    // temporarily unreadable file to be replaced or classified as an orphan.
    private func read(_ url: URL, options: Data.ReadingOptions = .mappedIfSafe) throws -> Data? {
        do { return try Data(contentsOf: url, options: options) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func decodeIndex(_ data: Data?) throws -> Manifest? {
        guard let data else { return nil }
        struct Header: Decodable { let version: Int }
        let decoder = PropertyListDecoder()
        if let header = try? decoder.decode(Header.self, from: data), header.version != 1 {
            throw NoikosError("История чата сохранена в неподдерживаемом формате.")
        }
        guard let index = try? decoder.decode(Manifest.self, from: data), index.valid else { return nil }
        return index
    }

    // When only the order survived, display the transcript without sending
    // anything from an unknown provider scope into a new request.
    private func isolatedIndex(_ data: Data?) -> Manifest? {
        struct Order: Decodable {
            let version: Int
            let rows: [UUID]
            let messageIDs: [UUID]?
            let generating: Bool?
        }
        guard let data, let order = try? PropertyListDecoder().decode(Order.self, from: data),
              order.version == 1 else { return nil }
        let end = order.rows.count
        let index = Manifest(rows: order.rows, messageIDs: order.messageIDs, contextStart: end, currentScope: "",
                             memory: ContextMemory(start: end), usage: 0, generating: order.generating ?? true)
        return index.valid ? index : nil
    }

    private func restore(showRecent: (([ChatItem]) -> Void)?) throws -> ChatSnapshot? {
        let primary = try read(indexURL)
        let latest = try decodeIndex(primary)
        let backup = latest == nil ? try read(backupURL) : try? read(backupURL)
        let validated = try latest ?? decodeIndex(backup)
        guard let index = validated ?? isolatedIndex(primary) ?? isolatedIndex(backup) else {
            if primary == nil, backup == nil {
                do {
                    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    if files.allSatisfy({ $0 == "Title.plist" }) { return nil }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
            }
            throw NoikosError("Не удалось прочитать индекс переписки.")
        }

        let decoder = PropertyListDecoder()
        var seen = Set<UUID>()
        var photos = Set<UUID>()
        var missingPhoto = false
        var damaged: [UUID: UUID] = [:]
        var recoveredAnswer = false
        // Only a different checkpoint of this exact in-flight turn can supply
        // text. Never replay older tool calls, approvals, or hidden reasoning.
        func checkpoint(_ position: Int, expected: UUID?) -> ChatItem? {
            guard let latest, latest.generating, position == latest.rows.count - 1,
                  let expected, let prior = try? decodeIndex(backup), prior.generating,
                  prior.messageIDs == latest.messageIDs, prior.currentScope == latest.currentScope,
                  prior.contextStart == latest.contextStart,
                  prior.rows.dropLast() == latest.rows.dropLast(), prior.rows[position] != latest.rows[position],
                  let data = try? read(rowURL(prior.rows[position])),
                  let row = try? decoder.decode(Row.self, from: data),
                  row.item.id == expected, !row.item.user, row.item.unavailable != true,
                  row.item.removed != true, !row.item.isLegacyScreenEvent,
                  !row.item.text.isEmpty, seen.insert(expected).inserted else { return nil }
            recoveredAnswer = true
            return ChatItem(id: expected, user: false, text: row.item.text, unavailable: true,
                            createdAt: row.item.createdAt)
        }
        func readItem(at position: Int) throws -> ChatItem {
            let id = index.rows[position]
            let user = position.isMultiple(of: 2)
            let expected = index.messageIDs?[position]
            guard let data = try read(rowURL(id)), var row = try? decoder.decode(Row.self, from: data),
                  row.item.user == user, expected == nil || row.item.id == expected,
                  seen.insert(row.item.id).inserted else {
                if let answer = checkpoint(position, expected: expected) { return answer }
                // Leaving the slot in place prevents pairing unrelated questions and replies.
                let message = expected ?? UUID()
                damaged[message] = id
                return ChatItem(id: message, user: user, unavailable: true)
            }
            row.item.restoreScreenRemarks()
            let ids = Set(row.photos)
            photos.formUnion(ids)
            for i in row.item.attachments.indices {
                let photo = row.item.attachments[i].id
                guard ids.contains(photo) else { continue }
                row.item.attachments[i].jpeg = try? read(photoURL(photo), options: .alwaysMapped)
                if row.item.attachments[i].jpeg == nil {
                    row.item.attachments[i].photoUnavailable = true
                    missingPhoto = true
                }
            }
            return row.item
        }
        // Decode the visible tail once. Only the complete snapshot has usable
        // provider boundaries, compaction offsets and attachment ownership.
        let count = index.rows.count
        let split = showRecent != nil && count > Self.previewCount ? count - Self.previewCount : count
        let recent = try (split..<count).map(readItem)
        if !recent.isEmpty { showRecent?(recent) }
        var items = [ChatItem]()
        items.reserveCapacity(count)
        for position in 0..<split { items.append(try readItem(at: position)) }
        items.append(contentsOf: recent)
        guard damaged.count < items.count || index.pendingComments?.remarks.isEmpty == false else {
            throw NoikosError("Не удалось прочитать сообщения чата.")
        }
        manifest = index
        damagedRows = damaged
        recoveredRowID = recoveredAnswer ? index.rows.last : nil
        var result = ChatSnapshot(items: items, contextStart: index.contextStart, currentScope: index.currentScope,
                                  memory: index.memory, usage: index.usage, generating: index.generating,
                                  usageIsEstimate: index.usageIsEstimate, configuration: index.configuration,
                                  pendingComments: index.pendingComments)
        var notices: [String] = []
        if recoveredAnswer || items.contains(where: { !$0.user && $0.unavailable == true && !$0.text.isEmpty }) {
            notices.append("Начало прерванного ответа восстановлено из копии. Проверьте последние действия перед повтором.")
        }
        if validated == nil {
            notices.append("Сообщения восстановлены. Модель начнёт с нового контекста.")
        } else if latest == nil {
            notices.append("Чат восстановлен из резервной копии. Проверьте последние действия перед повтором.")
        }
        if !damaged.isEmpty { notices.append("Часть сообщений недоступна.") }
        if !damaged.isEmpty || recoveredAnswer {
            result.memory = ContextMemory(start: index.contextStart)
            result.usage = 0
        }
        if missingPhoto { notices.append("Некоторые фотографии недоступны.") }
        result.markInterrupted()
        if index.generating, let last = items.indices.last {
            firstUncommittedRow = min(last, firstUncommittedRow ?? last)
        }
        if latest == nil {
            do {
                // Restore only the index. Keep even damaged row files intact.
                let data = try encodeIndex(index)
                try data.write(to: indexURL, options: .atomic)
                if backup != data { try data.write(to: backupURL, options: .atomic) }
            } catch { notices.append("Не удалось сохранить восстановленный индекс.") }
        } else if !recoveredAnswer, let primary, backup != primary {
            do { try primary.write(to: backupURL, options: .atomic) }
            catch { notices.append("Не удалось сохранить резервный индекс.") }
        }
        if notices.isEmpty {
            pruneOrphans(rows: Set(index.rows), photos: photos)
        } else {
            result.recoveryNotice = notices.joined(separator: " ")
        }
        return result
    }

    private func encodeIndex(_ index: Manifest) throws -> Data {
        guard index.valid else { throw NoikosError("Нарушена структура истории чата.") }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(index)
    }

    func save(_ snapshot: ChatSnapshot, changedFrom row: Int,
              completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async { completion(Result { try self.commit(snapshot, changedFrom: row) }) }
    }

    // A committed edit must stay visible even when only the mirror failed.
    func saveChange(_ snapshot: ChatSnapshot, pair: Range<Int>, previousCount: Int,
                    removedAttachments: Set<UUID>) async throws -> Bool {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
            if snapshot.items.isEmpty && snapshot.pendingComments == nil {
                clear { continuation.resume(with: $0.map { true }) }
                return
            }
            queue.async {
                continuation.resume(with: Result {
                    guard !self.loadFailed else { throw NoikosError("Историю чата не удалось открыть.") }
                    // Keep the old manifest readable until the replacement pair is on disk.
                    // A failed checkpoint must be included in this write as well.
                    let clean = self.firstUncommittedRow == nil && self.manifest?.rows.count == previousCount
                    let tail = clean ? previousCount - pair.upperBound : 0
                    let first = min(pair.lowerBound, self.firstUncommittedRow ?? pair.lowerBound,
                                    self.manifest?.rows.count ?? 0)
                    let mirrored = try self.write(snapshot, from: first, keepingLast: tail, editing: true)
                    self.firstUncommittedRow = nil
                    // Only remove files belonging to the deleted message. A
                    // different unreadable row may still own other attachments.
                    if !removedAttachments.isEmpty {
                        let retained = snapshot.items.flatMap(\.attachments).map(\.id)
                        for id in removedAttachments.subtracting(retained) {
                            let url = self.photoURL(id)
                            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                                try? FileManager.default.removeItem(at: url)
                            }
                        }
                    }
                    return mirrored
                })
            }
        }
    }

    private func commit(_ snapshot: ChatSnapshot, changedFrom row: Int) throws {
        guard !loadFailed else { throw NoikosError("Историю чата не удалось открыть.") }
        guard (0...snapshot.items.count).contains(row) else { throw NoikosError("Нарушена последовательность сообщений.") }
        let first = min(row, firstUncommittedRow ?? row, manifest?.rows.count ?? 0)
        firstUncommittedRow = first
        let mirrored = try write(snapshot, from: first)
        firstUncommittedRow = nil
        if !mirrored { throw MirrorFailure() }
    }

    // Drain queued writes before a move or deletion. A recovered interrupted answer
    // and a failed checkpoint both leave a dirty row even when generation has stopped.
    func finishWrites(recovering snapshot: ChatSnapshot?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    guard let snapshot else { return }
                    // A failed primary still blocks navigation. Once committed, retry
                    // only the mirror, without rewriting rows or trapping the user.
                    if let row = self.firstUncommittedRow {
                        do { try self.commit(snapshot, changedFrom: row) }
                        catch is MirrorFailure { return }
                    } else if let data = self.pendingMirror {
                        _ = self.updateMirror(data)
                    }
                })
            }
        }
    }

    func clear(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            let result = Result {
                do {
                    try FileManager.default.removeItem(at: self.directory)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Clearing a new chat needs no disk write.
                }
                self.manifest = nil
                self.pendingMirror = nil
                self.damagedRows.removeAll()
                self.recoveredRowID = nil
                self.firstUncommittedRow = nil
                self.loadFailed = false
            }
            completion(result)
        }
    }

    private var indexURL: URL { directory.appending(path: "Index.plist") }
    private var backupURL: URL { directory.appending(path: "Index.backup.plist") }

    private func rowURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".plist")
    }

    private func photoURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".jpeg")
    }

    // The active session drains pending writes and pauses editing before the
    // maintenance pass. Inactive histories have no writer.
    func detachPhotos(_ expired: Set<UUID>) throws {
        guard let index = try decodeIndex(read(indexURL)) else {
            throw NoikosError("Не удалось прочитать индекс переписки.")
        }
        let decoder = PropertyListDecoder()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var changes = [(url: URL, original: Data, updated: Data)]()
        for (position, id) in index.rows.enumerated() {
            let url = rowURL(id)
            let data = try Data(contentsOf: url)
            var row = try decoder.decode(Row.self, from: data)
            guard row.item.user == position.isMultiple(of: 2),
                  index.messageIDs == nil || index.messageIDs?[position] == row.item.id else {
                throw NoikosError("Повреждена запись истории чата.")
            }
            let removing = expired.intersection(row.photos)
            guard !removing.isEmpty else { continue }
            row.photos.removeAll { removing.contains($0) }
            changes.append((url, data, try encoder.encode(row)))
        }
        // Validate the entire transcript before modifying any row. If a
        // write fails, the caller leaves every original JPEG on disk.
        for (offset, change) in changes.enumerated() {
            do { try change.updated.write(to: change.url, options: .atomic) }
            catch {
                // Avoid turning a JPEG into an orphan on the next open if a
                // later row was locked. A retry also handles partial rollback.
                for prior in changes.prefix(offset) {
                    try? prior.original.write(to: prior.url, options: .atomic)
                }
                throw error
            }
        }
    }

    private func pruneOrphans(rows: Set<UUID>, photos: Set<UUID>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        for file in files {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            if (file.pathExtension == "plist" && !rows.contains(id)) || (file.pathExtension == "jpeg" && !photos.contains(id)) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func write(_ snapshot: ChatSnapshot, from changedRow: Int, keepingLast tail: Int = 0,
                       editing: Bool = false) throws -> Bool {
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var privateDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(values)

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let options: Data.WritingOptions = [.atomic]
        // Preserve the damaged revision before replacing it with an older
        // text-only checkpoint. Normal orphan pruning never scans Recovery.
        if let id = recoveredRowID, let original = try read(rowURL(id)) {
            let folder = directory.appending(path: "Recovery", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try original.write(to: folder.appending(path: id.uuidString + ".plist"), options: .atomic)
        }
        let oldRows = manifest?.rows ?? []
        var rows = Array(oldRows.prefix(changedRow))
        var staged: [UUID] = []
        var retiredMirror: URL?
        let data: Data
        do {
            for var item in snapshot.items.dropLast(tail).dropFirst(changedRow) {
                if item.unavailable == true, let id = damagedRows[item.id] {
                    rows.append(id)
                    continue
                }
                var photos: [UUID] = []
                for attachmentIndex in item.attachments.indices {
                    let id = item.attachments[attachmentIndex].id
                    if item.attachments[attachmentIndex].photoUnavailable == true {
                        photos.append(id)
                        item.attachments[attachmentIndex].photoUnavailable = nil
                        continue
                    }
                    guard let jpeg = item.attachments[attachmentIndex].jpeg else { continue }
                    let url = photoURL(id)
                    if !FileManager.default.fileExists(atPath: url.path) {
                        try jpeg.write(to: url, options: options)
                    }
                    photos.append(id)
                    item.attachments[attachmentIndex].jpeg = nil
                }
                let id = UUID()
                staged.append(id)
                try encoder.encode(Row(item: item, photos: photos)).write(to: rowURL(id), options: options)
                rows.append(id)
            }
            rows.append(contentsOf: oldRows.suffix(tail))
            let index = Manifest(rows: rows, messageIDs: snapshot.items.map(\.id),
                                 contextStart: snapshot.contextStart, currentScope: snapshot.currentScope,
                                 memory: snapshot.memory, usage: snapshot.usage, generating: snapshot.generating,
                                 usageIsEstimate: snapshot.usageIsEstimate, configuration: snapshot.configuration,
                                  pendingComments: snapshot.pendingComments)
            data = try encodeIndex(index)
            if editing, try read(backupURL) != nil {
                // Never fall back to a revision that still contains edited/deleted
                // messages. Only retire the mirror while a usable primary exists.
                guard try decodeIndex(read(indexURL)) != nil else {
                    throw NoikosError("Не удалось проверить сохранённую историю чата.")
                }
                let rollback = directory.appending(path: ".Index.backup-\(UUID()).plist")
                try FileManager.default.moveItem(at: backupURL, to: rollback)
                retiredMirror = rollback
            }
            try data.write(to: indexURL, options: options)
            manifest = index
            recoveredRowID = nil
        } catch {
            // The edit never committed. Put the previous mirror back, including
            // any interrupted checkpoint that is only reachable through it.
            if let retiredMirror { try? FileManager.default.moveItem(at: retiredMirror, to: backupURL) }
            for id in staged { try? FileManager.default.removeItem(at: rowURL(id)) }
            throw error
        }
        if let retiredMirror { try? FileManager.default.removeItem(at: retiredMirror) }
        // A regular checkpoint can still have an older readable mirror. Keep its
        // rows until both copies point to the same committed revision.
        let mirrored = updateMirror(data)
        guard mirrored || editing else { return false }
        let retained = Set(rows)
        for id in oldRows.dropLast(tail).dropFirst(changedRow) where !retained.contains(id) {
            try? FileManager.default.removeItem(at: rowURL(id))
        }
        if !damagedRows.isEmpty { damagedRows = damagedRows.filter { retained.contains($0.value) } }
        return mirrored
    }
}
