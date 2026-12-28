import Foundation

enum CompanionModelPack: String, CaseIterable, Identifiable, Sendable {
    case inori, gothicAristocrat, snowDancer, dsGirl, radium, snowAngel, starLan, pinkKawaii
    case puer, gothicLolita, mio, ds, tml
    case bird, neko, longNiang, starry, whale, refined, deepChan
    case doro, miku, jyn, jynFoxtail, jynLoli

    var id: String { rawValue }

    var name: String {
        switch self {
        case .inori: "Hiakari Inori"
        case .ds: "DS"
        case .dsGirl: "DS Girl"
        case .gothicAristocrat: "Gothic Aristocrat"
        case .snowAngel: "Snow Angel"
        case .gothicLolita: "Gothic Lolita"
        case .pinkKawaii: "Pink Kawaii"
        case .snowDancer: "Snow Dancer"
        case .radium: "Radium Holly"
        case .puer: "Puer in catenis"
        case .tml: "TML"
        case .starLan: "Star Lan"
        case .mio: "Kirishima Mio"
        case .bird: "Синегорлая щурка"
        case .neko: "OUO Neko"
        case .longNiang: "Long Niang"
        case .starry: "Starry Doll"
        case .whale: "Whale Girl"
        case .refined: "Whale Girl Refined"
        case .deepChan: "Deep-chan"
        case .doro: "Doro"
        case .miku: "Miku"
        case .jyn: "Jyn"
        case .jynFoxtail: "Jyn Foxtail"
        case .jynLoli: "Jyn Mini"
        }
    }

    var isFrames: Bool { entryPath == "pet.json" }
    var isLive2D: Bool { entryPath.hasSuffix(".model3.json") }

    var hasFlatArchive: Bool {
        switch self {
        case .gothicAristocrat, .snowAngel, .gothicLolita, .pinkKawaii, .snowDancer: true
        default: false
        }
    }

    var spriteRows: Int? {
        switch self {
        case .bird, .starry, .whale, .refined, .deepChan: 9
        case .neko, .longNiang: 11
        default: nil
        }
    }

    var directory: String {
        switch self {
        case .inori: "hiakari-inori"
        case .ds: "ds"
        case .dsGirl: "ds-girl"
        case .gothicAristocrat: "gothic-aristocrat"
        case .snowAngel: "snow-angel"
        case .gothicLolita: "gothic-lolita"
        case .pinkKawaii: "pink-kawaii"
        case .snowDancer: "snow-dancer"
        case .radium: "Radium"
        case .puer: "Puer"
        case .tml: "tml"
        case .starLan: "star_lan"
        case .mio: "kirishima-mio"
        case .bird: "blue-throated-bee-eater"
        case .neko: "ouo-neko"
        case .longNiang: "long-niang"
        case .starry: "starry-doll"
        case .whale: "whale"
        case .refined: "whale-refined"
        case .deepChan: "deep-chan"
        case .doro, .miku, .jyn: rawValue
        case .jynFoxtail: "jyn-foxtail"
        case .jynLoli: "jyn-loli"
        }
    }

    var entryPath: String {
        switch self {
        case .inori: "export/hiakari_inori_layers_v3.model3.json"
        case .ds: "moc3-cmo3-output/ds.model3.json"
        case .dsGirl: "export/ds-girl.model3.json"
        case .gothicAristocrat, .snowAngel, .gothicLolita, .pinkKawaii, .snowDancer: "model.model3.json"
        case .radium: "atomholly.model3.json"
        case .puer: "Puerincatenis.model3.json"
        case .tml: "moc3-cmo3-output/tml.model3.json"
        case .starLan: "moc3-cmo3-output/star_lan.model3.json"
        case .mio: "export_cubism/kirishima_full_k1.model3.json"
        case .bird, .neko, .longNiang, .starry, .whale, .refined, .deepChan: "spritesheet.webp"
        case .doro, .miku, .jyn, .jynFoxtail, .jynLoli: "pet.json"
        }
    }

    var author: String {
        switch self {
        case .radium, .puer: "puercatena"
        case .tml, .starLan, .ds: "PSD2Live"
        case .mio, .inori: "grok bot"
        case .dsGirl: "Ruka2"
        case .gothicAristocrat, .snowAngel, .gothicLolita, .pinkKawaii, .snowDancer: "xShiroeNguyenx"
        case .bird, .whale, .refined: "dsh-web"
        case .neko: "Pessimist0906"
        case .longNiang: "ZipZipPipe"
        case .starry: "Theater-ahyeon"
        case .deepChan: "Daizhdd"
        case .doro, .miku, .jyn, .jynFoxtail, .jynLoli: "stushansusu"
        }
    }

