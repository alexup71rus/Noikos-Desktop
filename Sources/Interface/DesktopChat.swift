import SwiftUI

struct DesktopChat: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace

    @State private var clearAll = false
    @State private var talking = false

    private var direct: Bool { talking && app.dialogue.usesGPTLive }

    @MainActor static func makeWindow(workspace: DesktopWorkspace, app: ApplicationController) -> NSWindow {
        // Keep the entire toolbar outside the hosting view, including the file drop target.
        let initialFrame = NSRect(x: 0, y: 0, width: 1060, height: 736)
        let window = NSWindow(contentRect: initialFrame,
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Noikos"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: DesktopChat(workspace: workspace).environmentObject(app))
        host.sizingOptions = []
        window.contentViewController = host
        window.setFrame(initialFrame, display: false)
        window.minSize = .init(width: 740, height: 510)
        return window
    }

    var body: some View {
        HStack(spacing: 0) {
            if workspace.sidebarVisible {
                ConversationSidebar(workspace: workspace, clearAll: $clearAll).frame(width: 228)
                Divider().opacity(0.55)
            }
            MainConversation(workspace: workspace, chat: workspace.chat, models: workspace.models, skills: workspace.skills,
                             talking: talking, direct: direct)
                .id(workspace.tab.id)
        }
        .desktopPalette()
        .onReceive(app.dialogue.$stage.map { $0 != .off }.removeDuplicates()) { talking = $0 }
        .dropDestination(for: URL.self) { urls, _ in
            guard !talking else { return false }
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            workspace.attach(files)
            return true
        }
        .toolbar {
            if workspace.sidebarVisible {
                if #available(macOS 26, *) {
                    ToolbarSpacer(.fixed)
                    ToolbarSpacer(.fixed)
                }
                ToolbarItem {
                    ClearChatsButton(workspace: workspace, chat: workspace.chat) { clearAll = true }
                }
                ToolbarItem { newChat }
                if #available(macOS 26, *) { ToolbarSpacer(.fixed) }
            }
            ToolbarItem {
                Button(workspace.sidebarVisible ? "Скрыть чаты" : "Показать чаты", systemImage: "sidebar.left") {
                    withAnimation(.easeInOut(duration: 0.16)) { workspace.sidebarVisible.toggle() }
                }
                .help(workspace.sidebarVisible ? "Скрыть чаты" : "Показать чаты")
            }
            ToolbarItem {
                if direct {
                    Label("GPT Live · " + app.dialogue.liveVoice.capitalized, systemImage: "waveform")
                        .labelStyle(.titleAndIcon).padding(.horizontal, 8)
                } else {
                    ModelMenu(models: workspace.models, chat: workspace.chat, memory: workspace.modelMemory)
                        .frame(maxWidth: 260, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8).disabled(talking)
                }
            }
            ToolbarItem { Spacer() }
            // Live replaces the composer, so keep its shortcuts in reach.
            if talking {
                ToolbarItem { DesktopCardsMenu(library: workspace.skills, saved: workspace.skills.savedCards) }
                #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
                ToolbarItem { LocalSearchButton(hub: workspace.hub) }
                #endif
            }
            if !direct {
                ToolbarItem {
                    RoleMenu(roles: workspace.roles, chat: workspace.chat)
                        .labelStyle(.titleAndIcon).frame(maxWidth: 146)
                        .disabled(workspace.blocked)
                }
            }
            if !workspace.sidebarVisible {
                ToolbarItem { newChat }
            }
        }
        .focusEffectDisabled()
    }

    private var newChat: some View {
        Button("Новый чат", systemImage: "square.and.pencil") { app.startChat() }
            .help("Новый чат  ⌘N")
            .disabled(workspace.navigationBlocked)
    }
}

private struct ClearChatsButton: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    let action: () -> Void

    var body: some View {
        let empty = workspace.conversations.isEmpty && !workspace.hasUnlistedChats && !chat.hasTranscript &&
            !chat.hasUnavailableHistory && chat.draft.isEmpty && chat.attachments.isEmpty
        let disabled = empty || workspace.blocked
        Button(action: action) {
            Image(systemName: "trash")
                .foregroundStyle(.secondary)
        }
        .help("Удалить все чаты…")
        .disabled(disabled)
        .accessibilityLabel("Удалить все чаты")
        .accessibilityIdentifier("deleteAllChats")
    }
}

