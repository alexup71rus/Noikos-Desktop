import Combine
import Foundation

/// Dictation is a separate, explicit action. Only this object writes partial text to the editor.
@MainActor
final class VoiceInput: ObservableObject {
    @Published private(set) var listening = false
    private let input = SystemSpeechInput(dictating: true)
    private var generation = UUID()

    func toggle(in workspace: DesktopWorkspace, language: String = "ru", microphoneUID: String = "") {
        if listening { stop(); return }
        guard !workspace.blocked else { return }
        let session = workspace.chat
        let prefix = session.draft.isEmpty || session.draft.last?.isWhitespace == true ? session.draft : session.draft + " "
        let id = UUID()
        generation = id
        input.microphoneUID = microphoneUID
        listening = true
        Task { [self, workspace] in
            guard generation == id else { return }
            do {
                try await input.start(language: language, automatic: false) { [weak self, weak workspace] event in
                    guard let self, self.generation == id, let workspace else { return }
                    guard workspace.chat === session, !session.busy else { self.stop(); return }
                    switch event {
                    case .level: return
                    case .partial(let text): session.draft = prefix + text; return
                    case .final(let text): if !text.isEmpty { session.draft = prefix + text }
                    case .failure(let message): workspace.message = message
                    }
                    self.stop()
                    workspace.focus += 1
                }
            } catch {
                guard generation == id else { return }
                stop()
                workspace.message = error.localizedDescription
            }
        }
    }

    func stop() {
        generation = UUID()
        input.stop()
        listening = false
    }
}
