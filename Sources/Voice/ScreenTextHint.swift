import Foundation
import Vision

/// Bounded macOS Vision OCR hint for user-requested screen captures.
/// Preserves real dense UI/code text in reading order while keeping 8K token cost small.
enum ScreenTextHint {
    struct Line {
        let text: String
        let confidence: Float
        let height: CGFloat
        var box: CGRect = .zero
    }

    @MainActor private static var recognizing = false
    private static let maximumLines = 40
    private static let maximumBytes = 1200
    private static let maximumLineBytes = 180

    @MainActor
    static func read(_ jpeg: Data, timeout: Duration) async -> [String] {
        guard !Task.isCancelled, !recognizing, jpeg.starts(with: [0xFF, 0xD8, 0xFF]) else { return [] }
        recognizing = true
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let (results, result) = AsyncStream<[String]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let recognition = Task.detached(priority: .userInitiated) {
            let lines = !Task.isCancelled && ContinuousClock.now < deadline ? await recognize(jpeg) : []
            // Vision can take time to honour cancellation. Do not queue a second frame.
            await MainActor.run { recognizing = false }
            if !Task.isCancelled, ContinuousClock.now < deadline { result.yield(lines) }
            result.finish()
        }
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            result.finish()
        }
        defer {
            timer.cancel()
            recognition.cancel()
        }
        return await withTaskCancellationHandler {
            for await lines in results { return lines }
            return []
        } onCancel: { result.finish() }
    }

    private static func recognize(_ jpeg: Data) async -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.minimumTextHeight = 0.01
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        let completed = await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return (try? VNImageRequestHandler(data: jpeg).perform([request])) != nil
        } onCancel: { request.cancel() }
        guard completed, !Task.isCancelled, let observations = request.results else { return [] }
        let ordered = observations.sorted { lhs, rhs in
            // Vision coordinates have origin at bottom-left; higher midY is higher on screen.
            let yDiff = lhs.boundingBox.midY - rhs.boundingBox.midY
            if abs(yDiff) > max(lhs.boundingBox.height, rhs.boundingBox.height) * 0.5 {
                return yDiff > 0
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }
        let lines = ordered.compactMap { observation -> Line? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return Line(text: candidate.string, confidence: candidate.confidence,
                        height: observation.boundingBox.height, box: observation.boundingBox)
        }
        return select(lines)
    }

    static func select(_ lines: [Line]) -> [String] {
        var selected = [String]()
        var totalBytes = 0
        for line in lines {
            guard selected.count < maximumLines else { break }
            guard line.confidence >= 0.75, line.height >= 0.01 else { continue }
            let flattened = line.text.components(separatedBy: .controlCharacters).joined(separator: " ")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !flattened.isEmpty else { continue }
            let escaped = LocalPrompt.escape(flattened)
            let bounded = escaped.utf8.count <= maximumLineBytes
                ? escaped : ChatReplay.excerpt(escaped, bytes: maximumLineBytes - 3)
            guard totalBytes + bounded.utf8.count <= maximumBytes else { break }
            selected.append(bounded)
            totalBytes += bounded.utf8.count
        }
        return selected
    }
}