private struct MainConversation: View {
    @EnvironmentObject private var app: ApplicationController
    @State private var offerDirect = false
    @State private var incomingMessages: Set<UUID> = []
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    @ObservedObject var models: ModelCatalog
    @ObservedObject var skills: SkillLibrary
    let talking: Bool
    let direct: Bool

    var body: some View {
        let empty = direct || !chat.hasTranscript && !chat.loadingHistory
        VStack(spacing: 0) {
            if chat.loadingHistory && !chat.hasTranscript && !direct {
                ProgressView("Загрузка переписки…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if empty {
                Spacer(minLength: 10)
                if talking {
                    NoikosMark(size: 58).shadow(color: Color.indigo.opacity(0.16), radius: 18, y: 6)
                    if direct {
                        LiveSubtitle(dialogue: app.dialogue).padding(.top, 16)
                    } else {
                        Text(chat.conversationModelName).font(.title2.weight(.medium)).padding(.top, 15)
                    }
                } else if chat.hasConversationModel {
                    NoikosMark(size: 66).shadow(color: Color.indigo.opacity(0.12), radius: 15, y: 7)
                    Text("Чем помочь?")
                        .font(.system(size: 28, weight: .semibold)).padding(.top, 17)
                } else {
                    NoikosMark(size: 70)
                    Text("Noikos").font(.system(size: 28, weight: .semibold)).padding(.top, 12)
                    HStack(spacing: 10) {
                        Button("Скачать модель") { app.openSettings(.models, source: .recommended) }.buttonStyle(.borderedProminent).tint(.actionFill)
                        Button("Выбрать GGUF…") { app.openSettings(.models, source: .local) }
                        Button("Подключить API") { app.openSettings(.models, source: .cloud) }
                    }.controlSize(.large).padding(.top, 16)
                    if offerDirect {
                        Button("Начать GPT Live") { app.toggleDialogue() }.buttonStyle(AccentLinkStyle()).padding(.top, 12)
                    }
                }
                Spacer().frame(height: 24)
            } else {
                Transcript(workspace: workspace, chat: chat, quick: false, talking: talking,
                           incomingMessages: $incomingMessages)
            }
            VStack(spacing: 10) {
                if let approval = chat.approval {
                    ApprovalBar(approval: approval, chat: chat)
                }
                Notice(workspace: workspace, chat: chat)
                Composer(workspace: workspace, chat: chat, models: models, voice: app.voice, dialogue: app.dialogue)
            }
            .frame(maxWidth: 716)
            .padding(.horizontal, 28).padding(.bottom, empty ? 0 : 20)
            .padding(.top, empty ? 0 : 6)
            if empty {
                Spacer(minLength: 18)
                Spacer().frame(height: 48)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .onReceive(chat.messageSent) { turn in
            if !direct { incomingMessages = [turn.user, turn.answer] }
        }
        .onReceive(app.dialogue.$enabled.combineLatest(app.dialogue.$usesGPTLive).map { $0 && $1 }.removeDuplicates()) {
            offerDirect = $0
        }
        .sheet(item: $chat.skillDraft) { draft in
            DesktopSkillEditor(skills: skills, draft: draft) { id in chat.didCreateSkill(id) }
        }
    }
}

private struct LiveSubtitle: View {
    let dialogue: VoiceDialogue
    @State private var caption = VoiceDialogue.Caption()

    var body: some View {
        let user = !caption.reply && !caption.text.isEmpty
        let words = caption.text.isEmpty ? "GPT Live" : SpokenText.tail(caption.text, limit: 123)
        let prefix = user ? Text(Image(systemName: "mic.fill")) + Text("  ") : Text("")
        return (prefix + Text(verbatim: words))
            .font(.system(size: user ? 18 : 21, weight: user ? .regular : .medium))
            .foregroundStyle(user ? Color.userCaption : .primary)
            .multilineTextAlignment(.center).lineLimit(4).truncationMode(.head)
            .frame(maxWidth: 560, minHeight: 100).padding(.horizontal, 24)
            .onReceive(dialogue.$caption.removeDuplicates()) { caption = $0 }
    }
}

struct QuickChat: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var talking = false

    var body: some View {
        let direct = talking && app.dialogue.usesGPTLive
        VStack(spacing: QuickPanelLayout.gap) {
            QuickHeader(workspace: workspace, chat: workspace.chat, talking: talking, direct: direct)
            QuickContent(workspace: workspace, chat: workspace.chat, talking: talking, direct: direct)
                .id(workspace.tab.id)
        }
        .padding(.horizontal, QuickPanelLayout.side)
        .padding(.top, QuickPanelLayout.top)
        .padding(.bottom, QuickPanelLayout.bottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .desktopPalette()
        .modifier(QuickSurface(solid: reduceTransparency))
        .onReceive(app.dialogue.$stage.map { $0 != .off }.removeDuplicates()) { talking = $0 }
        .dropDestination(for: URL.self) { urls, _ in
            guard !app.dialogue.active else { return false }
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            workspace.attach(files)
            return true
        }
    }
}

private struct QuickHeader: View {
    @EnvironmentObject private var app: ApplicationController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    let talking: Bool
    let direct: Bool

    var body: some View {
        let showsNewChat = chat.hasTranscript && !talking
        let sideWidth: CGFloat = 66
        HStack(spacing: 6) {
            ZStack(alignment: .leading) {
                RoundButton("square.and.pencil", "Новый чат") { app.startChat() }
                    .disabled(!showsNewChat || workspace.navigationBlocked)
                    .allowsHitTesting(showsNewChat)
                    .accessibilityHidden(!showsNewChat)
                    .opacity(showsNewChat ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12).delay(showsNewChat ? 0.1 : 0),
                               value: showsNewChat)
                RoundButton("gearshape", "Настройки") { app.openSettings(talking ? .voice : app.preferences) }
                    .offset(x: showsNewChat ? 36 : 0)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.23), value: showsNewChat)
            }
            .frame(width: sideWidth, alignment: .leading)
            HStack(spacing: 7) {
                NoikosMark(size: 24)
                if direct {
                    Text("GPT Live · " + app.dialogue.liveVoice.capitalized).font(.headline).lineLimit(1)
                } else {
                    ModelMenu(models: workspace.models, chat: chat, memory: workspace.modelMemory, quick: true)
                        .disabled(talking)
                }
            }
            .frame(maxWidth: .infinity)
            RoundButton("arrow.up.left.and.arrow.down.right", "Открыть полное окно") { app.showMain() }
                .accessibilityIdentifier("OpenMain")
                .frame(width: sideWidth, alignment: .trailing)
        }
        .frame(height: QuickPanelLayout.header)
        .padding(.horizontal, 3)
    }
}

