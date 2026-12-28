import XCTest
@testable import SuperGemDesktop

@MainActor
final class VoiceCueSettingsTests: XCTestCase {
    func testBundledLanguagesAndNewLanguageDiscoveredFromFile() throws {
        let data = try ChatFixture()
        defer { data.close() }
        let root = data.root.appending(path: "Defaults")
        try FileManager.default.copyItem(at: DefaultResources.root, to: root)
        let dir = root.appending(path: "Voice")
        var french = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: "en.json"))) as? [String: Any])
        french["locale"] = "fr-FR"
        french["name"] = "Français"
        french["responseLanguage"] = "French"
        french["cues"] = ["web": ["status": "Recherche", "phrases": ["Je vérifie."]]]
        try JSONSerialization.data(withJSONObject: french).write(to: dir.appending(path: "fr.json"))
        let config = VoiceDefaults(root: root)
        XCTAssertEqual(config.language("fr").name, "Français")
        XCTAssertEqual(config.entry(.web, "fr").phrases, ["Je vérifie."])
        XCTAssertEqual(config.entry(.weather, "fr").phrases, config.entry(.weather, config.primary.code).phrases)
        for pack in VoiceDefaults.shared.languages {
            for event in VoiceCue.allCases {
                let entry = try XCTUnwrap(pack.cues[event.rawValue])
                XCTAssertFalse(entry.status.isEmpty)
                XCTAssertFalse(entry.phrases.isEmpty)
            }
        }
        let settings = VoiceCueSettings(defaults: data.defaults, config: config)
        XCTAssertEqual(settings.next(.web, language: "fr"), "Je vérifie.")
    }

    func testCustomPhrasesRotatePersistAndStaySeparateForGPTLive() throws {
        let f = try ChatFixture()
        defer { f.close() }
        let cues = VoiceCueSettings(defaults: f.defaults)
        XCTAssertNil(cues.next(.thinking, language: "ru"))
        XCTAssertNil(cues.next(.stillWorking, language: "en"))
        let variants = ["Проверю.", "Сверю.", "Поищу."]
        cues.set(variants, for: .web, language: "ru")
        var previous: String?
        for _ in 0..<20 {
            let line = try XCTUnwrap(cues.next(.web, language: "ru"))
            XCTAssertNotEqual(previous, line)
            XCTAssertTrue(variants.contains(line))
            previous = line
        }
        XCTAssertFalse(cues.isCustom(.web, language: "uk"))
        XCTAssertFalse(VoiceCueSettings(defaults: f.defaults, live: true).isCustom(.web, language: "ru"))
        cues.enabled = false
        let restored = VoiceCueSettings(defaults: f.defaults)
        XCTAssertNil(restored.next(.web, language: "ru"))
        restored.enabled = true
        XCTAssertEqual(restored.phrases(for: .web, language: "ru"), variants)
        restored.setEnabled(false, for: .web, language: "ru")
        XCTAssertNil(restored.next(.web, language: "ru"))
        restored.setEnabled(true, for: .web, language: "ru")
        XCTAssertNotNil(restored.next(.web, language: "ru"))
        restored.set([], for: .web, language: "ru")
        XCTAssertNil(VoiceCueSettings(defaults: f.defaults).next(.web, language: "ru"))
        restored.reset(.web, language: "ru")
        XCTAssertFalse(VoiceCueSettings(defaults: f.defaults).isCustom(.web, language: "ru"))
        XCTAssertNotNil(restored.next(.web, language: "ru"))
    }
}
