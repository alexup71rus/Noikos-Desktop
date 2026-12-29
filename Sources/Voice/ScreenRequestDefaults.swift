import Foundation

struct ScreenRequestDefaults: Decodable {
    static let current: Self = {
        let config = DefaultResources.load(Self.self, "ScreenViewing")
        precondition(!config.look.neverCapture.isEmpty && config.look.neverCapture.allSatisfy {
            !$0.isEmpty && (try? NSRegularExpression(pattern: $0)) != nil
        }, "Invalid screen exclusions in ScreenViewing.json")
        return config
    }()

    struct Settings: Decodable {
        let enabled: Bool
        let scope: ScreenScope
    }

    struct Context: Decodable {
        let display, window, available, chat: String
        let off, permission, noVision, transport, unavailable, voiceOff, otherProvider, unconfirmed: String
        let liveAvailable, liveOff: String

        func area(_ scope: ScreenScope) -> String { scope == .display ? display : window }
    }

    struct Look: Decodable {
        let roleLimit, contextLimit: Int
        let system: [String]
        let attachedFrame, toolSummary: String
        let recognizedTextLabel, recognizedTextInstruction: String
        let recognizedTextTimeoutSeconds: Double
        let toolInstruction: String
        let unavailableInstruction: String
        let standaloneVerification: String
        let neverCapture: [String]
        let followUp: String
        let followUpSeconds: TimeInterval
        let localTemperature: Float
        let outputLimit: Int
    }

    struct Classifier: Decodable {
        let timeoutSeconds: Double
        let contextLimit, outputLimit: Int
    }

    let settings: Settings
    let context: Context
    let look: Look
    let classifier: Classifier
}
