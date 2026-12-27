import Foundation

enum CompanionModelPack: String, CaseIterable, Identifiable, Sendable {
    case radium, puer, tml, starLan, mio
    case bird, neko, longNiang, starry, whale, refined, deepChan

    var id: String { rawValue }

    var name: String {
        switch self {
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
        }
    }

    var spriteRows: Int? {
        switch self {
        case .radium, .puer, .tml, .starLan, .mio: nil
        case .bird, .starry, .whale, .refined, .deepChan: 9
        case .neko, .longNiang: 11
        }
    }

    var directory: String {
        switch self {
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
        }
    }

    var entryPath: String {
        switch self {
        case .radium: "atomholly.model3.json"
        case .puer: "Puerincatenis.model3.json"
        case .tml: "moc3-cmo3-output/tml.model3.json"
        case .starLan: "moc3-cmo3-output/star_lan.model3.json"
        case .mio: "export_cubism/kirishima_full_k1.model3.json"
        case .bird, .neko, .longNiang, .starry, .whale, .refined, .deepChan: "spritesheet.webp"
        }
    }

    var author: String {
        switch self {
        case .radium, .puer: "puercatena"
        case .tml, .starLan: "PSD2Live"
        case .mio: "grok bot"
        case .bird, .whale, .refined: "dsh-web"
        case .neko: "Pessimist0906"
        case .longNiang: "ZipZipPipe"
        case .starry: "Theater-ahyeon"
        case .deepChan: "Daizhdd"
        }
    }

    var source: URL {
        switch self {
        case .radium: URL(string: "https://puercatena.itch.io/radium-model")!
        case .puer: URL(string: "https://puercatena.itch.io/puer-in-catenis")!
        case .tml: URL(string: "https://github.com/tsunehimatoi/psd2live-examples/tree/4b10fae83cb6a0384968d3a028db147c4c57faad/cases/tml")!
        case .starLan, .mio: URL(string: "https://github.com/tsunehimatoi/psd2live-examples/tree/72fb12590d1290faeee57891f2112890ac5a8f7b/cases/\(directory)")!
        default: URL(string: "https://github.com/zhu1090093659/dsh-pet/blob/\(Self.spriteRevision)/assets/\(directory)/pet.json")!
        }
    }

    var download: (url: URL, bytes: Int, sha256: String) {
        switch self {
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
        }
    }

    static let spriteRevision = "8c8e17d6f81b02f93c254e7da8a38c9489c5d105"

    private var psd2LiveURL: URL {
        let version = self == .mio ? 2 : 1
        return URL(string: "https://github.com/tsunehimatoi/psd2live-examples/releases/download/assets-v\(version)/\(directory)-1.0.0.zip")!
    }

    var spritePreviewURL: URL {
        // The upstream Starry Doll GIF has opaque blocks around the silhouette.
        self == .starry ? spriteURL : spriteURL.deletingLastPathComponent().appending(path: "previews/idle.gif")
    }

    private var spriteURL: URL {
        URL(string: "https://raw.githubusercontent.com/zhu1090093659/dsh-pet/\(Self.spriteRevision)/assets/\(directory)/spritesheet.webp")!
    }

    private static func wiiiiiURL(_ model: String) -> URL {
        URL(string: "https://github.com/alexup71rus/WIIIII/releases/download/v1.0.0/WIIIII-\(model)-v1.zip")!
    }
}