private struct QuickSurface: ViewModifier {
    let solid: Bool

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
        // Keep one persistent behind-window blur, independent of scrolling overlays.
        content
            .background(Color(nsColor: .windowBackgroundColor).opacity(solid ? 1 : 0.64))
            .background {
                if !solid {
                    MaterialBackdrop(material: .popover).allowsHitTesting(false)
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    .linearGradient(colors: [.white.opacity(0.28), .primary.opacity(0.10), .white.opacity(0.17)],
                                    startPoint: .top, endPoint: .bottom), lineWidth: 0.75
                ).allowsHitTesting(false)
            }
    }
}

private struct QuickContent: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    @State private var incomingMessages: Set<UUID> = []
    let talking: Bool
    let direct: Bool

    var body: some View {
        VStack(spacing: QuickPanelLayout.gap) {
            if !direct && chat.hasTranscript {
                Transcript(workspace: workspace, chat: chat, quick: true, talking: talking,
                           incomingMessages: $incomingMessages)
            }
            VStack(spacing: 8) {
                if let approval = chat.approval { ApprovalBar(approval: approval, chat: chat) }
                if workspace.message != nil || chat.error != nil {
                    Notice(workspace: workspace, chat: chat)
                }
                Composer(workspace: workspace, chat: chat, models: workspace.models, voice: app.voice, dialogue: app.dialogue, quick: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                app.fitQuickControls(height)
            }
        }
        .onReceive(chat.messageSent) { turn in
            if !direct { incomingMessages = [turn.user, turn.answer] }
        }
    }
}