    var source: URL {
        switch self {
        case .radium: URL(string: "https://puercatena.itch.io/radium-model")!
        case .puer: URL(string: "https://puercatena.itch.io/puer-in-catenis")!
        case .tml, .ds, .dsGirl, .inori:
            URL(string: "https://github.com/tsunehimatoi/psd2live-examples/tree/4b10fae83cb6a0384968d3a028db147c4c57faad/cases/\(directory)")!
        case .gothicAristocrat, .snowAngel, .gothicLolita, .pinkKawaii, .snowDancer:
            URL(string: "https://github.com/xShiroeNguyenx/desktop-companion/releases/tag/models")!
        case .starLan, .mio: URL(string: "https://github.com/tsunehimatoi/psd2live-examples/tree/72fb12590d1290faeee57891f2112890ac5a8f7b/cases/\(directory)")!
        default: URL(string: "https://github.com/zhu1090093659/dsh-pet/blob/\(Self.spriteRevision)/assets/\(directory)/pet.json")!
        }
    }

    var download: (url: URL, bytes: Int, sha256: String) {
        switch self {
        case .inori:
            (psd2LiveURL, 659_714_165, "71a2b25b75763d50d1d2bcd72f683915c0138a583ede8fa4bcdc895e00778f64")
        case .dsGirl:
            (psd2LiveURL, 228_509_173, "517f34e406b54686b89c0dfbd55234166f5a60a5abc4e16b634e6e6dcf96371d")
        case .ds:
            (psd2LiveURL, 9_120_777, "c3f97b6e6ee62ad706667aab5fd765a1603eb4a86a21ec7f62853626aab22eb3")
        case .gothicAristocrat:
            (desktopCompanionURL(5), 4_926_893, "62e1b9006ef9ab6acdf8f4fd64646aa06ca734f070103b42bc135d54501ed70a")
        case .snowAngel:
            (desktopCompanionURL(1), 5_106_845, "3f009a7cffe0065458803e461ecc4e6630cb8a3563e4e5b656b9ddb339aa3776")
        case .gothicLolita:
            (desktopCompanionURL(2), 1_834_108, "0f53f5cee20a26ae6c902bb23c4f7ba2bd6b052c53b2e6f4e656dbd35d20a503")
        case .pinkKawaii:
            (desktopCompanionURL(1), 2_145_978, "3432ed0bd0f24614ad81713499b45c233ffea56eb8ad5fc6b5b1434f512b1f38")
        case .snowDancer:
            (desktopCompanionURL(1), 1_477_067, "69f17c6364ac61779110285204888983684c455d35991258ff5866a872565e5f")
        case .radium:
            (Self.wiiiiiURL("Radium"), 16_874_563, "53ba7779e455c5b1a9d20dab62f0aa756c880359a3caa2977f035a83516d434b")
        case .puer:
            (Self.wiiiiiURL("Puer"), 21_033_486, "36dd002c4b8d8e7561c4e3e98b2b7ae25cb74b0102a5383223fe4b684fd6a910")
        case .tml:
            (psd2LiveURL, 9_718_929, "f6c98e308e4419d58328e0ced5b703b4ee0e790424ae503f2b0d6d5ad7620a66")
        case .starLan:
            (psd2LiveURL, 97_431_002, "9485008ffd52c165dbdcf6ec8dd035d882bbd0dfdc54404c65bf3230453b52fe")
        case .mio:
            (psd2LiveURL, 86_393_193, "ce09667ec781f05df5ff9a41451299f6090d5b0ab207d1c575ae2f8a7be84390")
        case .bird:
            (spriteURL, 1_311_728, "0e0d7f867761950370e242aa3de70453de257e0802b59dde0e6c3881ad9d30ac")
        case .neko:
            (spriteURL, 2_372_210, "b7a113e8d80a072d63703d87dc720e0db4cb4fa27fe62f5716ea705c719d1138")
        case .longNiang:
            (spriteURL, 2_591_682, "080fc5254e0fa735f41488bee9416779d07403c04d9306d5d03f8e8d15f86222")
        case .starry:
            (spriteURL, 395_630, "ee3fe03cc3052af2d3cff164d13b10d763b2415e3030f2cce23aa84940e73656")
        case .whale:
            (spriteURL, 1_544_154, "6c2c26ebaf920d69403da90c7fe844ce64cd2984f5bf7f3bd677b07e5a3914df")
        case .refined:
            (spriteURL, 2_186_206, "110bd4f63f01997bc5aa236b34009a0a0355f92057805b93fa8619cf91023234")
        case .deepChan:
            (spriteURL, 3_044_254, "970c4bd4d460c407f0a27ac094e669971b751916aedc22d6811589c359d6c011")
        case .doro:
            (spriteURL, 12_113_258, "6d483a2c16c5a9cef0f272ff8a027c038cbecf25a687ae1eff1b9581e5f93d1d")
        case .miku:
            (spriteURL, 3_978_019, "299d3d98fbf96035d0bd3f9c3a797afc564f170fe3aab4dffc4c1b5b69ed018f")
        case .jyn:
            (spriteURL, 13_831_594, "e7780017a5c044959726fa992d37856586b1566acd472df71b01dc4a76ae2e4a")
        case .jynFoxtail:
            (spriteURL, 4_631_857, "3ef4031300a3ad0d3f58c832e02e5e350b4814910620495b2e04097bbdb7a2a5")
        case .jynLoli:
            (spriteURL, 29_996_236, "1cf22fa87e4aad6c7b8747d37dbd1cb61fef20cff4b682e79a59c7146792ee75")
        }
    }

