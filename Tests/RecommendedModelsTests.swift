import Foundation
import XCTest
@testable import SuperGemDesktop

final class RecommendedModelsTests: XCTestCase {
    func testBundledCatalogProvidesExistingModelMetadata() throws {
        let q8 = try XCTUnwrap(ModelFile.featured.first { $0.file == "gemma-4-E4B-it-Q8_0.gguf" })
        XCTAssertEqual(q8.displayName, "Gemma 4 · E4B Q8")
        XCTAssertEqual(q8.origin?.author, "Google DeepMind")
        XCTAssertEqual(q8.origin?.original.absoluteString, "https://huggingface.co/google/gemma-4-E4B-it")
        XCTAssertEqual(q8.localURL.lastPathComponent, q8.id + ".gguf")
        XCTAssertEqual(q8, try JSONDecoder().decode(ModelFile.self, from: JSONEncoder().encode(q8)))

        let caption = try XCTUnwrap(ModelFile.featured.first { $0.family == .joyCaption })
        XCTAssertEqual(caption.contentDescription(vision: true), "Подписи к изображениям")
        XCTAssertEqual(caption.contentDescription(vision: false), "Текст")
        XCTAssertTrue(ModelFile.knownModels.contains { $0.file == "GigaChat3.1-10B-A1.8B-q6_K.gguf" })
    }

    func testSearchHintsAreOrderedAndDoNotAssignUnknownModels() {
        let config = RecommendedModels.current
        XCTAssertEqual(config.suggestedFamily(for: "vendor/Qwen3.5-Q4"), .qwen35)
        XCTAssertEqual(config.suggestedFamily(for: "Qwen3-VL-4B"), .qwen3vl)
        XCTAssertEqual(config.suggestedFamily(for: "unknown-family-Q4.gguf"), .auto)
        XCTAssertTrue(ModelFile.featured.allSatisfy { config.models.contains($0) })
    }

    func testCatalogGroupsEveryModelOnceByTotalDownloadSize() {
        let catalog = RecommendedModels.current
        let listed = catalog.sections.flatMap(\.models)
        XCTAssertEqual(listed, catalog.models.sorted { $0.downloadSize < $1.downloadSize })
        XCTAssertEqual(catalog.sections.map(\.minimumBytes), [0, 2_000_000_000, 10_000_000_000])
        for (index, group) in catalog.sections.enumerated() {
            let maximum = catalog.sections.dropFirst(index + 1).first?.minimumBytes ?? Int64.max
            XCTAssertTrue(group.models.allSatisfy { (group.minimumBytes..<maximum).contains($0.downloadSize) })
        }
        XCTAssertEqual(catalog.projectorSuffixes(repository: "vendor/LFM3-VL", family: .lfm3).first, "-q8_0.gguf")
        XCTAssertTrue(catalog.projectorSuffixes(repository: "vendor/LFM3", family: .lfm3).isEmpty)
        XCTAssertTrue(catalog.projectorSuffixes(repository: "vendor/unlisted", family: .auto).isEmpty)
    }

    func testCatalogRejectsDuplicateWeightsAndInvalidDownloadPaths() throws {
        let url = DefaultResources.root.appending(path: "Models.json")
        let data = try Data(contentsOf: url)
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var models = try XCTUnwrap(catalog["models"] as? [[String: Any]])
        let first = try XCTUnwrap(models.first)
        catalog["models"] = models + [first]
        let duplicate = try JSONSerialization.data(withJSONObject: catalog)
        XCTAssertThrowsError(try JSONDecoder().decode(RecommendedModels.self, from: duplicate))

        models[0]["file"] = "../model.gguf"
        catalog["models"] = models
        let unsafePath = try JSONSerialization.data(withJSONObject: catalog)
        XCTAssertThrowsError(try JSONDecoder().decode(RecommendedModels.self, from: unsafePath))
    }
}
