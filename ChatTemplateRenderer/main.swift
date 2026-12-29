import Darwin
import Foundation
import Jinja

// Model-supplied templates run outside the UI and inference process. No files,
// application environment, or model weights are needed to format a conversation.
private struct Request: Decodable {
    let source: String
    let contexts: [[String: Value]]
}

private struct ServeResponse: Encodable {
    let outputs: [String?]?
    let error: String?
}

private let maxOutputBytes = 1_048_576
private let maxRequestBytes = 8_388_608

private func render(_ request: Request, cachedSource: inout String?, cachedTemplate: inout Template?) throws -> [String?] {
    let template: Template
    if cachedSource == request.source, let existing = cachedTemplate {
        template = existing
    } else {
        template = try Template(request.source, with: .init(lstripBlocks: true, trimBlocks: true))
        cachedSource = request.source
        cachedTemplate = template
    }
    var outputs = [String?]()
    outputs.reserveCapacity(request.contexts.count)
    for context in request.contexts {
        // A template can reject individual roles with raise_exception.
        let result = try? template.render(context)
        guard (result?.utf8.count ?? 0) <= maxOutputBytes else { throw RenderFailure.tooLong }
        outputs.append(result)
    }
    return outputs
}

private enum RenderFailure: Error { case tooLong }

private func runOnce() throws {
    alarm(3)
    let data = try FileHandle.standardInput.readToEnd() ?? Data()
    let request = try JSONDecoder().decode(Request.self, from: data)
    var source: String?
    var template: Template?
    let outputs = try render(request, cachedSource: &source, cachedTemplate: &template)
    try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(outputs))
}

private final class BufferedLineReader {
    private var buffer = Data()
    private var chunk = [UInt8](repeating: 0, count: 16_384)

    func readLine(maxBytes: Int) -> Data? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer.prefix(upTo: nl))
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            if buffer.count >= maxBytes {
                buffer.removeAll(keepingCapacity: false)
                return Data()
            }
            let count = read(STDIN_FILENO, &chunk, chunk.count)
            if count <= 0 {
                if count < 0 && errno == EINTR { continue }
                guard !buffer.isEmpty else { return nil }
                let line = buffer
                buffer.removeAll(keepingCapacity: false)
                return line
            }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}

private func writeLine(_ data: Data) throws {
    var payload = data
    payload.append(0x0A)
    try payload.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var written = 0
        while written < raw.count {
            let n = write(STDOUT_FILENO, base.advanced(by: written), raw.count - written)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(.EPIPE)
            }
            written += n
        }
    }
}

private func runServe() {
    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    let reader = BufferedLineReader()
    var cachedSource: String?
    var cachedTemplate: Template?
    while true {
        alarm(0)
        guard let line = reader.readLine(maxBytes: maxRequestBytes) else { break }
        if line.isEmpty {
            try? writeLine(encoder.encode(ServeResponse(outputs: nil, error: "too_long")))
            exit(2)
        }
        alarm(3)
        do {
            let request = try decoder.decode(Request.self, from: line)
            let outputs = try render(request, cachedSource: &cachedSource, cachedTemplate: &cachedTemplate)
            alarm(0)
            try writeLine(encoder.encode(ServeResponse(outputs: outputs, error: nil)))
        } catch RenderFailure.tooLong {
            alarm(0)
            try? writeLine(encoder.encode(ServeResponse(outputs: nil, error: "too_long")))
        } catch is POSIXError {
            break
        } catch {
            alarm(0)
            if (try? writeLine(encoder.encode(ServeResponse(outputs: nil, error: "invalid")))) == nil {
                break
            }
        }
    }
}

signal(SIGALRM, SIG_DFL)
signal(SIGPIPE, SIG_IGN)
let monitor = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
monitor.schedule(deadline: .now(), repeating: .milliseconds(20))
monitor.setEventHandler {
    var usage = rusage()
    if getrusage(RUSAGE_SELF, &usage) == 0, usage.ru_maxrss > 256 * 1024 * 1024 { exit(2) }
}
monitor.resume()
if CommandLine.arguments.dropFirst().contains("--serve") {
    runServe()
} else {
    do { try runOnce() } catch RenderFailure.tooLong { exit(2) } catch { exit(1) }
}
