import Darwin
import Foundation
import Observation
import PurismCore

struct LiveCharacterError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct LiveMotionEntry: Identifiable {
    let id: Int
    let bindingID: String
    let group: String
    let name: String
    fileprivate(set) var phase: CompanionPhase?
    fileprivate(set) var clip: MotionClip?
    fileprivate(set) var unavailableReason: String?
    fileprivate let fadeIn: Double?
    fileprivate let fadeOut: Double?
    fileprivate let path: String
    fileprivate let libraryID: UUID
}

struct LiveExpressionEntry: Identifiable {
    let id: Int
    let bindingID: String
    let name: String
    fileprivate(set) var phase: CompanionPhase?
    fileprivate(set) var clip: ExpressionClip?
    fileprivate(set) var unavailableReason: String?
    fileprivate let path: String
    fileprivate let libraryID: UUID
}

struct LiveAnimationChoices<Clip> {
    let revision = UUID()
    let ids: [String]
    let clips: [Clip]

    fileprivate init(_ entries: [(String, Clip)]) {
        ids = entries.map(\.0)
        clips = entries.map(\.1)
    }

    fileprivate static func updated(_ entries: [CompanionEvent: [(String, Clip)]],
                                    previous: [CompanionEvent: Self]) -> [CompanionEvent: Self] {
        entries.reduce(into: [:]) { result, entry in
            let (event, choices) = entry
            if let current = previous[event], current.ids == choices.map(\.0) {
                result[event] = current
            } else {
                result[event] = Self(choices)
            }
        }
    }
}

@MainActor
@Observable
final class LiveCharacter {
    private static let motionFileLimit = 4 * 1024 * 1024
    private static let expressionFileLimit = 1024 * 1024