    static let spriteRevision = "8c8e17d6f81b02f93c254e7da8a38c9489c5d105"

    private func desktopCompanionURL(_ version: Int) -> URL {
        URL(string: "https://github.com/xShiroeNguyenx/desktop-companion/releases/download/models/\(directory)-\(version).zip")!
    }

    private var psd2LiveURL: URL {
        let version = switch self {
        case .mio, .inori: 2
        case .dsGirl: 3
        default: 1
        }
        return URL(string: "https://github.com/tsunehimatoi/psd2live-examples/releases/download/assets-v\(version)/\(directory)-1.0.0.zip")!
    }

    var spritePreviewURL: URL {
        if isFrames { return spriteURL.deletingLastPathComponent().appending(path: frameFiles[1]) }
        // The upstream Starry Doll GIF has opaque blocks around the silhouette.
        return self == .starry ? spriteURL : spriteURL.deletingLastPathComponent().appending(path: "previews/idle.gif")
    }

    private var spriteURL: URL {
        URL(string: "https://raw.githubusercontent.com/zhu1090093659/dsh-pet/\(Self.spriteRevision)/assets/\(directory)/\(entryPath)")!
    }

    // Install only tracks used by the desktop companion. The file order also defines the package digest.
    var frameFiles: [String] {
        func numbered(_ track: String, _ count: Int, _ stem: String? = nil) -> [String] {
            (0..<count).map { i in
                let path = "thumb/\(track)/"
                switch self {
                case .miku: return path + "miku-pet-\(stem ?? track)\(i + 1).webp"
                case .doro: return path + "\(track)-\(i + 1)_42.webp"
                case .jyn: return path + "jyn-\(track)-\(i + 1)_40.webp"
                case .jynFoxtail: return "frames/\(track)/" + String(format: "f_%03d_120.webp", i)
                default: return path + String(format: "f_%03d_40.webp", i)
                }
            }
        }
        switch self {
        case .doro:
            return [entryPath] + numbered("idle", 73) + numbered("work", 77) + numbered("tongue", 73) + numbered("move", 73)
        case .miku:
            return [entryPath] + numbered("idle", 4, "stop") + numbered("work", 6, "working")
                + numbered("happy", 3) + numbered("shy", 3) + numbered("drag", 7, "move")
        case .jyn:
            return [entryPath] + numbered("idle", 78) + numbered("work", 70) + numbered("shy", 73)
        case .jynFoxtail:
            return [entryPath] + ["idle", "work", "heart", "tease"].flatMap { numbered($0, 25) }
        case .jynLoli:
            return [entryPath] + ["idle", "work", "dance-sway", "scratch-head"].flatMap { numbered($0, 72) }
        default: return []
        }
    }

    private static func wiiiiiURL(_ model: String) -> URL {
        URL(string: "https://github.com/alexup71rus/WIIIII/releases/download/v1.0.0/WIIIII-\(model)-v1.zip")!
    }
}
