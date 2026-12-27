import Foundation

enum CompanionModelPack: String, CaseIterable, Identifiable, Sendable {
    case radium, puer, tml, bird, neko

    var id: String { rawValue }

    var name: String {
        switch self {
        case .radium: "Radium Holly"
        case .puer: "Puer in catenis"
        case .tml: "TML"
        case .bird: "Синегорлая щурка"
        case .neko: "OUO Neko"
        }
    }

    var spriteRows: Int? {
        switch self {
        case .radium, .puer, .tml: nil
        case .bird: 9
        case .neko: 11
        }
    }

    var directory: String {
        switch self {
        case .radium: "Radium"
        case .puer: "Puer"
        case .tml: "tml"
        case .bird: "blue-throated-bee-eater"
        case .neko: "ouo-neko"
        }
    }

    var entryPath: String {
        switch self {
        case .radium: "atomholly.model3.json"
        case .puer: "Puerincatenis.model3.json"
        case .tml: "moc3-cmo3-output/tml.model3.json"
        case .bird, .neko: "spritesheet.webp"
        }
    }

    var author: String {
        switch self {
        case .radium, .puer: "puercatena"
        case .tml: "Участники PSD2Live"
        case .bird: "dsh-web"
        case .neko: "Pessimist0906"
        }
    }

    var source: URL {
        switch self {
        case .radium: URL(string: "https://puercatena.itch.io/radium-model")!
        case .puer: URL(string: "https://puercatena.itch.io/puer-in-catenis")!
        case .tml: URL(string: "https://github.com/tsunehimatoi/psd2live-examples/tree/4b10fae83cb6a0384968d3a028db147c4c57faad/cases/tml")!
        case .bird, .neko: URL(string: "https://github.com/zhu1090093659/dsh-pet/blob/\(Self.spriteRevision)/assets/\(directory)/pet.json")!
        }
    }

    var download: (url: URL, bytes: Int, sha256: String) {
        switch self {
        case .radium:
            (Self.wiiiiiURL("Radium"), 16_874_563, "53ba7779e455c5b1a9d20dab62f0aa756c880359a3caa2977f035a83516d434b")
        case .puer:
            (Self.wiiiiiURL("Puer"), 21_033_486, "36dd002c4b8d8e7561c4e3e98b2b7ae25cb74b0102a5383223fe4b684fd6a910")
        case .tml:
            (URL(string: "https://github.com/tsunehimatoi/psd2live-examples/releases/download/assets-v1/tml-1.0.0.zip")!,
             9_718_929, "f6c98e308e4419d58328e0ced5b703b4ee0e790424ae503f2b0d6d5ad7620a66")
        case .bird:
            (spriteURL, 1_311_728, "0e0d7f867761950370e242aa3de70453de257e0802b59dde0e6c3881ad9d30ac")
        case .neko:
            (spriteURL, 2_372_210, "b7a113e8d80a072d63703d87dc720e0db4cb4fa27fe62f5716ea705c719d1138")
        }
    }

    private static let spriteRevision = "8c8e17d6f81b02f93c254e7da8a38c9489c5d105"

    private var spriteURL: URL {
        URL(string: "https://raw.githubusercontent.com/zhu1090093659/dsh-pet/\(Self.spriteRevision)/assets/\(directory)/spritesheet.webp")!
    }

    private static func wiiiiiURL(_ model: String) -> URL {
        URL(string: "https://github.com/alexup71rus/WIIIII/releases/download/v1.0.0/WIIIII-\(model)-v1.zip")!
    }
}
