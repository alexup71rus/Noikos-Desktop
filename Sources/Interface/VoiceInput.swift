import Combine
import Foundation

/// Dictation is a separate, explicit action. Only this object writes partial text to the editor.
@MainActor
final class VoiceInput: ObservableObject {
    @Published private(set) var listening = false
    private var input: (any DialogueInput)?
    private let makeInput: (VoiceRecognizer) -> any DialogueInput
    private var generation = UUID()
    private var ready = false

    init(makeInput: (@MainActor (VoiceRecognizer) -> any DialogueInput)? = nil) {
        self.makeInput = makeInput ?? { engine in
            switch engine {
            case .system: return SystemSpeechInput(dictating: true)
            case .tinyASR: return TinyASRInput()
            case .gigaAM: return GigaAMFiles().makeInput()
            }
        }
    }

    func toggle(in workspace: DesktopWorkspace, recognizer: VoiceRecognizer, language: String, microphoneUID: String) {
        if listening { finish(); return }
        guard !workspace.blocked else { return }
        let input = makeInput(recognizer)
        self.input = input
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
                if generation == id { ready = true }
            } catch {
                guard generation == id else { return }
                stop()
                workspace.message = error.localizedDescription
            }
        }
    }

    // The button commits buffered speech. Switching chat or cancelling must discard it.
    func finish() {
        guard ready else { stop(); return }
        input?.finish()
    }

    func stop() {
        generation = UUID()
        ready = false
        input?.stop()
        input = nil
        listening = false
    }
}
