import Foundation
import NaturalLanguage

/// Only compare spontaneous remarks. Ordinary replies can legitimately use
/// words from the user's question or revisit the same subject.
enum ScreenCommentComparison {
    static func repeats(_ candidate: String, recent: [String]) -> Bool {
        guard !recent.isEmpty else { return false }
        let tagger = NLTagger(tagSchemes: [.lemma])
        let current = Terms(candidate, tagger)
        guard current.words.count >= 2 else { return false }
        return recent.reversed().contains { current.repeats(Terms($0, tagger)) }
    }

    private struct Terms {
        let words: Set<String>
        let negated: Bool
        let numbers: [Substring]

        init(_ text: String, _ tagger: NLTagger) {
            let tokens = text.lowercased().replacingOccurrences(of: "ё", with: "е")
                .split { !$0.isLetter && !$0.isNumber }
            negated = tokens.contains { ["не", "нет", "без", "not", "no", "never"].contains($0) }
            numbers = tokens.filter { $0.contains(where: \.isNumber) }
            let phrase = tokens.joined(separator: " ")
            let range = phrase.startIndex..<phrase.endIndex
            tagger.string = phrase
            let cyrillic = phrase.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
            tagger.setLanguage(cyrillic ? .russian : .english, range: range)
            let tags = tagger.tags(in: range, unit: .word, scheme: .lemma, options: [.omitPunctuation, .omitWhitespace])
            words = Set(tags.compactMap { tag, span in
                // Use the surface form when no local dictionary is available.
                let word = tag?.rawValue.lowercased() ?? String(phrase[span])
                return word.count >= 4 && word.contains(where: \.isLetter) ? word : nil
            })
        }

        func repeats(_ earlier: Terms) -> Bool {
            guard negated == earlier.negated else { return false }
            if words == earlier.words { return numbers == earlier.numbers }
            // One recurring subject is fine. Require substantial overlap in
            // both directions so a new observation can still get through.
            let shared = words.intersection(earlier.words).count
            return shared >= 3 && shared * 2 >= min(words.count, earlier.words.count)
                && shared * 3 >= max(words.count, earlier.words.count)
        }
    }
}
