import Foundation

struct ScreenCommentDefaults: Decodable {
    static let current: Self = {
        let config = DefaultResources.load(Self.self, "ScreenComments")
        precondition(Classifier.durationRange.contains(config.classifier.defaultPauseMinutes))
        let events = config.automatic.events
        precondition(Set(events.map(\.id)).count == events.count &&
                     events.contains { $0.speak } && events.contains { !$0.speak } &&
                     events.allSatisfy { !$0.id.isEmpty && $0.id.allSatisfy(\.isLetter) && !$0.when.isEmpty },
                     "Invalid observation events in ScreenComments.json")
        precondition(!config.look.neverCapture.isEmpty && config.look.neverCapture.allSatisfy {
            !$0.isEmpty && (try? NSRegularExpression(pattern: $0)) != nil
        }, "Invalid screen exclusions in ScreenComments.json")
        return config
    }()

    struct Settings: Decodable {
        let enabled: Bool
        let scope: ScreenScope
        let intervalFloor, intervalCeiling, intervalStep, promptLimit: Int
        let minimumIntervalSeconds: Int
        let maximumIntervalSeconds: Int
        let prompt: String
        let previousPrompt: String
    }

    struct Automatic: Decodable {
        struct Event: Decodable {
            let id, when: String
            let speak: Bool

            var instruction: String {
                let fields = speak ? #","detail":"…","comment":"…""# : ""
                return #"\#(when) {"event":"\#(id)"\#(fields)}"#
            }
        }

        let timeoutSeconds: Double
        let idlePauseSeconds: Double
        let contextLimit, outputLimit: Int
        let localTemperature: Float
        let timeoutStatus: String
        let events: [Event]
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
        let attachedFrame, toolSummary: String
        let recognizedTextLabel, recognizedTextInstruction: String
        let recognizedTextTimeoutSeconds: Double
        let toolInstruction: String
        let unavailableInstruction: String
        let verificationInstruction, standaloneVerification: String
        let neverCapture: [String]
        let followUp: String
        let followUpSeconds: TimeInterval
        let localTemperature: Float
        let outputLimit, verificationOutput: Int
    }

    struct History: Decodable {
        let marker, screenComment, controlEvent: String
        let exchange, inspection: String
    }

    struct Classifier: Decodable {
        let timeoutSeconds: Double
        let defaultPauseMinutes: Int
        let contextLimit: Int
        let outputLimit: Int
        let system, controls: [String]
        let pausedState: String
        let activeState: String
        let screenCommentEvent, inspectionEvent, pauseEvent, resumeEvent: String

        static let durationRange = 1...1440
        var controlInstructions: String {
            DefaultResources.render(controls.joined(separator: "\n"), [
                "maxMinutes": String(Self.durationRange.upperBound), "defaultMinutes": String(defaultPauseMinutes)
            ])
        }
        var instructions: String {
            DefaultResources.render(system.joined(separator: "\n"), ["controls": controlInstructions])
        }

        func controlEvent(minutes: Int) -> String {
            minutes == 0 ? resumeEvent : DefaultResources.render(pauseEvent, ["minutes": String(minutes)])
        }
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
