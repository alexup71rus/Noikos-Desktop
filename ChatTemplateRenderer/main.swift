import Darwin
import Foundation
import Jinja

// Model-supplied templates run outside the UI and inference process. No files,
// application environment, or model weights are needed to format a conversation.
private struct Request: Decodable {
    let source: String
    let contexts: [[String: Value]]
}

private func run() throws {
    let data = try FileHandle.standardInput.readToEnd() ?? Data()
    let request = try JSONDecoder().decode(Request.self, from: data)
    let template = try Template(request.source, with: .init(lstripBlocks: true, trimBlocks: true))
    var outputs = [String?]()
    for context in request.contexts {
        // A template can reject individual roles with raise_exception.
        let result = try? template.render(context)
        guard (result?.utf8.count ?? 0) <= 1_048_576 else { exit(2) }
        outputs.append(result)
    }
    try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(outputs))
}

signal(SIGALRM, SIG_DFL)
alarm(3)
let monitor = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
monitor.schedule(deadline: .now(), repeating: .milliseconds(20))
monitor.setEventHandler {
    var usage = rusage()
    if getrusage(RUSAGE_SELF, &usage) == 0, usage.ru_maxrss > 256 * 1024 * 1024 { exit(2) }
}
monitor.resume()
do { try run() } catch { exit(1) }
