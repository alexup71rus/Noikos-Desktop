import Combine
import Foundation

/// A Live connection has a different destination from the selected chat model.
/// A chat permission, including permission for automatic comments, cannot grant this access.
@MainActor
final class GPTLiveScreenSettings: ObservableObject {
    private static let key = "dialogue.live.screenEnabled"
    private let defaults: UserDefaults
    private let environment: ScreenCommentary.Environment
    private var generation = UUID()

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            generation = UUID()
            defaults.set(enabled, forKey: Self.key)
        }
    }

    var hasAccess: Bool { environment.authorized() }

    init(defaults: UserDefaults, environment: ScreenCommentary.Environment) {
        self.defaults = defaults
        self.environment = environment
        enabled = defaults.object(forKey: Self.key) as? Bool ?? GPTLiveScreenInstructions.shared.enabledByDefault
    }

    func session(key: String, verify: @escaping GPTLiveScreenAccess.Verify = GPTLiveScreenAccess.verify) -> GPTLiveScreenAccess? {
        guard enabled, hasAccess, !key.isEmpty else { return nil }
        return GPTLiveScreenAccess(isEnabled: { [weak self, generation] in
            guard let self else { return false }
            return self.generation == generation && self.enabled && self.hasAccess
        }, prepare: environment.prepare, verify: { try await verify($0, key) })
    }
}

/// Scoped to one socket. A function call alone cannot grant permission. The verifier
/// receives only the current transcript and has no access to the display or to tools.
@MainActor
struct GPTLiveScreenAccess {
    typealias Verify = @MainActor (String, String) async throws -> Bool
    let isEnabled: @MainActor () -> Bool
    let prepare: @MainActor (ScreenScope) -> ScreenSnapshot.Capture
    let verify: @MainActor (String) async throws -> Bool

    func pin() -> ScreenSnapshot.Capture? { isEnabled() ? prepare(.display) : nil }

    func capture(_ utterance: String, using take: ScreenSnapshot.Capture) async -> ScreenSnapshot.Result? {
        guard !Task.isCancelled, isEnabled(), !utterance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        guard (try? await verify(utterance)) == true, !Task.isCancelled, isEnabled(),
              let frame = try? await take(.live), !Task.isCancelled, isEnabled(), frame.accessValid() else { return nil }
        return frame
    }

    nonisolated static func verificationRequest(_ utterance: String, key: String) throws -> URLRequest {
        let model = VoiceDefaults.shared.settings.live.backendModel
        var profile = CloudDiscovery.inferred(base: RemoteProfile().base, model: model)
        profile.reasoning = profile.briefReasoning
        var request = try OpenAIResponses.request(
            profile: profile, key: key, messages: [
                Turn(role: "system", text: GPTLiveScreenInstructions.shared.verification),
                Turn(role: "user", text: utterance)
            ],
            tools: [], options: LocalOptions(maxOutputTokens: ScreenCommentControl.decisionOutput)
        )
        request.timeoutInterval = ScreenCommentDefaults.current.classifier.timeoutSeconds
        return request
    }

    nonisolated static func verify(_ utterance: String, key: String) async throws -> Bool {
        let request = try verificationRequest(utterance, key: key)
        try Task.checkCancellation()
        let reply = try await RemoteEngine.send(request, configuration: .ephemeral, onText: { _ in })
        return reply.calls.isEmpty && ScreenCommentControl.requestsLook(reply.text)
    }
}
