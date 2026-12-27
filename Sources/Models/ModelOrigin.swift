import Foundation

extension ModelFile {
    var repositoryURL: URL? {
        guard HuggingFace.validRepository(repo) else { return nil }
        return ModelOrigin.hub.appending(path: repo)
    }

    var origin: ModelOrigin? {
        // Credit the publisher and show license terms for the catalogued repositories.
        guard let known = Self.knownModels.first(where: { $0.repo == repo }), let repositoryURL else { return nil }
        let upstreamName = String(repo.split(separator: "/")[1].dropLast("-GGUF".count))
        switch known.family {
        case .lfm, .lfm3:
            return ModelOrigin(author: "Liquid AI", original: repositoryURL,
                               license: "LFM 1.0", terms: repositoryURL.appending(path: "blob/main/LICENSE"))
        case .qwen3, .qwen35:
            let original = ModelOrigin.hub.appending(path: "Qwen/" + upstreamName)
            return ModelOrigin(author: "Qwen", original: original,
                               license: "Apache 2.0", terms: original.appending(path: "blob/main/LICENSE"))
        case .gemma3, .gemma4:
            let gemma4 = known.family == .gemma4
            return ModelOrigin(author: "Google DeepMind", original: ModelOrigin.hub.appending(path: "google/" + upstreamName),
                               license: gemma4 ? "Apache 2.0" : "Условия Gemma",
                               terms: URL(string: gemma4 ? "https://ai.google.dev/gemma/docs/gemma_4_license"
                                                         : "https://ai.google.dev/gemma/terms")!)
        case .gigachat:
            return ModelOrigin(author: "ai-sage", original: ModelOrigin.hub.appending(path: "ai-sage/" + upstreamName),
                               license: "MIT", terms: URL(string: "https://opensource.org/license/mit")!)
        case .joyCaption:
            let original = ModelOrigin.hub.appending(path: "fancyfeast/llama-joycaption-beta-one-hf-llava")
            return ModelOrigin(author: "fancyfeast", original: original,
                               license: "Llama 3.1 Community", terms: original.appending(path: "blob/main/LLAMA_LICENSE"))
        default:
            return nil
        }
    }
}

struct ModelOrigin {
    static let hub = URL(string: "https://huggingface.co")!
    let author: String
    let original: URL
    let license: String
    let terms: URL
}
