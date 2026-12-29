import Foundation

enum ModelFamily: String, Codable, CaseIterable, Sendable {
    case lfm, lfm3, gemma3, gemma4, qwen3, qwen3vl, qwen35, gigachat, joyCaption, template, auto

    static func localFamily(architecture: String) -> ModelFamily? {
        switch architecture {
        case "lfm2", "lfm2moe": .lfm
        case "lfm3": .lfm3
        case "gemma3": .gemma3
        case "gemma4": .gemma4
        case "qwen3", "qwen3moe": .qwen3
        case "qwen3vl": .qwen3vl
        case "qwen35", "qwen35moe": .qwen35
        default: nil
        }
    }

    // GigaChat Lightning shares the DeepSeek tensor layout, but has its own chat template.
    static func localFormat(architecture: String, tokenizer: String, template: String, name: String = "") throws
        -> (family: ModelFamily, gigaSystem: String?) {
        if let family = localFamily(architecture: architecture) {
            // A fine-tune can replace the dialogue format without changing the tensors.
            if template.contains("messages"), template.contains("{{"),
               !template.contains(family.nativeTurnMarker) { return (.template, nil) }
            return (family, nil)
        }
        if architecture == "llama", tokenizer == "llama-bpe", isJoyCaptionName(name),
           ["<|start_header_id|>", "<|end_header_id|>", "<|eot_id|>",
            "<|reserved_special_token_70|><|reserved_special_token_69|><|reserved_special_token_71|>"]
            .allSatisfy(template.contains) {
            return (.joyCaption, nil)
        }
        guard architecture == "deepseek2", tokenizer == "gigachat",
              template.contains("<|role_sep|>"), template.contains("<|message_sep|>"),
              template.contains("<|function_call|>"),
              let start = template.range(of: "{%- set DEVSYSTEM -%}"),
              let end = template.range(of: "{%- endset -%}", range: start.upperBound..<template.endIndex)
        else {
            guard !architecture.isEmpty, architecture != "clip", template.contains("messages") else {
                throw LocalEngineError.unsupported
            }
            return (.template, nil)
        }
        let content = template[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { throw LocalEngineError.unsupported }
        return (.gigachat, content)
    }

    // Adapter support requires an exact GGUF layout and a matching base digest.
    static func studioFamily(architecture: String) -> ModelFamily? {
        switch architecture {
        case "lfm2": .lfm
        case "lfm3": .lfm3
        case "gemma3": .gemma3
        case "gemma4": .gemma4
        case "qwen3": .qwen3
        case "qwen35": .qwen35
        default: nil
        }
    }

    var supportsStudioAdapter: Bool {
        switch self {
        case .lfm, .lfm3, .gemma3, .gemma4, .qwen3, .qwen35: true
        case .auto, .template, .gigachat, .qwen3vl, .joyCaption: false
        }
    }

    private var nativeTurnMarker: String {
        switch self {
        case .gemma3: "<start_of_turn>"
        case .gemma4: "<|turn>"
        default: "<|im_start|>"
        }
    }

    var supportsTools: Bool { self != .joyCaption && self != .template }

    static func isJoyCaptionName(_ name: String) -> Bool {
        name.lowercased().filter { $0.isLetter || $0.isNumber }.contains("joycaptionbetaone")
    }

    var usesQwen3ChatTemplate: Bool { self == .qwen3 || self == .qwen3vl }

    static func qwen35Temperature(thinking: Bool) -> Float {
        thinking ? 1 : 0.7
    }
}

/// Resolve the same chat format for inspection, generation and history prefill.
/// The runtime supplies the loaded vocabulary when constructing a Jinja template.
struct GGUFChatFormat {
    let family: ModelFamily
    let thinking: ThinkingSupport
    let embedded: GGUFChatTemplate?
    let gigaSystem: String?
    let gemma4EmptyThought: Bool
    let lfm3AdditionalTools: Bool
    var supportsTools: Bool { embedded?.supportsTools ?? family.supportsTools }

    init(metadata: (String) -> String?,
         makeTemplate: (String, String?) throws -> GGUFChatTemplate = { try GGUFChatTemplate($0, toolTemplate: $1) }) throws {
        func value(_ key: String) -> String? {
            guard let text = metadata(key), !text.isEmpty else { return nil }
            return text
        }
        let toolTemplate = value("tokenizer.chat_template.tool_use")
        let template = value("tokenizer.chat_template") ?? value("tokenizer.chat_template.default") ?? toolTemplate ?? ""
        let name = value("general.basename") ?? value("general.name") ?? ""
        let fineTune = value("general.finetune") ?? ""
        let resolved = try ModelFamily.localFormat(architecture: value("general.architecture") ?? "",
                                                   tokenizer: value("tokenizer.ggml.pre") ?? "",
                                                   template: template, name: name)
        family = resolved.family
        gigaSystem = resolved.gigaSystem
        embedded = family == .template ? try makeTemplate(template, toolTemplate) : nil
        gemma4EmptyThought = family == .gemma4 && template.replacingOccurrences(of: "\\n", with: "\n")
            .contains(LocalGemma4.emptyThought)
        lfm3AdditionalTools = family == .lfm3 && template.contains("<additional_tools>")

        let labels = (name + " " + fineTune).lowercased()
        switch family {
        case .template:
            thinking = embedded?.thinking ?? .none
        case .lfm3 where !labels.contains("omni") && !labels.contains("audio"):
            thinking = template.contains("enable_thinking") && template.contains("<think>") ? .toggle : .none
        case .lfm where labels.contains("thinking"):
            thinking = .always
        case .gemma4:
            thinking = template.contains("<|think|>") ? .toggle : .none
        case .qwen3, .qwen3vl, .qwen35:
            thinking = ModelMetadata.qwenThinking(template: template, name: name, fineTune: fineTune)
        default:
            thinking = .none
        }
    }
}
