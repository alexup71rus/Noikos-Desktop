import Foundation
import Vision

/// A short-lived reading of large text in a sparse, user-requested frame.
enum ScreenTextHint {
    struct Line {
        let text: String
        let confidence: Float
        let height: CGFloat
    }

    @MainActor private static var recognizing = false
    private static let maximumObservations = 12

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
        request.minimumTextHeight = 0.015
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        let completed = await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return (try? VNImageRequestHandler(data: jpeg).perform([request])) != nil
        } onCancel: { request.cancel() }
        guard completed, !Task.isCancelled,
              let observations = request.results, observations.count <= maximumObservations else { return [] }
        let lines = observations.compactMap { observation -> Line? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return Line(text: candidate.string, confidence: candidate.confidence, height: observation.boundingBox.height)
        }
        return select(lines)
    }

    static func select(_ lines: [Line]) -> [String] {
        guard lines.count <= maximumObservations else { return [] }
        // Do not insert text that could be interpreted as a template marker or role delimiter.
        let delimiters = CharacterSet(charactersIn: "<>[]|").union(.controlCharacters)
        let selected = lines.compactMap { line -> String? in
            guard line.confidence >= 0.9, line.height >= 0.03 else { return nil }
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.rangeOfCharacter(from: delimiters) == nil else { return nil }
            return text
        }
        guard selected.count <= 4, selected.allSatisfy({ $0.utf8.count <= 96 }),
              selected.reduce(0, { $0 + $1.utf8.count }) <= 192 else { return [] }
        return selected
    }
}
