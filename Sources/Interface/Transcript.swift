import SwiftUI

private struct AnswerStart: Hashable {
    let id: UUID
}

private struct AnswerLayout: Equatable {
    let id: UUID
    let bytes: Int
    let height: CGFloat
    let finished: Bool
}

private struct NewAnswer {
    let id: UUID
    var firstBytes: Int?
}

struct Transcript: View {
    @EnvironmentObject private var app: ApplicationController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    let quick: Bool
    let talking: Bool
    @Binding var incomingMessages: Set<UUID>
    @State private var editing: ChatItem?
    @State private var deleting: ChatItem?
    @State private var follow = true
    @State private var nearEnd = true
    @State private var scrolling = false
    @State private var viewportHeight: CGFloat = 0
    @State private var newAnswer: NewAnswer?
    @State private var latestAnswerLayout: AnswerLayout?
    @Namespace private var end

    var body: some View {
        let arriving = incomingMessages
        return Group {
            if quick { quickHistory }
            else { mainHistory }
        }
        .sheet(item: $editing) { item in
            EditMessageView(workspace: workspace, item: item, quick: quick)
        }
        .alert("Удалить сообщение?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { item in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                Task {
                    do { try await workspace.deleteMessage(item) }
                    catch { workspace.message = error.localizedDescription }
                }
            }
        } message: { item in
            Text(item.attachments.isEmpty
                 ? "Остальная переписка сохранится. Отменить удаление нельзя."
                 : "Копии вложений в этом сообщении тоже удалятся. Исходные файлы и остальные сообщения сохранятся.")
        }
        .onAppear {
            follow = true
            nearEnd = true
            scrolling = false
        }
        .task(id: arriving) {
            guard !arriving.isEmpty else { return }
            // A row outside the lazy stack's viewport may never appear during this send.
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled else { return }
            incomingMessages.subtract(arriving)
        }
    }

    private func row(_ item: ChatItem, scrollToAnswer: @escaping (UUID) -> Void,
                     scrollToEnd: @escaping () -> Void) -> some View {
        let arriving = !reduceMotion && incomingMessages.contains(item.id)
        let pop = Animation.spring(duration: 0.46, bounce: 0.32).delay(item.user ? 0 : 0.09)
        let last = chat.items.last?.id == item.id
        let writing = last && chat.busy
        return MessageRow(item: item, responding: writing && chat.approval == nil,
                   awaitingApproval: last && chat.approval != nil, quick: quick,
                   locked: workspace.blocked || talking, finished: !writing,
                   answerLayout: { layout in
                       guard newAnswer?.id == layout.id || incomingMessages.contains(layout.id) else { return }
                       latestAnswerLayout = layout
                       settleNewAnswer(scrollToAnswer: scrollToAnswer, scrollToEnd: scrollToEnd)
                   },
                   edit: { editing = item }, delete: { deleting = item })
            .opacity(arriving ? 0 : 1)
            // Scaling an assistant row from its bottom moves the start of a long response
            // hundreds of points while it appears.
            .scaleEffect(arriving ? 0.78 : 1, anchor: item.user ? .bottomTrailing : .topLeading)
            .offset(y: arriving && item.user ? 38 : 0)
            .animation(reduceMotion ? nil : pop, value: arriving)
            .frame(maxWidth: 706, alignment: item.user ? .trailing : .leading)
            .frame(maxWidth: .infinity)
            .onAppear {
                if incomingMessages.contains(item.id) { incomingMessages.remove(item.id) }
            }
    }

    private var quickHistory: some View {
        ScrollViewReader { reader in
            let scrollToEnd = { reader.scrollTo(end, anchor: .bottom) }
            let scrollToAnswer: (UUID) -> Void = { reader.scrollTo(AnswerStart(id: $0), anchor: .top) }
            let items = chat.messages
            let spacing: CGFloat = 13
            let lazy = CGFloat(items.count - 1) * spacing >= ApplicationController.maximumTranscriptHeight
            let rows = ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                VStack(spacing: spacing) {
                    if index == 0 || item.createdAt.timeIntervalSince(items[index - 1].createdAt) > 1800 {
                        Text(verbatim: item.createdAt.formatted(.dateTime.day().month().hour().minute()
                            .locale(Locale(identifier: "ru_RU"))))
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                    row(item, scrollToAnswer: scrollToAnswer, scrollToEnd: scrollToEnd)
                }
            }
            let history = ScrollView {
                // Measure short conversations exactly. Once spacing alone fills the
                // panel, offscreen rows cannot affect its size.
                Group {
                    if lazy {
                        LazyVStack(alignment: .leading, spacing: spacing) { rows }
                    } else {
                        VStack(alignment: .leading, spacing: spacing) { rows }
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 8)
                .id(end)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    app.fitTranscript(height)
                }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            trackHistory(history, last: items.last, scrollToAnswer: scrollToAnswer, scrollToEnd: scrollToEnd)
                .mask {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 8)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 8)
                    }
                }
                .overlay(alignment: .bottom) {
                    jumpButton(scrollToEnd)
                }
        }
    }

    private var mainHistory: some View {
        ScrollViewReader { reader in
            let scrollToEnd = { reader.scrollTo(end, anchor: .bottom) }
            let scrollToAnswer: (UUID) -> Void = { reader.scrollTo(AnswerStart(id: $0), anchor: .top) }
            let items = chat.messages
            let history = ScrollView {
                LazyVStack(alignment: .leading, spacing: 23) {
                    ForEach(items) { row($0, scrollToAnswer: scrollToAnswer, scrollToEnd: scrollToEnd) }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 18)
                .id(end)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            trackHistory(history, last: items.last, scrollToAnswer: scrollToAnswer, scrollToEnd: scrollToEnd)
                .overlay(alignment: .bottom) {
                    jumpButton(scrollToEnd)
                }
        }
    }

    private struct HistoryGeometry: Equatable {
        let contentHeight: CGFloat
        let visible: CGRect
    }

    private func trackHistory<History: View>(_ history: History, last: ChatItem?,
                                             scrollToAnswer: @escaping (UUID) -> Void,
                                             scrollToEnd: @escaping () -> Void) -> some View {
        let arriving = incomingMessages
        return history
            .onAppear {
                if let last, !last.user, chat.busy || arriving.contains(last.id) {
                    newAnswer = NewAnswer(id: last.id)
                    settleNewAnswer(scrollToAnswer: scrollToAnswer, scrollToEnd: scrollToEnd)
                }
            }
            .onScrollPhaseChange { _, phase, context in
                switch phase {
                case .tracking, .interacting, .decelerating:
                    scrolling = true
                    follow = false
                    newAnswer = nil
                case .idle where scrolling:
                    scrolling = false
                    nearEnd = isNearEnd(contentHeight: context.geometry.contentSize.height,
                                        visible: context.geometry.visibleRect)
                    follow = nearEnd
                default:
                    break
                }
            }
            .onScrollGeometryChange(for: HistoryGeometry.self) { geometry in
                HistoryGeometry(contentHeight: geometry.contentSize.height, visible: geometry.visibleRect)
            } action: { old, current in
                viewportHeight = current.visible.height
                nearEnd = isNearEnd(contentHeight: current.contentHeight, visible: current.visible)
                settleNewAnswer(scrollToAnswer: scrollToAnswer, scrollToEnd: scrollToEnd)
                let resized = old.contentHeight != current.contentHeight || old.visible.size != current.visible.size
                guard !scrolling else { return }
                if resized {
                    let waitingForLayout = newAnswer?.id == last?.id && last?.text.isEmpty == false &&
                        (latestAnswerLayout?.id != newAnswer?.id || (latestAnswerLayout?.height ?? 0) > viewportHeight)
                    if follow && !nearEnd && !waitingForLayout { scrollToEnd() }
                } else if old.visible.maxY > old.contentHeight + 1 && follow {
                    // AppKit clamps the offset after a resize or a lazy height correction.
                    // This is not a wheel gesture, and the last row may still need layout.
                    if !nearEnd { scrollToEnd() }
                } else if current.visible.minY < old.visible.minY && !nearEnd {
                    // A plain mouse wheel can move the offset without a tracking phase.
                    follow = false
                    newAnswer = nil
                } else if nearEnd {
                    follow = true
                }
            }
            .onReceive(chat.messageSent) { turn in
                // A reply can finish before SwiftUI renders the new pair.
                if !scrolling { follow = true }
                newAnswer = NewAnswer(id: turn.answer)
            }
            .onChange(of: last?.id) { _, _ in
                if follow && !scrolling { scrollToEnd() }
            }
    }

    private func settleNewAnswer(scrollToAnswer: (UUID) -> Void, scrollToEnd: () -> Void) {
        guard let layout = latestAnswerLayout, var answer = newAnswer, answer.id == layout.id, viewportHeight > 0 else { return }
        if let firstBytes = answer.firstBytes, firstBytes != layout.bytes {
            // Text already arrived in several updates. Keep the usual streaming behavior.
            newAnswer = nil
            if follow && !scrolling { scrollToEnd() }
            return
        }
        if answer.firstBytes == nil {
            answer.firstBytes = layout.bytes
            newAnswer = answer
        }
        guard layout.finished else { return }
        newAnswer = nil
        guard follow && !scrolling else { return }
        if layout.height > viewportHeight {
            follow = false
            scrollToAnswer(layout.id)
        } else {
            scrollToEnd()
        }
    }

    private func isNearEnd(contentHeight: CGFloat, visible: CGRect) -> Bool {
        contentHeight - visible.maxY <= (quick ? 1 : 24)
    }

    @ViewBuilder private func jumpButton(_ scroll: @escaping () -> Void) -> some View {
        if !nearEnd && !follow {
            Button {
                newAnswer = nil
                follow = true
                scroll()
            } label: {
                Image(systemName: "arrow.down").frame(width: 29, height: 29)
            }
            .buttonStyle(.plain)
            .background(quick ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.regularMaterial),
                        in: Circle())
            .overlay(Circle().strokeBorder(.primary.opacity(quick ? 0.14 : 0)).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.13), radius: 4)
            .help("К последнему сообщению")
            .accessibilityLabel("К последнему сообщению")
            .padding(.bottom, 6)
        }
    }
}

