import Foundation

/// Accepts the native Liquid and Gemma 4 data literals without evaluating model output.
struct LocalCallLiterals {
    private var input: Substring
    private let gemma: Bool
    private static let gemmaQuote = "<|\"|>"

    init(_ input: String, gemma: Bool) {
        self.input = input[...]
        self.gemma = gemma
    }

    mutating func gemmaCall() throws -> ToolCall {
        skipSpace()
        guard input.hasPrefix("call:") else { throw LocalEngineError.invalidToolCall }
        input = input.dropFirst("call:".count)
        let name = try identifier()
        let arguments: [String: Any]
        if take("(") {
            var fields: [String: Any] = [:]
            if !take(")") {
                while true {
                    let key = try identifier()
                    try expect("=")
                    guard fields[key] == nil else { throw LocalEngineError.invalidToolCall }
                    fields[key] = try value()
                    if take(")") { break }
                    try expect(",")
                }
            }
            arguments = fields
        } else {
            guard let object = try value() as? [String: Any] else { throw LocalEngineError.invalidToolCall }
            arguments = object
        }
        skipSpace()
        guard input.isEmpty else { throw LocalEngineError.invalidToolCall }
        return ToolCall(name: name, arguments: arguments)
    }

    mutating func liquidCalls() throws -> [ToolCall] {
        try expect("[")
        var calls: [ToolCall] = []
        while !take("]") {
            let name = try identifier()
            try expect("(")
            var arguments: [String: Any] = [:]
            while !take(")") {
                let key = try identifier()
                try expect("=")
                guard arguments[key] == nil else { throw LocalEngineError.invalidToolCall }
                arguments[key] = try value()
                if take(")") { break }
                try expect(",")
            }
            calls.append(ToolCall(name: name, arguments: arguments))
            if take("]") { break }
            try expect(",")
        }
        skipSpace()
        guard input.isEmpty else { throw LocalEngineError.invalidToolCall }
        return calls
    }

    private mutating func value(depth: Int = 0) throws -> Any {
        guard depth < 16 else { throw LocalEngineError.invalidToolCall }
        skipSpace()
        if startsWithQuote { return try quoted() }
        if take("[") {
            var values: [Any] = []
            while !take("]") {
                values.append(try value(depth: depth + 1))
                if take("]") { break }
                try expect(",")
            }
            return values
        }
        if take("{") {
            var object: [String: Any] = [:]
            while !take("}") {
                skipSpace()
                let key = gemma && !startsWithQuote ? try identifier() : try quoted()
                try expect(":")
                guard object[key] == nil else { throw LocalEngineError.invalidToolCall }
                object[key] = try value(depth: depth + 1)
                if take("}") { break }
                try expect(",")
            }
            return object
        }
        let literal = input.prefix { !$0.isWhitespace && !",)]}".contains($0) }
        input = input.dropFirst(literal.count)
        switch literal.lowercased() {
        case "true": return true
        case "false": return false
        case "null", "none": return NSNull()
        default:
            if let number = Int(literal) { return number }
            if let number = Double(literal), number.isFinite { return number }
            throw LocalEngineError.invalidToolCall
        }
    }

    private var startsWithQuote: Bool {
        input.first == "'" || input.first == "\"" || (gemma && input.hasPrefix(Self.gemmaQuote))
    }

    private mutating func quoted() throws -> String {
        skipSpace()
        if gemma, input.hasPrefix(Self.gemmaQuote) {
            input = input.dropFirst(Self.gemmaQuote.count)
            guard let end = input.range(of: Self.gemmaQuote) else { throw LocalEngineError.invalidToolCall }
            let value = String(input[..<end.lowerBound])
            input = input[end.upperBound...]
            return value
        }
        guard let quote = input.popFirst(), quote == "'" || quote == "\"" else {
            throw LocalEngineError.invalidToolCall
        }
        // Translate single-quoted Python-style strings to JSON to decode escaped scalars.
        var json = "\""
        while let character = input.popFirst() {
            if character == quote {
                json += "\""
                guard let decoded = (try? JSONSerialization.jsonObject(
                    with: Data(json.utf8), options: [.fragmentsAllowed]
                )) as? String else { throw LocalEngineError.invalidToolCall }
                return decoded
            }
            if character == "\\" {
                guard let escaped = input.popFirst() else { break }
                json += escaped == "'" ? "'" : "\\" + String(escaped)
            } else if character == "\"" {
                json += "\\\""
            } else {
                json.append(character)
            }
        }
        throw LocalEngineError.invalidToolCall
    }

    private mutating func identifier() throws -> String {
        skipSpace()
        let name = input.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
        guard !name.isEmpty else { throw LocalEngineError.invalidToolCall }
        input = input.dropFirst(name.count)
        return String(name)
    }

    private mutating func skipSpace() { input = input.drop(while: \.isWhitespace) }

    private mutating func take(_ character: Character) -> Bool {
        skipSpace()
        guard input.first == character else { return false }
        input = input.dropFirst()
        return true
    }

    private mutating func expect(_ character: Character) throws {
        guard take(character) else { throw LocalEngineError.invalidToolCall }
    }
}
