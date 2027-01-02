import Foundation

struct GPTLiveScreenInstructions: Decodable {
    static let shared = DefaultResources.load(Self.self, "GPTLiveScreen")
    static let toolName = "inspect_current_screen"

    let enabledByDefault: Bool
    let enabled: String
    let disabled: String
    let backend: String
    let toolDescription: String
    let verification: String

    var tool: [String: Any] {
        [
            "type": "function",
            "name": Self.toolName,
            "description": toolDescription,
            "strict": true,
            "parameters": [
                "type": "object",
                "properties": [String: Any](),
                "required": [String](),
                "additionalProperties": false,
            ],
        ]
    }
}

/// Binds delegated actions to the current user turn. Screen inspection also
/// uses the matched transcript for its separate consent check.
struct GPTLiveToolProgress {
    enum ReminderAction: Equatable {
        case add(arguments: String)
        case undo
    }

    struct Call {
        enum Kind {
            case screen
            case reminder(ReminderAction)
            case unavailable
        }

        let id: String
        let kind: Kind
    }

    struct Round {
        let delegationID: String
        let responseID: String
        let calls: [Call]
        let currentUtterance: String?
        let target: ScreenSnapshot.Capture?

        var reminder: (id: String, action: ReminderAction)? {
            guard currentUtterance != nil, calls.count == 1, let call = calls.first,
                  case .reminder(let action) = call.kind else { return nil }
            return (call.id, action)
        }

        func commands(jpeg: Data? = nil, reminderResult: String? = nil) -> [[String: Any]] {
            let frame = jpeg.flatMap { bytes -> String? in
                guard bytes.count <= ScreenCaptureDefaults.current.liveMaximumJPEGBytes, bytes.starts(with: [0xff, 0xd8, 0xff]),
                      bytes.suffix(2).elementsEqual([0xff, 0xd9]) else { return nil }
                return "data:image/jpeg;base64," + bytes.base64EncodedString()
            }
            var items: [[String: Any]] = calls.map { call in
                let output: Any
                if currentUtterance != nil, calls.count == 1, case .screen = call.kind, let frame {
                    output = [
                        ["type": "input_text", "text": #"{"status":"captured"}"#],
                        ["type": "input_image", "image_url": frame, "detail": "auto"],
                    ]
                } else if reminder?.id == call.id, let reminderResult {
                    output = reminderResult
                } else {
                    output = #"{"status":"unavailable"}"#
                }
                return [
                    "type": "response.item.create",
                    "item": ["type": "function_call_output", "call_id": call.id, "output": output],
                ]
            }
            items.append(["type": "response.create"])
            return items
        }
    }

    enum Action {
        case pass
        case hold
        case run(Round)
    }

    private struct Input {
        let start: Int
        var end: Int
        var receivedAt: TimeInterval
        var text: String
    }

    private struct Delegation {
        var responseID: String?
        var completedIDs = Set<String>()
        var callIDs = Set<String>()
        var calls: [Call] = []
        var awaitingResult = false
        var utterance: String?
        var target: ScreenSnapshot.Capture?
        var searchedWeb = false
        var attemptedScreen = false
    }

    private let screenEnabled: Bool
    private let reminderEnabled: Bool
    private let undoEnabled: Bool
    private var seenReminderIDs = Set<String>()
    private var reminderCreatedOnTurn: Int?
    private var userTurn = 0
    private var inputTurnOpen = false
    private var lastUserEnd = 0

    init(screenEnabled: Bool, reminderEnabled: Bool, undoEnabled: Bool = false) {
        self.screenEnabled = screenEnabled
        self.reminderEnabled = reminderEnabled
        self.undoEnabled = reminderEnabled && undoEnabled
    }

    private var input: Input?
    private var heldTarget: ScreenSnapshot.Capture?

    mutating func pinHeldTarget(_ capture: ScreenSnapshot.Capture?) {
        heldTarget = capture
    }

    private var transcriptFloor = 0
    private var ambiguousInput = false
    private var active: [String: Delegation] = [:]
    private var seenDelegations = Set<String>()

    mutating func receive(_ notice: GPTLiveServerEvent, now: TimeInterval,
                          display: () -> ScreenSnapshot.Capture? = { nil }) -> Action {
        switch notice.type {
        case "session.input_transcript.delta":
            receiveInput(notice, now: now)
        case "session.output_transcript.delta":
            if active.isEmpty, let end = notice.end_ms {
                if end >= lastUserEnd { inputTurnOpen = false }
                resetInput(through: end)
            }
        case "session.delegation.created":
            receiveDelegation(notice, now: now, display: display)
        case "session.delegation.cancelled", "session.delegation.failed":
            if let id = notice.delegation_id ?? notice.delegation?.id {
                active.removeValue(forKey: id)
            }
        case "session.output_audio.interrupted":
            invalidateUtterances()
            resetInput(through: notice.offset_ms ?? 0)
        case "response.event":
            if let id = notice.delegation_id, let event = notice.event {
                return receiveResponse(id: id, event: event)
            }
        default:
            break
        }
        return .pass
    }