    static var bundledURL: URL {
        let resources = Bundle.main.resourceURL?.appendingPathComponent("Live2D/Arch", isDirectory: true)
        if let resources, FileManager.default.fileExists(atPath: resources.path) {
            return resources
        }
        let source = URL(fileURLWithPath: #filePath)
        let project = (0..<4).reduce(source) { url, _ in url.deletingLastPathComponent() }
        return project.appendingPathComponent("Resources/Live2D/Arch", isDirectory: true)
    }

    private struct Manifest: Decodable {
        struct Files: Decodable {
            struct Clip: Decodable {
                let Name: String?
                let File: String
                let Sound: String?
                let FadeInTime: Double?
                let FadeOutTime: Double?

                func title(removing suffix: String) -> String {
                    let title = Name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let basename = title.isEmpty ? (File as NSString).lastPathComponent : title
                    if basename.lowercased().hasSuffix(suffix), basename.count > suffix.count {
                        return String(basename.dropLast(suffix.count))
                    }
                    return basename
                }
            }
            let Moc: String
            let Textures: [String]
            let Physics: String?
            let Pose: String?
            let DisplayInfo: String?
            let UserData: String?
            let Expressions: [Clip]?
            let Motions: [String: [Clip]]?
        }

        struct Group: Decodable {
            let Target: String
            let Name: String
            let Ids: [String]
        }

        let Version: Int
        let FileReferences: Files
        let Groups: [Group]?
    }

    let url: URL
    let name: String
    var aspect: Double { scene.aspect }
    let rig: LiveCharacterRig
    let scene: LiveCharacterScene
    let blinkIDs: [String]
    let lipSyncIDs: [String]
    let discreteIDs: [String]
    let motions: [CompanionPhase: [MotionClip]]
    let motionLibrary: [LiveMotionEntry]
    let happyExpression: ExpressionClip?
    let expressionLibrary: [LiveExpressionEntry]
    private let defaultIdleMotionIDs: [String]
    @ObservationIgnored private var motionChoices: [CompanionEvent: LiveAnimationChoices<MotionClip>]
    @ObservationIgnored private var expressionChoices: [CompanionEvent: LiveAnimationChoices<ExpressionClip>]
    @ObservationIgnored private var motionCache: [String: MotionClip] = [:]
    @ObservationIgnored private var expressionCache: [String: ExpressionClip] = [:]
    private(set) var animationRevision: UInt64 = 0

    var idleMotionIsAmbient: Bool { (motionChoices[.idle]?.ids ?? []) == defaultIdleMotionIDs }
    func motionChoices(for event: CompanionEvent) -> LiveAnimationChoices<MotionClip>? { motionChoices[event] }
    func expressionChoices(for event: CompanionEvent) -> LiveAnimationChoices<ExpressionClip>? { expressionChoices[event] }

    static let reactionExpressionDuration: TimeInterval = 3

    func reactionDuration(for event: CompanionEvent) -> TimeInterval {
        let motion = motionChoices[event]?.clips.map(\.duration).max() ?? 0
        let expression = expressionChoices[event] == nil ? 0 : Self.reactionExpressionDuration
        return max(motion, expression)
    }

    private let clipLibraryID: UUID
    private let physics: PuppetPhysics?
    var hasPhysics: Bool { physics?.hasOutputs == true }

    func makePhysics() -> PuppetPhysics? { hasPhysics ? physics?.copy() : nil }

    init(url: URL, displayName: String? = nil) throws {
        let manifestURL = try Self.manifest(at: url)
        let directory = manifestURL.deletingLastPathComponent()
        let manifest = try Self.decodeManifest(at: manifestURL)
        let files = manifest.FileReferences
        let moc = try Self.asset(files.Moc, in: directory)
        let textures = try files.Textures.map { try Self.asset($0, in: directory) }
        let rig = try LiveCharacterRig(data: Self.read(moc, limit: 128 * 1024 * 1024))
        let libraryID = UUID()

        for metadata in [files.Pose, files.DisplayInfo, files.UserData].compactMap({ $0 }) {
            _ = try Self.asset(metadata, in: directory)
        }
        var bindingOccurrences: [String: Int] = [:]
        func bindingID(_ key: String) -> String {
            let occurrence = bindingOccurrences[key, default: 0]
            bindingOccurrences[key] = occurrence + 1
            return "\(key):\(occurrence)"
        }
        var motionLibrary: [LiveMotionEntry] = []
        var motionAssets: [String: [(id: Int, url: URL)]] = [:]
        for (group, clips) in (files.Motions ?? [:]).sorted(by: { $0.key < $1.key }) {
            for clip in clips {
                let url = try Self.asset(clip.File, in: directory)
                if let sound = clip.Sound, !sound.isEmpty { _ = try Self.asset(sound, in: directory) }
                let id = motionLibrary.count
                let key = bindingID("motion:\(group.utf8.count):\(group):\(clip.File)")
                motionLibrary.append(LiveMotionEntry(id: id, bindingID: key, group: group, name: clip.title(removing: ".motion3.json"),
                                                     fadeIn: clip.FadeInTime, fadeOut: clip.FadeOutTime,
                                                     path: clip.File, libraryID: libraryID))
                motionAssets[group.lowercased(), default: []].append((id, url))
            }
        }
        var expressionLibrary: [LiveExpressionEntry] = []
        var smile: (id: Int, url: URL)?
        var sadExpressions: [(id: Int, url: URL)] = []
        for (id, clip) in (files.Expressions ?? []).enumerated() {
            let url = try Self.asset(clip.File, in: directory)
            let key = bindingID("expression:\(clip.File)")
            expressionLibrary.append(LiveExpressionEntry(id: id, bindingID: key, name: clip.title(removing: ".exp3.json"),
                                                         path: clip.File, libraryID: libraryID))
            if let name = clip.Name?.lowercased(), ["happy", "smile"].contains(name) {
                smile = (id, url)
            }
            let name = expressionLibrary[id].name.lowercased()
            if sadExpressions.count < 4, ["sad", "sadness", "unhappy", "cry", "crying", "frown"].contains(name) {
                sadExpressions.append((id, url))
            }
        }
        func loadDefaultExpression(id: Int, url: URL, phase: CompanionPhase) {
            do {
                let clip = try Self.readExpression(url)
                try Self.validateExpressionParameters(clip, defaults: rig.defaults)
                expressionLibrary[id].clip = clip
                expressionLibrary[id].phase = phase
            } catch {
                expressionLibrary[id].unavailableReason = error.localizedDescription
            }
        }
        if let smile { loadDefaultExpression(id: smile.id, url: smile.url, phase: .happy) }
        for (id, url) in sadExpressions { loadDefaultExpression(id: id, url: url, phase: .sad) }
        // A model can offer several variations per action. Decode only useful groups
        // once, with a shared budget for large, user-supplied motion libraries.
        var remaining = 12 * 1024 * 1024
        func clips(for phase: CompanionPhase, _ groups: String...) -> [MotionClip] {
            var result: [MotionClip] = []
            for group in groups {
                for (id, url) in motionAssets[group] ?? [] {
                    guard result.count < 4, remaining > 0 else { return result }
                    guard let data = try? Self.read(url, limit: min(remaining, Self.motionFileLimit)) else { continue }
                    remaining -= data.count
                    do {
                        let clip = try Self.decodeMotion(data, entry: motionLibrary[id])
                        try Self.validateMotionParameters(clip, defaults: rig.defaults)
                        result.append(clip)
                        motionLibrary[id].phase = phase
                        motionLibrary[id].clip = clip
                    } catch {
                        motionLibrary[id].unavailableReason = error.localizedDescription
                    }
                }
            }
            return result
        }
        let physicsURL = try files.Physics.map { try Self.asset($0, in: directory) }
        self.physics = physicsURL.flatMap { url in
            try? PuppetPhysics(data: Self.read(url, limit: 2 * 1024 * 1024), defaults: rig.defaults)
        }

        func parameters(for name: String, fallback: [String]) -> [String] {
            let ids = (manifest.Groups ?? []).first { $0.Target == "Parameter" && $0.Name == name }?.Ids
            let declared = Set(ids ?? [])
            let valid = rig.ids.filter { declared.contains($0) }
            return valid.isEmpty ? fallback.filter { rig.ranges[$0] != nil } : valid
        }
        self.url = manifestURL
        let stem = String(manifestURL.lastPathComponent.dropLast(".model3.json".count))
        let bundled = directory == Self.bundledURL.standardizedFileURL.resolvingSymlinksInPath()
        name = displayName ?? (bundled ? "Arch-chan" : stem)
        self.rig = rig
        blinkIDs = parameters(for: "EyeBlink", fallback: ["ParamEyeLOpen", "ParamEyeROpen"])
        lipSyncIDs = parameters(for: "LipSync", fallback: ["ParamMouthOpenY", "ParamMouthOpen"])
        discreteIDs = parameters(for: "Discrete", fallback: [])
        self.motions = [
            .idle: clips(for: .idle, "idle", "idle2", "standby"),
            .speaking: clips(for: .speaking, "speaking", "talking", "speak", "talk", "speech", "lipsync"),
            .happy: clips(for: .happy, "happy", "hello", "tapbody", "wave", "cheer", "nod", "taphead"),
            .thinking: clips(for: .thinking, "thinking", "think", "ponder"),
            .listening: clips(for: .listening, "listening", "listen", "headtilt", "tilt"),
            .attention: clips(for: .attention, "attention", "surprised", "surprise"),
            .dance: clips(for: .dance, "dance", "dance-sway", "celebrate", "celebration", "joy"),
            .sad: clips(for: .sad, "sad", "sadness", "cry", "crying", "unhappy", "frown")
        ]
        self.motionLibrary = motionLibrary
        self.happyExpression = smile.flatMap { expressionLibrary[$0.id].clip }
        self.expressionLibrary = expressionLibrary
        self.clipLibraryID = libraryID
        var motionGroups: [CompanionEvent: [(String, MotionClip)]] = [:]
        for entry in motionLibrary {
            guard let clip = entry.clip else { continue }
            let events = CompanionAnimation.motion(entry).defaultEvents
            for event in events { motionGroups[event, default: []].append((entry.bindingID, clip)) }
        }
        var expressionGroups: [CompanionEvent: [(String, ExpressionClip)]] = [:]
        for entry in expressionLibrary {
            guard let clip = entry.clip else { continue }
            for event in CompanionAnimation.expression(entry).defaultEvents {
                expressionGroups[event, default: []].append((entry.bindingID, clip))
            }
        }
        defaultIdleMotionIDs = motionGroups[.idle]?.map(\.0) ?? []
        motionChoices = motionGroups.mapValues(LiveAnimationChoices.init)
        expressionChoices = expressionGroups.mapValues(LiveAnimationChoices.init)
        scene = try LiveCharacterScene(rig: rig, textures: textures, painter: LiveCharacterPainter.shared.get(), blinkIDs: blinkIDs)
    }

    func configureAnimations(_ assignments: [String: Set<CompanionEvent>]) throws {
        var motionGroups: [CompanionEvent: [(String, MotionClip)]] = [:]
        var expressionGroups: [CompanionEvent: [(String, ExpressionClip)]] = [:]
        var nextMotions: [String: MotionClip] = [:]
        var nextExpressions: [String: ExpressionClip] = [:]
        for entry in motionLibrary {
            guard let events = assignments[entry.bindingID], !events.isEmpty else { continue }
            let clip = try loadMotion(entry)
            nextMotions[entry.bindingID] = clip
            for event in events { motionGroups[event, default: []].append((entry.bindingID, clip)) }
        }
        for entry in expressionLibrary {
            guard let events = assignments[entry.bindingID], !events.isEmpty else { continue }
            let clip = try loadExpression(entry)
            nextExpressions[entry.bindingID] = clip
            for event in events { expressionGroups[event, default: []].append((entry.bindingID, clip)) }
        }
        let nextMotionChoices = LiveAnimationChoices.updated(motionGroups, previous: motionChoices)
        let nextExpressionChoices = LiveAnimationChoices.updated(expressionGroups, previous: expressionChoices)
        let changed = nextMotionChoices.mapValues(\.revision) != motionChoices.mapValues(\.revision)
            || nextExpressionChoices.mapValues(\.revision) != expressionChoices.mapValues(\.revision)
        motionCache = nextMotions
        expressionCache = nextExpressions
        motionChoices = nextMotionChoices
        expressionChoices = nextExpressionChoices
        if changed { animationRevision &+= 1 }
    }

    func loadMotion(_ entry: LiveMotionEntry) throws -> MotionClip {
        guard entry.libraryID == clipLibraryID else {
            throw LiveCharacterError("Эта анимация относится к другой модели Live2D.")
        }
        if let clip = entry.clip ?? motionCache[entry.bindingID] { return clip }
        let file = try previewAsset(entry.path)
        let clip = try Self.decodeMotion(Self.read(file, limit: Self.motionFileLimit), entry: entry)
        try Self.validateMotionParameters(clip, defaults: rig.defaults)
        return clip
    }

    func loadExpression(_ entry: LiveExpressionEntry) throws -> ExpressionClip {
        guard entry.libraryID == clipLibraryID else {
            throw LiveCharacterError("Это выражение относится к другой модели Live2D.")
        }
        if let clip = entry.clip ?? expressionCache[entry.bindingID] { return clip }
        let clip = try Self.readExpression(previewAsset(entry.path))
        try Self.validateExpressionParameters(clip, defaults: rig.defaults)
        return clip
    }

    private func previewAsset(_ path: String) throws -> URL {
        let directory = url.deletingLastPathComponent()
        guard directory.resolvingSymlinksInPath().path == directory.path else {
            throw LiveCharacterError("Ссылка Live2D ведёт за пределы папки модели.")
        }
        return try Self.asset(path, in: directory)
    }

    private static func decodeMotion(_ data: Data, entry: LiveMotionEntry) throws -> MotionClip {
        guard let clip = try? MotionClip(data: data, fadeIn: entry.fadeIn, fadeOut: entry.fadeOut), clip.duration > 0.001 else {
            let filename = (entry.path as NSString).lastPathComponent
            throw LiveCharacterError("Не удалось прочитать анимацию Live2D «\(filename)».")
        }
        return clip
    }

    private static func validateMotionParameters(_ clip: MotionClip, defaults: [String: Float]) throws {
        guard clip.hasParameters(in: defaults) else {
            throw LiveCharacterError("В анимации нет кривых для параметров этой модели Live2D.")
        }
    }

    private static func readExpression(_ url: URL) throws -> ExpressionClip {
        let data = try read(url, limit: expressionFileLimit)
        guard let clip = try? ExpressionClip(data: data) else {
            throw LiveCharacterError("Не удалось прочитать выражение Live2D «\(url.lastPathComponent)».")
        }
        return clip
    }

    private static func validateExpressionParameters(_ clip: ExpressionClip, defaults: [String: Float]) throws {
        guard clip.hasParameters(in: defaults) else {
            throw LiveCharacterError("В выражении нет изменений для параметров этой модели Live2D.")
        }
    }

    nonisolated static func manifest(at selected: URL) throws -> URL {
        guard selected.isFileURL else {
            throw LiveCharacterError("Выберите локальный файл .model3.json или папку экспорта Live2D.")
        }
        let url = selected.standardizedFileURL.resolvingSymlinksInPath()
        let flags = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        if flags.isDirectory == true {
            let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.lowercased().hasSuffix(".model3.json") }
            guard files.count == 1, let file = files.first else {
                throw LiveCharacterError("Выберите конкретный файл .model3.json в папке экспорта.")
            }
            return try asset(file.lastPathComponent, in: url)
        }
        guard flags.isRegularFile == true, url.lastPathComponent.lowercased().hasSuffix(".model3.json") else {
            throw LiveCharacterError("Выберите файл .model3.json из экспорта Cubism.")
        }
        return url
    }

