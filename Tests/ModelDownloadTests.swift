import CryptoKit
import Foundation
import XCTest
@testable import SuperGemDesktop

final class ModelDownloadTests: XCTestCase {
    @MainActor func testResumesRenamedWeightAndProjectorAfterReopening() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let model = RenamedModelProtocol.model("matching")
        let projector = try XCTUnwrap(model.projector)
        let staging = ModelDownloadStaging(modelDirectory: directory)
        try staging.prepare(model)
        let offset = RenamedModelProtocol.offset
        try RenamedModelProtocol.weight.prefix(offset).write(to: staging.partialURL(for: model, sha256: model.sha256))
        try RenamedModelProtocol.projector.prefix(offset).write(to: staging.partialURL(for: model, sha256: projector.sha256))

        let credential = ProviderCredential(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected credential write") })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, credential: credential,
                                   downloadConfiguration: RenamedModelProtocol.configuration)
        let paused = try XCTUnwrap(catalog.paused.first)
        XCTAssertEqual(paused.model, model)
        XCTAssertEqual(paused.bytes, Int64(offset * 2))
        catalog.download(paused.model)
        for _ in 0..<500 where catalog.downloading != nil { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertNil(catalog.downloading)
        XCTAssertNil(catalog.error)
        XCTAssertTrue(catalog.paused.isEmpty)
        let reopened = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
        let installed = try XCTUnwrap(reopened.installed.first)
        XCTAssertEqual(installed.file, RenamedModelProtocol.weightPath)
        XCTAssertEqual(installed.projector?.file, RenamedModelProtocol.projectorPath)
        XCTAssertEqual(installed.id, model.id)
        XCTAssertEqual(try Data(contentsOf: installed.localURL), RenamedModelProtocol.weight)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(installed.projectorURL)), RenamedModelProtocol.projector)
        XCTAssertTrue(reopened.paused.isEmpty)
    }

    @MainActor func testRejectsReplacementWithDifferentHashSizeOrUnsafePath() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = RenamedModelProtocol.model("mismatched")
        var model = original
        let staging = ModelDownloadStaging(modelDirectory: directory)
        try staging.prepare(model)
        let partial = staging.partialURL(for: model, sha256: model.sha256)
        let prefix = RenamedModelProtocol.weight.prefix(RenamedModelProtocol.offset)
        try prefix.write(to: partial)

        do {
            try await staging.fetch(original.weight, for: &model, offset: Int64(prefix.count),
                                    configuration: RenamedModelProtocol.configuration) { _ in }
            XCTFail("The replacement must match the staged asset")
        } catch { XCTAssertTrue(error.localizedDescription.contains("404")) }

        XCTAssertEqual(model, original)
        XCTAssertEqual(try Data(contentsOf: partial), prefix)
        XCTAssertEqual(staging.restore().first?.model, original)
    }

    @MainActor func testRemembersNewPathIfResumingFails() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = RenamedModelProtocol.model("interrupted")
        var model = original
        let staging = ModelDownloadStaging(modelDirectory: directory)
        try staging.prepare(model)
        let partial = staging.partialURL(for: model, sha256: model.sha256)
        let prefix = RenamedModelProtocol.weight.prefix(RenamedModelProtocol.offset)
        try prefix.write(to: partial)

        do {
            try await staging.fetch(original.weight, for: &model, offset: Int64(prefix.count),
                                    configuration: RenamedModelProtocol.configuration) { _ in }
            XCTFail("The new URL returns HTTP 403")
        } catch { XCTAssertTrue(error.localizedDescription.contains("403")) }

        let restored = try XCTUnwrap(ModelDownloadStaging(modelDirectory: directory).restore().first)
        XCTAssertEqual(restored.model, model)
        XCTAssertEqual(restored.model.file, RenamedModelProtocol.weightPath)
        XCTAssertEqual(restored.bytes, Int64(prefix.count))
        XCTAssertEqual(try Data(contentsOf: partial), prefix)
    }

    func testFreshSearchPathsPreserveBuiltInModelIdentity() async throws {
        let session = URLSession(configuration: RenamedModelProtocol.configuration)
        defer { session.invalidateAndCancel() }
        XCTAssertEqual(RenamedModelProtocol.builtIns.count, 2)
        for known in RenamedModelProtocol.builtIns {
            let results = try await HuggingFace.files(known.repo, session: session)
            let moved = try XCTUnwrap(results.first(where: { $0.id == known.id }))
            if known.file == RenamedModelProtocol.canonicalWeight {
                XCTAssertEqual(moved.file, known.file)
                XCTAssertEqual(moved.projector, known.projector)
            } else {
                XCTAssertEqual(moved.file, RenamedModelProtocol.weightPath)
                XCTAssertEqual(moved.projector?.file, known.projector.map { _ in RenamedModelProtocol.projectorPath })
            }
            XCTAssertEqual(moved.localURL, known.localURL)
            XCTAssertEqual(moved.displayName, known.displayName)
            XCTAssertEqual(known.refreshingPaths(from: moved), moved)
        }
    }
}

