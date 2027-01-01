import AppKit
import SwiftUI
import XCTest
@testable import NoikosDesktop

private actor PanelStream: ChatInference {
    let chunks = AsyncStream<String>.makeStream()

    func unload() { chunks.continuation.finish() }

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        var reply = ""
        for await chunk in chunks.stream {
            reply += chunk
            onText(chunk)
        }
        return Reply(text: reply)
    }
}

private struct TranscriptFixture: View {
    let workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    let quick: Bool
    @State private var arriving: Set<UUID> = []

    var body: some View {
        Transcript(workspace: workspace, chat: chat, quick: quick, talking: false, incomingMessages: $arriving)
            .id(ObjectIdentifier(chat))
            .onReceive(chat.messageSent) { arriving = [$0.user, $0.answer] }
    }
}

@MainActor
final class QuickChatTests: XCTestCase {
    func testMainTranscriptShowsBeginningOfSingleChunkReply() async throws {
        try await checkSingleChunkReply(quick: false)
    }

    func testCompactTranscriptShowsBeginningOfSingleChunkReply() async throws {
        try await checkSingleChunkReply(quick: true)
    }

    func testLongCompactTranscriptShowsBeginningOfSingleChunkReply() async throws {
        try await checkSingleChunkReply(quick: true, pairs: 100)
    }

    func testWindowShrinksWhileLastCompactRowIsBeingMeasured() async throws {
        try await checkSingleChunkReply(quick: true, pairs: 21)
    }

    func testCompactTranscriptKeepsReplyAnchorWhenGrowingPastPanelHeight() async throws {
        try await checkSingleChunkReply(quick: true, pairs: 20)
    }

    func testCompactTranscriptLongHistoryLayoutAndStreaming() async throws {
        _ = NSApplication.shared
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        for pairs in [100, 1_000] {
            try await measureCompactTranscript(pairs: pairs, fixture: fixture)
        }
    }