    nonisolated static func asset(_ path: String, in directory: URL) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !path.contains(":"), !path.contains("\\"), !path.contains("\0") else {
            throw LiveCharacterError("В описании Live2D указан недопустимый путь к файлу.")
        }
        let base = directory.standardizedFileURL.resolvingSymlinksInPath()
        let url = base.appendingPathComponent(path).resolvingSymlinksInPath()
        guard url.pathComponents.count > base.pathComponents.count,
              url.pathComponents.starts(with: base.pathComponents) else {
            throw LiveCharacterError("Ссылка Live2D ведёт за пределы папки модели.")
        }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw LiveCharacterError("В папке модели нет файла \(path).")
        }
        return url
    }

    nonisolated static func validatePack(_ model: URL) throws {
        let url = try manifest(at: model)
        let files = try decodeManifest(at: url).FileReferences
        let clips = (files.Expressions ?? []) + (files.Motions ?? [:]).values.flatMap { $0 }
        let metadata = [files.Physics, files.Pose, files.DisplayInfo, files.UserData].compactMap { $0 }
        let sounds = clips.compactMap(\.Sound).filter { !$0.isEmpty }
        for path in [files.Moc] + files.Textures + metadata + clips.map(\.File) + sounds {
            _ = try asset(path, in: url.deletingLastPathComponent())
        }
    }

    private nonisolated static func decodeManifest(at url: URL) throws -> Manifest {
        let data = try read(url, limit: 2 * 1024 * 1024)
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data), manifest.Version == 3 else {
            throw LiveCharacterError("Ожидается описание модели Live2D версии 3.")
        }
        guard (1...16).contains(manifest.FileReferences.Textures.count) else {
            throw LiveCharacterError("В модели Live2D должно быть от 1 до 16 текстур.")
        }
        return manifest
    }

    private nonisolated static func read(_ url: URL, limit: Int) throws -> Data {
        guard let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes > 0, bytes <= limit else {
            throw LiveCharacterError("Недопустимый размер файла \(url.lastPathComponent).")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw LiveCharacterError("Не удалось прочитать файл \(url.lastPathComponent).")
        }
        return data
    }
}

