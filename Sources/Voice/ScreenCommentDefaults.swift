import Foundation

struct ScreenCommentDefaults: Decodable {
    static let current = DefaultResources.load(Self.self, "ScreenComments")

    struct Settings: Decodable {
        let enabled: Bool
        let requestScope, automaticScope: ScreenScope
        let intervalFloor, intervalCeiling, intervalStep, promptLimit: Int
        let minimumIntervalSeconds: Int
        let maximumIntervalSeconds: Int
        let prompt: String
        let previousPrompt: String
    }

    struct Automatic: Decodable {
        let timeoutSeconds: Double
        let contextLimit, outputLimit: Int
        let localTemperature: Float
        let timeoutStatus: String
        let taskWithoutHistory: String
        let taskWithHistory: String
        let system: [String]
        let inputWithoutHistory: String
        let inputWithHistory: String
    }

    struct Context: Decodable {
        let display, window, available, automatic, paused, chat: String
        let off, permission, noVision, transport, unavailable, voiceOff, otherProvider, unconfirmed: String
        let liveAvailable, liveOff: String

        func area(_ scope: ScreenScope) -> String { scope == .display ? display : window }
    }

    struct Look: Decodable {
        let system: [String]
        let inputWithHistory: String
        let toolSummary: String
        let toolInstruction: String
        let unavailableInstruction: String
        let verificationInstruction, standaloneVerification: String
        let localTemperature: Float
        let outputLimit, verificationOutput: Int
    }

    struct History: Decodable {
        let marker, screenComment: String
        let exchange, inspection: String
    }

    struct Classifier: Decodable {
        let timeoutSeconds: Double
        let defaultPauseMinutes: Int
        let contextLimit: Int
        let outputLimit: Int
        let system: [String]
        let pausedState: String
        let activeState: String
        let screenCommentEvent: String
        let inputWithoutHistory: String
        let inputWithHistory: String
    }

    let settings: Settings
    let context: Context
    let automatic: Automatic
    let look: Look
    let history: History
    let classifier: Classifier
}
