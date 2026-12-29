import Foundation

struct RecommendedModels: Decodable, Sendable {
    static let current = DefaultResources.load(Self.self, "Models")

    private enum CodingKeys: String, CodingKey { case models, origins, descriptions, searchHints, sections }

    private struct Entry: Decodable {
        enum CodingKeys: String, CodingKey { case featured, displaySuffix, thinking }

        let model: ModelFile
        let featured: Bool
        let thinking: Bool
        let displaySuffix: String?

        init(from decoder: Decoder) throws {
            model = try ModelFile(from: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            featured = try values.decodeIfPresent(Bool.self, forKey: .featured) ?? true
            thinking = try values.decodeIfPresent(Bool.self, forKey: .thinking) ?? false
            displaySuffix = try values.decodeIfPresent(String.self, forKey: .displaySuffix)
        }
    }

    private struct Descriptions: Decodable, Sendable {
        let text: String
        let vision: String
        let byVisionFamily: [String: String]
    }

    let models: [ModelFile]
    let featured: [ModelFile]
    struct Section: Decodable, Identifiable, Sendable {
        let title: String
        let minimumBytes: Int64
        var id: Int64 { minimumBytes }
        fileprivate(set) var models = [ModelFile]()
        private enum CodingKeys: String, CodingKey { case title, minimumBytes }
    }
    let sections: [Section]

    private struct SearchHint: Decodable, Sendable {
        let family: ModelFamily
        let matches: [String]
        let projectorSuffixes: [String]?
        let projectorRepositoryMatch: String?

        var valid: Bool {
            guard !matches.isEmpty, matches.allSatisfy(RecommendedModels.hasText) else { return false }
            guard let projectorSuffixes else { return projectorRepositoryMatch == nil }
            return !projectorSuffixes.isEmpty && projectorSuffixes.allSatisfy { $0.hasSuffix(".gguf") } &&
                (projectorRepositoryMatch.map(RecommendedModels.hasText) ?? true)
        }
    }
    private let searchHints: [SearchHint]
    private let thinkingIDs: Set<String>
    private let origins: [String: ModelOrigin]
    private let descriptions: Descriptions
    private let displaySuffixes: [String: String]

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try values.decode([Entry].self, forKey: .models)
        models = entries.map(\.model)
        featured = entries.filter(\.featured).map(\.model)
        thinkingIDs = Set(entries.filter(\.thinking).map(\.model.id))
        searchHints = try values.decode([SearchHint].self, forKey: .searchHints)
        guard searchHints.allSatisfy(\.valid), Set(searchHints.map(\.family)).count == searchHints.count else {
            throw DecodingError.dataCorruptedError(forKey: .searchHints, in: values,
                                                   debugDescription: "Invalid filename hint in Models.json.")
        }
        guard !models.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .models, in: values,
                                                   debugDescription: "The model catalog is empty.")
        }

        var ids = Set<String>()
        var sizes: [String: Int64] = [:]
        var suffixes: [String: String] = [:]
        for entry in entries {
            let model = entry.model
            guard Self.hasText(model.title), model.installedDirectory == nil, !model.isDiscovered,
                  ModelDownloadStaging.valid(model), ids.insert(model.id).inserted else {
                throw DecodingError.dataCorruptedError(forKey: .models, in: values,
                                                       debugDescription: "Invalid or duplicate GGUF: \(model.repo)/\(model.file)")
            }
            for asset in model.assets {
                guard sizes[asset.sha256, default: asset.size] == asset.size else {
                    throw DecodingError.dataCorruptedError(forKey: .models, in: values,
                                                           debugDescription: "Conflicting sizes for GGUF digest \(asset.sha256).")
                }
                sizes[asset.sha256] = asset.size
            }
            if let suffix = entry.displaySuffix {
                guard Self.hasText(suffix), suffixes[model.file, default: suffix] == suffix else {
                    throw DecodingError.dataCorruptedError(forKey: .models, in: values,
                                                           debugDescription: "Invalid display suffix for \(model.file).")
                }
                suffixes[model.file] = suffix
            }
        }
        displaySuffixes = suffixes

        var groups = try values.decode([Section].self, forKey: .sections)
        let bounds = groups.map(\.minimumBytes)
        guard bounds.first == 0, bounds == Set(bounds).sorted(), groups.allSatisfy({ Self.hasText($0.title) }) else {
            throw DecodingError.dataCorruptedError(forKey: .sections, in: values,
                                                   debugDescription: "Sections must start at zero and increase by size.")
        }
        var index = 0
        for model in models.sorted(by: { $0.downloadSize < $1.downloadSize }) {
            while index + 1 < bounds.count, model.downloadSize >= bounds[index + 1] { index += 1 }
            groups[index].models.append(model)
        }
        sections = groups.filter { !$0.models.isEmpty }

        origins = try values.decode([String: ModelOrigin].self, forKey: .origins)
        guard Set(origins.keys) == Set(models.map(\.repo)),
              origins.values.allSatisfy({
                  Self.hasText($0.author) && Self.hasText($0.license) &&
                      Self.isHTTPS($0.original) && Self.isHTTPS($0.terms)
              }) else {
            throw DecodingError.dataCorruptedError(forKey: .origins, in: values,
                                                   debugDescription: "Every catalogued repository needs valid attribution and license links.")
        }

        descriptions = try values.decode(Descriptions.self, forKey: .descriptions)
        guard Self.hasText(descriptions.text), Self.hasText(descriptions.vision),
              descriptions.byVisionFamily.allSatisfy({ ModelFamily(rawValue: $0.key) != nil && Self.hasText($0.value) }) else {
            throw DecodingError.dataCorruptedError(forKey: .descriptions, in: values,
                                                   debugDescription: "Invalid model descriptions.")
        }
    }

    // Before download only. An inspected file always takes precedence over its name.
    func suggestsThinking(for model: ModelFile) -> Bool { thinkingIDs.contains(model.id) }

    func suggestedFamily(for name: String) -> ModelFamily {
        let compact = name.lowercased().filter { $0.isLetter || $0.isNumber }
        return searchHints.first { hint in hint.matches.contains(where: compact.contains) }?.family ?? .auto
    }

    func projectorSuffixes(repository: String, family: ModelFamily) -> [String] {
        guard let hint = searchHints.first(where: { $0.family == family }) else { return [] }
        if let match = hint.projectorRepositoryMatch, !repository.localizedCaseInsensitiveContains(match) { return [] }
        return hint.projectorSuffixes ?? []
    }

    func displaySuffix(for file: String) -> String { displaySuffixes[file] ?? "" }

    func origin(for repository: String) -> ModelOrigin? { origins[repository] }

    func contentDescription(vision: Bool, family: ModelFamily) -> String {
        vision ? descriptions.byVisionFamily[family.rawValue] ?? descriptions.vision : descriptions.text
    }

    private static func hasText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func isHTTPS(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }
}