private struct ApprovalBar: View {
    let approval: ToolApproval
    @ObservedObject var chat: ChatSession

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(approval.title, systemImage: "hand.raised").font(.headline)
            if !approval.files.isEmpty {
                ScrollView { ReviewFiles(approval: approval) }
                    .frame(height: min(164, 34 + CGFloat(approval.files.count) * 47))
                    .scrollBounceBehavior(.basedOnSize)
            } else if !approval.detail.isEmpty {
                ScrollView {
                    Text(approval.detail).font(.system(size: 12)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 105)
            }
            HStack {
                Spacer()
                Button("Отклонить") { chat.answer(false) }
                Button(approval.actionTitle) { chat.answer(true) }
                    .buttonStyle(.borderedProminent).tint(.actionFill).accessibilityIdentifier("AllowOnce")
            }
        }
        .padding(13).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct Notice: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession

    var body: some View {
        if let message = workspace.message ?? chat.error {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.warningText)
                Text(message).font(.callout).lineLimit(3).textSelection(.enabled).help(message)
                Spacer(minLength: 0)
                RoundButton("xmark", "Закрыть", diameter: 23) {
                    workspace.message = nil
                    chat.error = nil
                }
            }
            .padding(.horizontal, 10).frame(minHeight: 28)
        }
    }
}

struct DesktopCardsMenu: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var library: SkillLibrary
    @ObservedObject var saved: ChatCreationLibrary
    @State private var hovering = false
    @State private var removing: ChatCreation?
    @State private var choosingCards = false

    var body: some View {
        Menu {
            if !saved.cards.isEmpty {
                Section("Мои карточки") {
                    ForEach(saved.cards) { item in
                        Button(item.title, systemImage: "square.and.pencil") {
                            app.openSavedCard(item.id)
                        }
                    }
                }
                Divider()
            }
            ForEach(library.visibleCards) { card in
                Button(card.title, systemImage: card.icon) { app.openCard(card.id) }
            }
            Divider()
            Button("Изменить список…", systemImage: "slider.horizontal.3") { choosingCards = true }
        } label: {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 32, height: 32)
                .background(.primary.opacity(hovering ? 0.085 : 0), in: Circle())
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Карточки")
        .accessibilityLabel("Карточки")
        .accessibilityIdentifier("openCards")
        .popover(isPresented: $choosingCards) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Карточки").font(.headline)
                    Spacer()
                    Button("Готово") { choosingCards = false }
                        .buttonStyle(.borderless)
                        .keyboardShortcut(.defaultAction)
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(library.standaloneCards) { card in
                            Toggle(isOn: Binding(
                                get: { library.canOpenCard(card.id) },
                                set: { library.setCardVisible($0, for: card.id) }
                            )) {
                                HStack(spacing: 9) {
                                    Image(systemName: card.icon).frame(width: 19).foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                    Text(card.title)
                                    Spacer(minLength: 4)
                                }
                            }
                            .toggleStyle(.switch).controlSize(.small)
                            .accessibilityLabel(card.title)
                            .accessibilityIdentifier("cardVisible." + card.id)
                        }
                        if !saved.cards.isEmpty {
                            Divider()
                            ForEach(saved.cards) { item in
                                HStack {
                                    Text(item.title).lineLimit(2)
                                    Spacer()
                                    Button("Убрать «\(item.title)»", systemImage: "minus.circle") {
                                        removing = item
                                    }
                                    .buttonStyle(.plain)
                                    .labelStyle(.iconOnly).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(390, CGFloat(library.standaloneCards.count + saved.cards.count) * 30 + 8))
                .scrollBounceBehavior(.basedOnSize)
            }
            .padding(16).frame(width: 290)
        }
        .alert("Убрать из карточек?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { item in
            Button("Убрать", role: .destructive) { app.removeSavedCard(item) }
            Button("Отмена", role: .cancel) {}
        } message: { item in Text("«\(item.title)» исчезнет из списка. История чата сохранится.") }
    }
}