private struct MessageRow: View {
    @EnvironmentObject private var app: ApplicationController
    let item: ChatItem
    let responding: Bool
    let awaitingApproval: Bool
    let quick: Bool
    let locked: Bool
    let finished: Bool
    let answerLayout: (AnswerLayout) -> Void
    let edit: () -> Void
    let delete: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: item.user ? .trailing : .leading, spacing: 9) {
            if item.unavailable == true && (item.user || item.text.isEmpty) {
                HStack {
                    Label(item.user ? "Сообщение недоступно" : "Ответ недоступен", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                    menu
                }
            } else if item.user {
                HStack(alignment: .bottom, spacing: 5) {
                    menu.padding(.bottom, 12)
                    VStack(alignment: .trailing, spacing: 7) {
                        ForEach(item.attachments) { file in
                            if let data = file.jpeg, let image = NSImage(data: data) {
                                Image(nsImage: image).resizable().scaledToFit()
                                    .frame(maxWidth: 200, maxHeight: 140).clipShape(RoundedRectangle(cornerRadius: 14))
                                    .accessibilityLabel(file.name)
                            } else if file.photoUnavailable == true {
                                Label("Фото недоступно · \(file.name)", systemImage: "photo.badge.exclamationmark")
                                    .font(.callout).lineLimit(1).foregroundStyle(.secondary)
                            } else {
                                Label(file.name, systemImage: "doc.text").font(.callout).lineLimit(1).foregroundStyle(.secondary)
                            }
                        }
                        if !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(verbatim: item.text)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                .font(.system(size: quick ? 14 : 15)).lineSpacing(2)
                                .padding(.horizontal, 15).padding(.vertical, 10)
                                .background(Color.messageSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                .overlay { textMenu }
                        }
                    }
                }
                .padding(.leading, quick ? 0 : 40)
                editedLabel
            } else {
                if item.screenComment == true || item.screenInspection == true {
                    ScreenReplyLabel(automatic: item.screenComment == true, capture: item.screenCapture)
                }
                if item.isReasoning || !item.reasoning.isEmpty {
                    ReasoningPanel(text: item.reasoning, duration: item.reasoningDuration, running: item.isReasoning)
                }
                let activities = item.activities.dropLast(awaitingApproval ? 1 : 0)
                if !activities.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        if activities.count > 1 {
                            Label("Ход работы", systemImage: "list.number")
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        ForEach(activities) { activity in ToolTrace(activity: activity) }
                    }
                    .padding(.horizontal, 11).padding(.vertical, 8)
                    .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                }
                if !item.text.isEmpty {
                    Group {
                        if responding {
                            Text(verbatim: item.text).textSelection(.enabled)
                                .font(.system(size: quick ? 14 : 15)).lineSpacing(3)
                        } else {
                            AnswerText(text: item.text, quick: quick)
                                .tint(.accentForeground)
                        }
                    }
                    .padding(.horizontal, quick ? 13 : 0)
                    .padding(.vertical, quick ? 10 : 0)
                    .background(.primary.opacity(quick ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .background(alignment: .top) {
                        Color.clear.frame(height: 1).id(AnswerStart(id: item.id))
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .onGeometryChange(for: AnswerLayout.self) { geometry in
                        AnswerLayout(id: item.id, bytes: item.text.utf8.count, height: geometry.size.height, finished: finished)
                    } action: { layout in
                        answerLayout(layout)
                    }
                    .overlay { textMenu }
                    .padding(.trailing, quick ? 12 : 0)
                }
                ForEach(item.artifacts) { card in
                    if quick {
                        Button { app.present(card) } label: {
                            Label(card.title, systemImage: "arrow.up.right.square")
                        }
                    } else { ArtifactCard(card: card, expanded: false) }
                }
                if !item.sources.isEmpty || !item.references.isEmpty {
                    DisclosureGroup("Источники") {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(item.sources) { source in
                                if ["https", "http"].contains(source.url.scheme?.lowercased()) {
                                    HStack {
                                        Link(source.title, destination: source.url).help(source.url.absoluteString)
                                            .buttonStyle(AccentLinkStyle())
                                        if let date = source.savedDateLabel {
                                            Text(date).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            ForEach(item.references) { reference in
                                DisclosureGroup(reference.title + " · " + reference.archive) {
                                    Text(reference.text).textSelection(.enabled)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.callout)
                }
                if responding && !item.isReasoning && !awaitingApproval &&
                    !activities.contains(where: { !$0.failed && $0.result.isEmpty }) &&
                    ((item.text.isEmpty && item.artifacts.isEmpty) || item.status != nil) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(item.status ?? "Готовлю ответ…").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let problem = item.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !awaitingApproval && (item.decode?.rate != nil || !responding) {
                    HStack(spacing: 8) {
                        if !responding && !item.text.isEmpty {
                            RoundButton(copied ? "checkmark" : "doc.on.doc", copied ? "Скопировано" : "Скопировать ответ",
                                        diameter: 24, action: copy)
                        }
                        if !responding { menu }
                        editedLabel
                        if let rate = item.decode?.rate {
                            Text("\(rate.formatted(.number.precision(.fractionLength(1)))) ток/с")
                                .font(.caption.monospacedDigit())
                                .help("Средняя скорость генерации без загрузки модели, чтения запроса и ожидания инструментов")
                        }
                    }.foregroundStyle(.secondary)
                }
            }
        }
        .contextMenu { actions }
    }

    @ViewBuilder private var editedLabel: some View {
        if let date = item.editedAt {
            Text("Изменено").font(.caption).foregroundStyle(.secondary)
                .help(date.formatted(date: .abbreviated, time: .shortened))
        }
    }

    private var menu: some View {
        Menu { actions } label: {
            Image(systemName: "ellipsis").foregroundStyle(.secondary)
                .frame(width: 24, height: 24).contentShape(Circle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(item.user ? "Действия с сообщением" : "Действия с ответом")
        .accessibilityIdentifier("MessageMenu-\(item.id)")
        .help("Действия с сообщением")
    }

    @ViewBuilder private var actions: some View {
        if !item.text.isEmpty {
            Button("Скопировать", systemImage: "doc.on.doc", action: copy)
        }
        if item.canEdit {
            Button("Редактировать…", systemImage: "pencil", action: edit).disabled(locked)
        }
        Divider()
        Button("Удалить…", systemImage: "trash", role: .destructive, action: delete).disabled(locked)
    }

    private var textMenu: some View {
        MessageTextMenu(locked: locked, edit: edit, delete: delete)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

// Selectable text has its own AppKit menu. Extend that menu so Copy still
// operates on the selection and native lookup, translation and services work.
private struct MessageTextMenu: NSViewRepresentable {
    let locked: Bool
    let edit: () -> Void
    let delete: () -> Void

    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ view: Target, context: Context) { view.actions = self }

    final class Target: NSView {
        var actions: MessageTextMenu?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
            if window != nil {
                center.addObserver(self, selector: #selector(extendMenu), name: NSMenu.didBeginTrackingNotification, object: nil)
            }
        }

        @objc private func extendMenu(_ note: Notification) {
            // In an unclipped hosting view visibleRect can span the whole scroll area.
            guard actions?.locked == false, let window, let event = NSApp.currentEvent,
                  event.window === window, event.type == .rightMouseDown || event.type == .leftMouseDown,
                  !isHiddenOrHasHiddenAncestor,
                  bounds.intersection(visibleRect).contains(convert(event.locationInWindow, from: nil)),
                  let menu = note.object as? NSMenu, menu.supermenu == nil,
                  !menu.items.contains(where: { $0.action == #selector(editMessage) }),
                  let copy = menu.items.firstIndex(where: { $0.action == #selector(NSText.copy(_:)) }) else { return }
            func add(_ title: String, _ symbol: String, _ action: Selector, at index: Int) {
                let item = menu.insertItem(withTitle: title, action: action, keyEquivalent: "", at: index)
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                item.target = self
            }
            let end = menu.items[copy...].firstIndex(where: \.isSeparatorItem) ?? menu.items.count
            menu.insertItem(.separator(), at: end)
            add("Редактировать…", "pencil", #selector(editMessage), at: end + 1)
            add("Удалить…", "trash", #selector(deleteMessage), at: end + 2)
        }

        @objc private func editMessage() { actions?.edit() }
        @objc private func deleteMessage() { actions?.delete() }
    }
}

struct ScreenReplyLabel: View {
    let automatic: Bool
    let capture: ScreenCaptureInfo?

    var body: some View {
        let area = capture?.scope.title ?? "С экрана"
        let trigger = capture?.alongside == true ? "Побыть рядом" : (automatic ? "автоматически" : "по просьбе")
        let time = capture.map { " · " + $0.capturedAt.formatted(date: .omitted, time: .standard) } ?? ""
        Label(automatic ? "Комментарий к экрану" : area + " · " + trigger + time,
              systemImage: capture?.scope == .window ? "macwindow" : "display")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .help(automatic ? "В истории сохраняется только текст комментария." :
                  "Время снимка может отличаться от времени ответа. В чате сохраняется только текст и отметка о снимке.")
    }
}

private struct EditMessageView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var workspace: DesktopWorkspace
    let item: ChatItem
    let quick: Bool
    @State private var text: String
    @State private var problem: String?
    @FocusState private var focused: Bool

    init(workspace: DesktopWorkspace, item: ChatItem, quick: Bool) {
        self.workspace = workspace
        self.item = item
        self.quick = quick
        _text = State(initialValue: item.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.user ? "Редактировать сообщение" : "Редактировать ответ").font(.headline)
            TextEditor(text: $text)
                .font(.system(size: 15))
                .scrollContentBackground(.hidden)
                .focused($focused)
                .padding(9)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.13)))
                .frame(height: quick ? 144 : 218)
                .accessibilityLabel("Текст сообщения")
                .accessibilityIdentifier("EditMessageText")
                .disabled(workspace.changingMessage)
            if let problem {
                Text(problem).foregroundStyle(Color.warningText).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(workspace.changingMessage)
                Button("Сохранить") {
                    Task {
                        do {
                            try await workspace.editMessage(item, text: text)
                            dismiss()
                        } catch { problem = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent).tint(.actionFill)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Сохранить  ⌘↩")
                .accessibilityIdentifier("SaveMessage")
                .disabled(workspace.blocked || text == item.text || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: quick ? 356 : 510)
        .interactiveDismissDisabled(workspace.changingMessage)
        .onAppear { focused = true }
    }
}

private struct ReasoningPanel: View {
    let text: String
    let duration: TimeInterval?
    let running: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 7) {
                    if running {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "sparkle.magnifyingglass").foregroundStyle(Color.reasoningForeground)
                    }
                    Text(running ? "Размышляю" : "Ход рассуждения").font(.callout.weight(.semibold))
                    if !running, let elapsed {
                        Text(elapsed).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 11).frame(height: 30)
                .background(Color.reasoningForeground.opacity(0.09), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(text.isEmpty)
            .accessibilityValue(expanded ? "Развёрнуто" : "Свёрнуто")
            .accessibilityIdentifier("ReasoningPanel")
            if expanded && !text.isEmpty {
                Text(verbatim: text).font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 11).padding(.bottom, 5)
            } else if running && !text.isEmpty {
                Text(verbatim: String(text.suffix(160)).replacingOccurrences(of: "\n", with: " "))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
        }
    }

    private var elapsed: String? {
        guard let duration, duration.isFinite, duration >= 0 else { return nil }
        if duration < 1 { return "< 1 с" }
        let seconds = Int(min(duration, 86_400).rounded())
        return seconds < 60 ? "\(seconds) с" : "\(seconds / 60) мин \(seconds % 60) с"
    }
}

private struct AnswerText: View {
    let text: String
    let quick: Bool

    var body: some View {
        let sections = text.components(separatedBy: "```")
        VStack(alignment: .leading, spacing: 8) {
            ForEach(sections.indices, id: \.self) { i in
                let block = sections[i].trimmingCharacters(in: .newlines)
                if i.isMultiple(of: 2), !block.isEmpty {
                    let parsed = try? AttributedString(markdown: block, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                    Text(parsed ?? AttributedString(block)).font(.system(size: quick ? 14 : 15)).lineSpacing(3)
                } else if !i.isMultiple(of: 2) {
                    ScrollView(.horizontal) {
                        Text(verbatim: block).font(.system(size: 13, design: .monospaced)).padding(12)
                    }.background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            ["https", "http"].contains(url.scheme?.lowercased()) ? .systemAction : .discarded
        })
    }
}

private struct ToolTrace: View {
    let activity: ToolActivity

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                if !activity.detail.isEmpty { Text(activity.detail) }
                if !activity.result.isEmpty {
                    ScrollView {
                        Text(verbatim: activity.result).font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 176)
                }
            }.textSelection(.enabled).padding(.top, 5)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: activity.failed ? "exclamationmark.circle" :
                    (activity.result.isEmpty ? "ellipsis.circle" : "checkmark.circle"))
                Text(activity.name).lineLimit(1)
                if let status = activity.statusLabel {
                    Text(status).lineLimit(1)
                }
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
    }
}