    func awaitsResult(for round: Round) -> Bool {
        guard let delegation = active[round.delegationID] else { return false }
        return delegation.awaitingResult && delegation.responseID == round.responseID
    }

    func permitsFrame(for round: Round) -> Bool {
        guard permitsAction(for: round), round.calls.count == 1, let call = round.calls.first,
              case .screen = call.kind else { return false }
        return true
    }

    func permitsReminder(for round: Round) -> Bool {
        permitsAction(for: round) && round.reminder != nil && active[round.delegationID]?.attemptedScreen == false
    }

    mutating func recordReminderAddResult(_ output: String, for round: Round) {
        guard undoEnabled, permitsReminder(for: round), case .add? = round.reminder?.action,
              let receipt = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let id = receipt["id"] as? String, !id.isEmpty,
              let target = receipt["target"] as? String, !target.isEmpty, receipt["error"] == nil else { return }
        reminderCreatedOnTurn = userTurn
    }

    mutating func consumeReminderUndo(for round: Round) -> Bool {
        guard canUndo, permitsReminder(for: round), round.reminder?.action == .undo else { return false }
        reminderCreatedOnTurn = nil
        return true
    }

    private var canUndo: Bool {
        guard let reminderCreatedOnTurn else { return false }
        return (1...ReminderSkillTools.undoWindow).contains(userTurn - reminderCreatedOnTurn)
    }

    private func permitsAction(for round: Round) -> Bool {
        active.count == 1 && awaitsResult(for: round) && active[round.delegationID]?.utterance != nil
            && round.currentUtterance != nil
    }

    mutating func sentResult(for round: Round) {
        guard awaitsResult(for: round) else { return }
        active[round.delegationID]?.awaitingResult = false
        active[round.delegationID]?.responseID = nil
        active[round.delegationID]?.calls.removeAll()
        active[round.delegationID]?.utterance = nil
    }

    private mutating func resetInput(through offset: Int) {
        transcriptFloor = max(transcriptFloor, input?.end ?? 0, offset)
        input = nil
        ambiguousInput = false
        heldTarget = nil
    }

    private mutating func invalidateUtterances() {
        for id in Array(active.keys) { active[id]?.utterance = nil }
    }

    private mutating func receiveInput(_ notice: GPTLiveServerEvent, now: TimeInterval) {
        guard let delta = notice.delta, !delta.isEmpty else { return }
        guard let start = notice.start_ms, let end = notice.end_ms, start >= 0, end > start else {
            ambiguousInput = true
            invalidateUtterances()
            return
        }
        if end > max(lastUserEnd, transcriptFloor) {
            // Fragmentation is independent of the next conversation turn.
            if !inputTurnOpen {
                userTurn += 1
                inputTurnOpen = true
            }
            lastUserEnd = end
        }
        if !active.isEmpty {
            invalidateUtterances()
            resetInput(through: end)
            return
        }
        guard end > transcriptFloor else { return }
        guard !ambiguousInput, start >= (input?.end ?? transcriptFloor),
              input.map({ start - $0.end <= 1_000 }) ?? true else {
            // A long gap without a server turn boundary is ambiguous. Do not
            // turn its trailing fragment into a standalone authorization.
            ambiguousInput = true
            return
        }
        var candidate = input ?? Input(start: start, end: end, receivedAt: now, text: "")
        guard end - candidate.start <= 20_000, candidate.text.utf8.count + delta.utf8.count <= 2_000 else {
            ambiguousInput = true
            return
        }
        candidate.text += delta
        candidate.end = end
        candidate.receivedAt = now
        input = candidate
    }

    private mutating func receiveDelegation(_ notice: GPTLiveServerEvent, now: TimeInterval,
                                            display: () -> ScreenSnapshot.Capture?) {
        guard let delegation = notice.delegation, delegation.target == "responses", !delegation.id.isEmpty,
              seenDelegations.insert(delegation.id).inserted else { return }

        var utterance: String?
        if active.isEmpty, !ambiguousInput, let input, let offset = notice.offset_ms,
           offset >= input.end, offset - input.end <= 2_500, now - input.receivedAt <= 3 {
            let trimmed = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { utterance = trimmed }
        }
        // During push-to-talk the user may move the pointer while queued audio
        // is sent. Pin at release there, or on first delegation for open-mic Live.
        let target = !screenEnabled || utterance == nil ? nil : (heldTarget ?? display())
        invalidateUtterances()
        inputTurnOpen = false
        resetInput(through: notice.offset_ms ?? 0)
        active[delegation.id] = Delegation(responseID: delegation.response_id, utterance: utterance, target: target)
    }

