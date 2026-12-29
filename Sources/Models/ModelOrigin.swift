import Foundation

extension ModelFile {
    var repositoryURL: URL? {
        guard HuggingFace.validRepository(repo) else { return nil }
        return ModelOrigin.hub.appending(path: repo)
    }

    var origin: ModelOrigin? {
        RecommendedModels.current.origin(for: repo)
    }
}

struct ModelOrigin: Decodable, Sendable {
    static let hub = URL(string: "https://huggingface.co")!
    let author: String
    let original: URL
    let license: String
    let terms: URL
}