private final class RenamedModelProtocol: URLProtocol, @unchecked Sendable {
    static let weight = modelFixture(strings: ["general.architecture": "lfm3", "general.name": "Fixture"], integers: [:])
    static let projector = modelFixture(strings: ["general.architecture": "clip", "clip.vision.projector_type": "lfm3vl"],
                                        integers: ["clip.has_vision_encoder": 1])
    static let weightPath = "new location/weight.gguf"
    static let projectorPath = "new location/mmproj.gguf"
    static let offset = 8
    static let canonicalWeight = "gemma-4-E4B-it-Q8_0.gguf"
    static let builtIns = ModelFile.featured.filter {
        [canonicalWeight, "gemma-4-E2B-it-Q4_K_M.gguf"].contains($0.file)
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return configuration
    }

    static func model(_ repository: String) -> ModelFile {
        func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        return ModelFile(title: "Synthetic", repo: "fixture/\(repository)", file: "old-weight.gguf",
                         size: Int64(weight.count), sha256: digest(weight), family: .lfm3,
                         projector: .init(file: "old-mmproj.gguf", size: Int64(projector.count), sha256: digest(projector)))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "huggingface.co" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if let model = Self.builtIns.first(where: {
            let base = "/api/models/" + $0.repo
            return url.path == base || url.path == base + "/revision/main"
        }) {
            respondWithMetadata(for: model, includingMatches: true, url: url,
                                alternateRevision: !url.path.hasSuffix("/revision/main"))
            return
        }
        let sample = Self.model("matching")
        switch url.path {
        case "/api/models/fixture/matching/revision/main", "/api/models/fixture/interrupted/revision/main":
            respondWithMetadata(for: sample, includingMatches: true, url: url)
        case "/api/models/fixture/mismatched/revision/main":
            respondWithMetadata(for: sample, includingMatches: false, url: url)
        case "/fixture/matching/resolve/main/" + Self.weightPath:
            respondWithRange(Self.weight, url: url)
        case "/fixture/matching/resolve/main/" + Self.projectorPath:
            respondWithRange(Self.projector, url: url)
        case "/fixture/interrupted/resolve/main/" + Self.weightPath:
            assertOffset()
            respond(403, to: url)
        case "/fixture/matching/resolve/main/" + sample.projector!.file:
            assertOffset()
            respond(410, to: url)
        case "/fixture/matching/resolve/main/" + sample.file, "/fixture/interrupted/resolve/main/" + sample.file,
             "/fixture/mismatched/resolve/main/" + sample.file:
            assertOffset()
            respond(404, to: url)
        default:
            XCTFail("Unexpected request to \(url.path)")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        }
    }

    private func respondWithMetadata(for model: ModelFile, includingMatches: Bool, url: URL,
                                     alternateRevision: Bool = false) {
        XCTAssertEqual(url.query, "blobs=true")
        func entry(_ path: String, _ size: Int64, _ digest: String) -> [String: Any] {
            ["rfilename": path, "lfs": ["size": size, "sha256": digest]]
        }
        var entries = [entry("wrong-sha256.gguf", model.size, String(repeating: "a", count: 64)),
                       entry("wrong-size.gguf", model.size + 1, model.sha256),
                       entry("wrong-format.litertlm", model.size, model.sha256),
                       entry("../unsafe.gguf", model.size, model.sha256)]
        if includingMatches {
            let weight = alternateRevision ? "other-revision/weight.gguf" : Self.weightPath
            entries.append(entry(weight, model.size, model.sha256.uppercased()))
            if let projector = model.projector {
                let path = alternateRevision ? "other-revision/mmproj.gguf" : Self.projectorPath
                entries.append(entry(path, projector.size, projector.sha256))
                if !alternateRevision && model.file == Self.canonicalWeight {
                    entries.append(entry(projector.file, projector.size, projector.sha256))
                }
            }
            if !alternateRevision && model.file == Self.canonicalWeight {
                entries.append(entry(model.file, model.size, model.sha256))
            }
        }
        do { respond(200, to: url, data: try JSONSerialization.data(withJSONObject: ["siblings": entries])) }
        catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    private func assertOffset() {
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=\(Self.offset)-")
    }

    private func respondWithRange(_ bytes: Data, url: URL) {
        assertOffset()
        respond(206, to: url, data: bytes.dropFirst(Self.offset),
                contentRange: "bytes \(Self.offset)-\(bytes.count - 1)/\(bytes.count)")
    }

    private func respond(_ status: Int, to url: URL, data: Data = Data(), contentRange: String? = nil) {
        var headers = ["Content-Length": String(data.count)]
        headers["Content-Range"] = contentRange
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }
}
