import CryptoKit
import Foundation

struct CompanionModelExportRange: Sendable {
    let bytes: ClosedRange<Int>
    let sha256: String

    func fetch(from url: URL, archiveSize: Int, session: URLSession,
               progress: (Int) async -> Void) async throws -> Data {
        do {
            return try await readRange(from: url, archiveSize: archiveSize, session: session, progress: progress)
        } catch let error as URLError where error.code == .timedOut || error.code == .networkConnectionLost {
            // Retry this part only. Earlier ranges have already been checked and written.
            try await Task.sleep(for: .milliseconds(500))
            return try await readRange(from: url, archiveSize: archiveSize, session: session, progress: progress)
        }
    }

    private func readRange(from url: URL, archiveSize: Int, session: URLSession,
                           progress: (Int) async -> Void) async throws -> Data {
        let bounds = "\(bytes.lowerBound)-\(bytes.upperBound)"
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("bytes=\(bounds)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (body, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              http.value(forHTTPHeaderField: "Content-Range") == "bytes \(bounds)/\(archiveSize)" else {
            throw LiveCharacterError("Сервер не отдал часть архива модели. Попробуйте позже.")
        }

        var data = Data()
        data.reserveCapacity(bytes.count)
        let stride = 256 * 1024
        var nextReport = stride
        for try await byte in body {
            guard data.count < bytes.count else {
                throw LiveCharacterError("Получена повреждённая часть архива модели.")
            }
            data.append(byte)
            if data.count >= nextReport {
                try Task.checkCancellation()
                await progress(data.count)
                nextReport += stride
            }
        }
        try Task.checkCancellation()
        guard data.count == bytes.count,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw LiveCharacterError("Получена повреждённая часть архива модели.")
        }
        return data
    }
}

extension CompanionModelPack {
    // Keep the original ZIP offsets, including intervening local headers and the central directory.
    // ZIPFoundation looks up the local headers as it iterates the central directory.
    var exportRanges: [CompanionModelExportRange]? {
        switch self {
        case .inori:
            [
                .init(bytes: 0...128, sha256: "a04d50b1f769b989dccc906761e2e1446c83669f8b53605da369b35da5f189c9"),
                .init(bytes: 51_055_765...64_008_413, sha256: "0272dc8c2b0743c4ee05bc40807b2fae6814e5df6f1102ca92c5bf51449b2e9f"),
                .init(bytes: 105_931_079...115_437_699, sha256: "ab3d8aee391fa3d610339549c4918869586d2c2863541c2ab4926cc3a5354039"),
                .init(bytes: 659_682_867...659_714_164, sha256: "79059ec06223f1020830567af5cb34ee2d1bec281c3cf482567189bf73652a78")
            ]
        case .dsGirl:
            [
                .init(bytes: 0...4_722_821, sha256: "6de5606e50165be0b7a6470378375002e0500564fd7abc0b9fffe321411ca976"),
                .init(bytes: 228_507_917...228_509_172, sha256: "b5ddd187f0ac18602951d59b86eecd09d5ba35b8b40a7af4d26376ea6fee1be7")
            ]
        default:
            nil
        }
    }

    var transferBytes: Int {
        exportRanges?.reduce(0) { $0 + $1.bytes.count } ?? download.bytes
    }
}