    private mutating func receiveResponse(id: String, event: GPTLiveServerEvent.ResponseEvent) -> Action {
        guard var delegation = active[id] else { return .pass }
        let responseID = event.response_id ?? event.response?.id
        if let responseID, let current = delegation.responseID, responseID != current {
            return .hold
        }

        // A hosted search is visible as progress and in the output.
        let output = event.response?.output ?? []
        if event.type.hasPrefix("response.web_search_call.") || event.item?.type == "web_search_call"
            || output.contains(where: { $0.type == "web_search_call" }) {
            delegation.searchedWeb = true
            delegation.utterance = nil
        }
        let screenTool = GPTLiveScreenInstructions.toolName
        if event.item?.name == screenTool || output.contains(where: { $0.name == screenTool }) {
            delegation.attemptedScreen = true
        }

        switch event.type {
        case "response.created":
            if let responseID = event.response?.id, !responseID.isEmpty, delegation.responseID == nil,
               !delegation.completedIDs.contains(responseID) {
                delegation.responseID = responseID
            }
        case "response.output_item.done":
            if let responseID = delegation.responseID, !responseID.isEmpty, !delegation.awaitingResult,
               event.response_id == nil || event.response_id == responseID,
               let item = event.item, item.type == "function_call", let callID = item.call_id, !callID.isEmpty,
               delegation.callIDs.insert(callID).inserted {
                let isReminder = (reminderEnabled && item.name == ReminderSkillTools.addDefinition.spec.name)
                    || (undoEnabled && item.name == ReminderSkillTools.undoName)
                let kind = isReminder && !seenReminderIDs.insert(callID).inserted ? .unavailable : callKind(item)
                delegation.calls.append(Call(id: callID, kind: kind))
            }
        case "response.completed":
            if let responseID = event.response?.id {
                if delegation.completedIDs.contains(responseID) {
                    active[id] = delegation
                    return .hold
                }
                if let current = delegation.responseID, responseID != current { return .hold }
            }
            if !delegation.calls.isEmpty, let responseID = delegation.responseID, !delegation.awaitingResult,
               event.response?.id == responseID {
                delegation.completedIDs.insert(responseID)
                delegation.awaitingResult = true
                var utterance: String?
                if !delegation.searchedWeb, delegation.calls.count == 1, let call = delegation.calls.first,
                   let current = delegation.utterance {
                    switch call.kind {
                    case .screen:
                        utterance = current
                    case .reminder(let action):
                        if !delegation.attemptedScreen, action != .undo || canUndo,
                           event.response?.status == nil || event.response?.status == "completed",
                           output.allSatisfy({ $0.type != "function_call" || $0.call_id == call.id }) {
                            utterance = current
                        }
                    case .unavailable:
                        break
                    }
                }
                let round = Round(delegationID: id, responseID: responseID, calls: delegation.calls,
                                  currentUtterance: utterance, target: delegation.target)
                active[id] = delegation
                return .run(round)
            }
            active.removeValue(forKey: id)
            return .pass
        case "response.failed", "response.incomplete", "response.cancelled", "error":
            if let responseID = event.response?.id {
                // A failed pending function must invalidate the frame even after
                // its intermediate response.completed. Ignore errors from old rounds.
                if delegation.completedIDs.contains(responseID), !delegation.awaitingResult { return .hold }
                if let current = delegation.responseID, responseID != current { return .hold }
            }
            active.removeValue(forKey: id)
            return .pass
        default:
            break
        }
        active[id] = delegation
        return .pass
    }

    private func callKind(_ item: GPTLiveServerEvent.ResponseEvent.Item) -> Call.Kind {
        guard item.caller?.type != "program", let raw = item.arguments,
              let arguments = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            return .unavailable
        }
        if screenEnabled, item.name == GPTLiveScreenInstructions.toolName,
           item.status != "incomplete", arguments.isEmpty {
            return .screen
        }
        if reminderEnabled, item.name == ReminderSkillTools.addDefinition.spec.name, item.status == "completed" {
            return .reminder(.add(arguments: raw))
        }
        if undoEnabled, item.name == ReminderSkillTools.undoName, item.status == "completed", arguments.isEmpty {
            return .reminder(.undo)
        }
        return .unavailable
    }
}
