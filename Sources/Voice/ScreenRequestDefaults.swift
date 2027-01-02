import Foundation

struct ScreenRequestDefaults: Decodable {
    static let current: Self = {
        let config = DefaultResources.load(Self.self, "ScreenViewing")
        let reference = config.look.reference
        let patterns = [reference.display, reference.visualContext, reference.observation, reference.shortReply,
                        reference.quotation, reference.decline, reference.otherSource, reference.externalSource] + config.look.neverCapture
        precondition(!config.look.neverCapture.isEmpty && patterns.allSatisfy {
            !$0.isEmpty && (try? NSRegularExpression(pattern: $0)) != nil
        }, "Invalid screen exclusions in ScreenViewing.json")
        let intervals = config.comments.intervalSteps
        precondition(config.comments.unansweredLimit > 0 && config.comments.skipLimit > 0 &&
            config.comments.maximumAttempts > 0 && config.comments.errorRetrySeconds > 0 &&
            intervals.count >= 2 && intervals.allSatisfy { $0 > 0 } &&
            zip(intervals, intervals.dropFirst()).allSatisfy { $0 < $1 } &&
            intervals.contains(config.comments.minimumIntervalSeconds) &&
            intervals.contains(config.comments.maximumIntervalSeconds) &&
            config.comments.minimumIntervalSeconds <= config.comments.maximumIntervalSeconds,
            "Invalid comment intervals in ScreenViewing.json")
        return config
    }()

    struct Settings: Decodable {
        let enabled: Bool
        let scope: ScreenScope
    }

    struct Comments: Decodable {
        let prompt, request, dialogueRequest, focusedDialogueRequest: String
        let system: [String]
        let promptLimit, outputLimit: Int
        let minimumIntervalSeconds, maximumIntervalSeconds: Int
        let intervalSteps: [Int]
        let unansweredLimit, skipLimit, maximumAttempts, errorRetrySeconds, idleSeconds, timeoutSeconds: Int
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
        let alongsideInstruction: String
        let attachedFrame, toolSummary: String
        let recognizedTextLabel, recognizedTextInstruction: String
        let recognizedTextTimeoutSeconds: Double
        let toolInstruction: String
        let unavailableInstruction: String
        let standaloneVerification: String
        struct Reference: Decodable {
            let display, visualContext, observation, otherSource, externalSource, decline, shortReply, quotation: String
        }
        let reference: Reference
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
    let comments: Comments
    let context: Context
    let look: Look
    let classifier: Classifier
}
