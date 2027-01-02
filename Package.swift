// swift-tools-version: 5.10
import PackageDescription
import Foundation

let kiwix = Context.packageDirectory + "/Vendor/CoreKiwix.xcframework/macos-arm64_x86_64"
let sdk = ProcessInfo.processInfo.environment["SDKROOT"] ?? "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
let xml = sdk + "/usr/include/libxml2"
let search = Context.packageDirectory + "/Vendor/NoikosSearch/macosx"
let searchEnabled = FileManager.default.fileExists(atPath: search + "/NoikosSearchKit.swiftmodule")
// Inspect the header that ships with this binary. A marker from a previous
// build can survive switching back to the currently published search kit.
let searchHeader = try? String(contentsOfFile: search + "/noikos_search.h", encoding: .utf8)
let hasDocuments = searchEnabled && searchHeader?.contains("noikos_document_index_run(") == true
let hasSearchUSB = searchEnabled && searchHeader?.contains("#define NOIKOS_SEARCH_USB_SYNC 1") == true
let searchSwift: [SwiftSetting] = (searchEnabled ? [.unsafeFlags(["-I", search])] : []) +
    (hasDocuments ? [.define("NOIKOS_DOCUMENT_INDEX")] : []) +
    (hasSearchUSB ? [.define("NOIKOS_SEARCH_USB_SYNC")] : [])
let searchLink: [LinkerSetting] = searchEnabled
    ? [.unsafeFlags(["-L", search, "-lNoikosSearchKit", "-lnoikos_search"]), .linkedLibrary("sqlite3")] : []
let package = Package(
    name: "NoikosDesktop",
    platforms: [.macOS("15.0")],
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.21"),
        .package(url: "https://github.com/huggingface/swift-jinja.git", exact: "3.5.1")
    ],
    targets: [
        .target(name: "PurismCore", path: "PurismCore", exclude: ["LICENSE.txt"]),
        .binaryTarget(name: "llama", path: "Vendor/llama.xcframework"),
        .target(name: "TokenizerBridge", dependencies: ["llama"], path: "TokenizerBridge"),
        .executableTarget(
            name: "ChatTemplateRenderer",
            dependencies: [.product(name: "Jinja", package: "swift-jinja")],
            path: "ChatTemplateRenderer"
        ),
        .target(
            name: "KiwixBridge", path: "Bridge",
            cxxSettings: [.unsafeFlags(["-I", kiwix + "/Headers", "-I", xml, "-fobjc-arc"])],
            linkerSettings: [.unsafeFlags([kiwix + "/merged.a"]), .linkedLibrary("xml2"), .linkedLibrary("z")]
        ),
        .executableTarget(
            name: "NoikosDesktop", dependencies: ["llama", "TokenizerBridge", "PurismCore", "KiwixBridge", "ZIPFoundation"],
            path: "Sources",
            swiftSettings: [.define("NOIKOS_DESKTOP"), .unsafeFlags(["-Xcc", "-I" + xml])] + searchSwift,
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])] + searchLink
        ),
        .testTarget(name: "DesktopTests", dependencies: ["NoikosDesktop", "ChatTemplateRenderer"], path: "Tests", resources: [.copy("MCPHTTPFixture.py")],
                    swiftSettings: [.unsafeFlags(["-Xcc", "-I" + xml])] + searchSwift, linkerSettings: searchLink)
    ],
    cxxLanguageStandard: .cxx17
)
