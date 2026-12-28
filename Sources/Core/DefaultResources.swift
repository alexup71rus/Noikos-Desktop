import Foundation

/// Release and debug apps carry their own defaults. SwiftPM runs from the checkout.
enum DefaultResources {
    static let root: URL = {
        if Bundle.main.bundleURL.pathExtension == "app", let url = Bundle.main.resourceURL {
            return url.appending(path: "Defaults", directoryHint: .isDirectory)
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources/Defaults", directoryHint: .isDirectory)
    }()

    static func load<T: Decodable>(_ type: T.Type, _ name: String) -> T {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: root.appending(path: name + ".json"))) }
        catch { preconditionFailure("Invalid bundled resource \(name).json: \(error)") }
    }

    // Insert each value once. A prompt or role may itself contain braces.
    private static let variable = try! NSRegularExpression(pattern: #"\{\{([a-zA-Z]+)\}\}"#)

    static func render(_ template: String, _ values: [String: String]) -> String {
        let range = NSRange(template.startIndex..<template.endIndex, in: template)
        var result = ""
        var cursor = template.startIndex
        for match in variable.matches(in: template, range: range) {
            guard let whole = Range(match.range, in: template),
                  let name = Range(match.range(at: 1), in: template),
                  let value = values[String(template[name])] else { continue }
            result += template[cursor..<whole.lowerBound]
            result += value
            cursor = whole.upperBound
        }
        result += template[cursor...]
        return result
    }
}
