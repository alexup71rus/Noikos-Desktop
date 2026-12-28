import Foundation

enum CompanionEmoji {
    private static let joyful = Set<Character>("😀😃😄😁😆😅😂🤣🙂🙃😉😊😇🥰😍🤩😋😛😜🤪😝☺😎🤗🥳🎉🎊💃🕺🙌👏❤💕💖")
    private static let sad = Set<Character>("😞😔😟😢😭☹🙁😿😥😓😩😫💔")

    static func event(in text: String) -> CompanionEvent? {
        // Ignore examples in code and treat emoji/text presentation selectors alike.
        let prose = text.replacingOccurrences(
            of: #"(?s)`{3}.*?(?:`{3}|$)|`[^`\n]*`"#, with: "", options: .regularExpression)
        for emoji in prose.reversed() {
            let base = String(emoji).unicodeScalars.filter {
                $0.value != 0xFE0E && $0.value != 0xFE0F && !(0x1F3FB...0x1F3FF).contains($0.value)
            }
            guard base.count == 1, let scalar = base.first else { continue }
            let character = Character(String(scalar))
            if joyful.contains(character) { return .joy }
            if sad.contains(character) { return .sad }
        }
        return nil
    }
}