// Purism borrows both aligned blocks until the model is released.
private final class LiveCharacterBlock {
    let address: UnsafeMutableRawPointer

    init(bytes: Int, alignment: Int) {
        address = .allocate(byteCount: bytes, alignment: alignment)
    }

    deinit { address.deallocate() }
}

@MainActor
final class LiveCharacterRig {
    private let mocBlock: LiveCharacterBlock
    private let modelBlock: LiveCharacterBlock
    let model: OpaquePointer
    let ids: [String]
    let defaults: [String: Float]
    let ranges: [String: ClosedRange<Float>]

    init(data: Data) throws {
        guard (64...128 * 1024 * 1024).contains(data.count), data.starts(with: "MOC3".utf8) else {
            throw LiveCharacterError("Неверный формат файла MOC3.")
        }
        let size = UInt32(data.count)
        let mocMemory = LiveCharacterBlock(bytes: data.count, alignment: Int(csmAlignofMoc))
        data.copyBytes(to: mocMemory.address.assumingMemoryBound(to: UInt8.self), count: data.count)
        guard csmHasMocConsistency(mocMemory.address, size) != 0,
              let moc = csmReviveMocInPlace(mocMemory.address, size) else {
            throw LiveCharacterError("Не удалось прочитать MOC3. Проверьте версию и целостность файла.")
        }
        let bytes = csmGetSizeofModel(moc)
        guard bytes > 0, bytes <= 256 * 1024 * 1024 else {
            throw LiveCharacterError("Недопустимый размер модели Live2D.")
        }
        let memory = LiveCharacterBlock(bytes: Int(bytes), alignment: Int(csmAlignofModel))
        guard let handle = csmInitializeModelInPlace(moc, memory.address, bytes),
              (1...4096).contains(csmGetDrawableCount(handle)) else {
            throw LiveCharacterError("Недопустимое количество слоёв Live2D.")
        }
        guard csmGetOffscreenCount(handle) == 0 else {
            throw LiveCharacterError("Эта модель использует Offscreen в Cubism. Выберите экспорт с обычными слоями.")
        }
        let count = Int(csmGetParameterCount(handle))
        guard (0...4096).contains(count) else {
            throw LiveCharacterError("Недопустимое количество параметров Live2D.")
        }
        var names: [String] = []
        var defaults: [String: Float] = [:]
        var ranges: [String: ClosedRange<Float>] = [:]
        for index in 0..<count {
            let low = csmGetParameterMinimumValues(handle)[index]
            let high = csmGetParameterMaximumValues(handle)[index]
            let value = csmGetParameterDefaultValues(handle)[index]
            guard let raw = csmGetParameterIds(handle)[index],
                  strnlen(raw, 64) < 64, // Purism stores MOC3 IDs in fixed 64-byte fields.
                  let name = String(validatingUTF8: raw),
                  !name.isEmpty, defaults[name] == nil,
                  low.isFinite, high.isFinite, value.isFinite,
                  low <= value, value <= high else {
                throw LiveCharacterError("В модели Live2D обнаружен недопустимый параметр.")
            }
            names.append(name)
            defaults[name] = value
            ranges[name] = low...high
        }
        mocBlock = mocMemory
        modelBlock = memory
        model = handle
        ids = names
        self.defaults = defaults
        self.ranges = ranges
        update(defaults)
    }

    func update(_ parameters: [String: Float]) {
        let values = csmGetParameterValues(model)
        for (index, id) in ids.enumerated() {
            guard let range = ranges[id], let baseline = defaults[id] else { continue }
            let value = parameters[id] ?? baseline
            values?[index] = value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : baseline
        }
        csmResetDrawableDynamicFlags(model)
        csmUpdateModel(model)
    }
}