    private func measureCompactTranscript(pairs: Int, fixture: ChatFixture) async throws {
        let engine = PanelStream()
        let stream = engine.chunks.continuation
        defer { stream.finish() }
        let workspace = fixture.workspace(engine)
        let folder = "long-compact-transcript-\(pairs)"
        let store = ChatStore(directory: fixture.root.appending(path: folder))
        let items = (0..<pairs).flatMap { index in
            [ChatItem(user: true, text: "Question \(index)", context: "Question \(index)"),
             ChatItem(user: false, text: "Reply \(index) with **formatted text**.\n\n```\nexample\n```")]
        }
        let snapshot = ChatSnapshot(items: items, contextStart: items.count, currentScope: "",
                                    memory: ContextMemory(start: items.count), usage: 0, generating: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        let chat = fixture.session(engine, history: folder)
        chat.toolsEnabled = false
        let app = ApplicationController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let clock = ContinuousClock()
        let opened = clock.now
        let host = NSHostingView(rootView: TranscriptFixture(workspace: workspace, chat: chat, quick: true)
            .environmentObject(app))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()

        func atLatestMessage() -> Bool {
            guard let clip = history(in: host)?.contentView else { return false }
            return clip.documentRect.height > clip.bounds.height && abs(clip.documentRect.maxY - clip.bounds.maxY) < 1
        }
        try await fixture.wait(seconds: 30, for: atLatestMessage)
        let layout = opened.duration(to: clock.now)
        XCTAssertEqual(chat.messages.last?.id, items.last?.id)

        chat.draft = "Continue the conversation"
        chat.send()
        XCTAssertTrue(chat.busy)
        let started = clock.now
        var expected = ""
        for batch in 0..<20 {
            for index in 0..<10 {
                let chunk = "Part \(batch * 10 + index + 1). "
                expected += chunk
                stream.yield(chunk)
            }
            try await fixture.wait(seconds: 30) { chat.items.last?.text == expected }
            host.layoutSubtreeIfNeeded()
        }
        stream.finish()
        try await fixture.wait(seconds: 30) { !chat.busy && atLatestMessage() }
        let streaming = started.duration(to: clock.now)
        XCTAssertEqual(chat.messages.last?.text, expected)
        print("QuickChat \(pairs) pairs, first layout at latest message: \(layout), 200 streamed chunks: \(streaming)")
    }

    private func checkSingleChunkReply(quick: Bool, pairs: Int = 2) async throws {
        _ = NSApplication.shared
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let engine = PanelStream()
        let stream = engine.chunks.continuation
        defer { stream.finish() }
        let workspace = fixture.workspace(engine)
        let saved = ChatStore(directory: fixture.root.appending(path: "scroll-history"))
        let previous = (0..<pairs).flatMap { index in
            [ChatItem(user: true, text: "Question \(index)", context: "Question \(index)"),
             ChatItem(user: false, text: String(repeating: "Previous answer \(index).\n", count: index % 17 + 1))]
        }
        let snapshot = ChatSnapshot(items: previous, contextStart: previous.count, currentScope: "",
                                    memory: ContextMemory(start: previous.count), usage: 0, generating: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            saved.save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        let chat = fixture.session(engine, history: "scroll-history")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let app = ApplicationController()
        let host = NSHostingView(rootView: TranscriptFixture(workspace: workspace, chat: chat, quick: quick)
            .environmentObject(app))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try await fixture.wait { self.history(in: host) != nil }
        let initial = try XCTUnwrap(history(in: host)).contentView
        try await fixture.wait { initial.documentRect.height > 130 && abs(initial.documentRect.maxY - initial.bounds.maxY) < 1 }
        chat.toolsEnabled = false
        chat.draft = "A quick, detailed response"
        chat.send()
        XCTAssertTrue(chat.busy)
        try await Task.sleep(for: .milliseconds(110))
        let reply = "# Beginning\n\n" + String(repeating: "A long reply with **Markdown** and a [link](https://example.com).\n\n```swift\nlet example = 1\n```\n\n", count: 80) + "\nThe final line."
        stream.yield(reply)
        stream.finish()
        window.setContentSize(NSSize(width: 640, height: 360))
        try await fixture.wait { !chat.busy && chat.items.last?.text == reply }
        // A lazy stack revises its estimate of offscreen rows as the window
        // changes width. Measure the first code block in the visible viewport.
        func codeBlocks(_ view: NSView) -> [CGFloat] {
            if let scroll = view as? NSScrollView, scroll.bounds.height < 150 {
                return [scroll.convert(scroll.bounds, to: host).minY]
            }
            return view.subviews.flatMap(codeBlocks)
        }
        try await Task.sleep(for: .milliseconds(550))
        try await fixture.wait { !codeBlocks(host).isEmpty }
        let clip = try XCTUnwrap(history(in: host)).contentView
        let first = try XCTUnwrap(codeBlocks(host).min())
        XCTAssertTrue((40...110).contains(first), "First code block at y=\(first)")
        XCTAssertGreaterThan(clip.documentRect.maxY - clip.bounds.maxY, 1000)
        // A saved reply of the same size opens at the latest position, not as a new answer.
        let restoredFolder = "restored-scroll-history"
        let restoredStore = ChatStore(directory: fixture.root.appending(path: restoredFolder))
        var restoredSnapshot = snapshot
        restoredSnapshot.items = chat.items
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            restoredStore.save(restoredSnapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        let restored = fixture.session(engine, history: restoredFolder)
        XCTAssertEqual(restored.messages.last?.text, reply)
        host.rootView = TranscriptFixture(workspace: workspace, chat: restored, quick: quick)
            .environmentObject(app)
        host.layoutSubtreeIfNeeded()
        try await fixture.wait {
            guard let reopened = self.history(in: host)?.contentView, reopened !== clip else { return false }
            guard let last = codeBlocks(host).max() else { return false }
            return reopened.documentRect.height > 1000 && last >= 0 && last <= host.bounds.height &&
                abs(reopened.documentRect.maxY - reopened.bounds.maxY) < 1
        }
        XCTAssertFalse(window.isVisible)
    }

    func testScrollAwayDuringStreaming() async throws {
        try await checkScrollAwayDuringStreaming(tracksGesture: true)
    }

    func testMouseWheelScrollAwayDuringStreaming() async throws {
        try await checkScrollAwayDuringStreaming(tracksGesture: false)
    }

    private func checkScrollAwayDuringStreaming(tracksGesture: Bool) async throws {
        _ = NSApplication.shared
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let engine = PanelStream()
        let stream = engine.chunks.continuation
        defer { stream.finish() }
        let workspace = fixture.workspace(engine)
        let chat = workspace.chat
        chat.toolsEnabled = false
        chat.draft = "Проверка прокрутки"
        chat.send()
        let app = ApplicationController()
        let size = QuickPanelLayout.size(available: CGSize(width: 800, height: 900),
                                         controls: QuickPanelLayout.initialControls, transcript: 406)
        let window = QuickPanel(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: QuickChat(workspace: workspace).environmentObject(app))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let paragraph = String(repeating: "Строка для проверки длинного ответа.\n", count: 32)
        let introduction = "Начало ответа.\n"
        stream.yield(introduction)
        try await fixture.wait { chat.items.last?.text == introduction }
        try await Task.sleep(for: .milliseconds(100))
        stream.yield(paragraph)
        try await fixture.wait { chat.items.last?.text == introduction + paragraph }
        try await fixture.wait { self.history(in: host) != nil }
        let scroll = try XCTUnwrap(history(in: host))
        let clip = scroll.contentView
        try await fixture.wait { clip.documentRect.height > 600 && abs(clip.documentRect.maxY - clip.bounds.maxY) < 1 }
        let initialHeight = clip.bounds.height
        window.setContentSize(NSSize(width: size.width, height: size.height - 70))
        host.layoutSubtreeIfNeeded()
        try await fixture.wait {
            clip.bounds.height < initialHeight - 40 && abs(clip.documentRect.maxY - clip.bounds.maxY) < 1
        }
        let start = clip.bounds.minY
        XCTAssertFalse(window.isVisible)

        // Pass a two-point scroll directly to the hit view in this hidden window.
        // No events are posted to AppKit or the system queue.
        let point = scroll.convert(NSPoint(x: 120, y: 170), to: host)
        for i in 0...8 {
            let hit = try XCTUnwrap(host.hitTest(point))
            XCTAssertTrue(hit.isDescendant(of: scroll))
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                             wheel1: 2, wheel2: 0, wheel3: 0))
            if tracksGesture {
                let phase: CGScrollPhase = i == 0 ? .began : i == 8 ? .ended : .changed
                wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            }
            hit.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
            try await Task.sleep(for: .milliseconds(16))
        }
        try await fixture.wait { clip.bounds.minY < start - 10 }
        let offset = clip.bounds.minY
        let height = clip.documentRect.height
        stream.yield(paragraph)
        try await fixture.wait { clip.documentRect.height > height + 200 }
        stream.finish()
        try await fixture.wait { !chat.busy }
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(clip.bounds.minY, offset, accuracy: 1)
        XCTAssertFalse(window.isVisible)
    }

    private func history(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.bounds.height > 150 { return scroll }
        for child in view.subviews {
            if let scroll = history(in: child) { return scroll }
        }
        return nil
    }
}
