import SwiftUI

// The native macOS link button can keep its system blue even with an explicit tint.
struct AccentLinkStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? Color.accentForeground : Color.secondary)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .contentShape(Rectangle())
    }
}

struct MaterialBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = material
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct NoikosMark: View {
    var size: CGFloat
    static let image: NSImage? = {
        let url = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.url(forResource: "Noikos", withExtension: "svg")
            : URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "Resources/Noikos.svg")
        return url.flatMap(NSImage.init(contentsOf:))
    }()

    var body: some View {
        Group {
            if let icon = Self.image { Image(nsImage: icon).resizable() }
            else { Image(systemName: "cat.fill").resizable().foregroundStyle(Color.actionFill.gradient) }
        }
        .aspectRatio(contentMode: .fit)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct RemovalStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let tint = enabled ? Color.errorText : Color.secondary
        configuration.label
            .font(.callout.weight(.medium))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(tint)
            .tint(tint)
            .padding(.horizontal, compact ? 0 : 13)
            .frame(width: compact ? 28 : nil, height: compact ? 28 : 32)
            .background(tint.opacity(enabled ? (configuration.isPressed ? 0.21 : 0.11) : 0.055),
                        in: RoundedRectangle(cornerRadius: compact ? 14 : 9))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.66)
    }
}

struct RemoveButton: View {
    let label: String
    let action: () -> Void

    init(_ label: String, action: @escaping () -> Void) {
        self.label = label
        self.action = action
    }

    var body: some View {
        Button(role: .destructive, action: action) {
            Image(systemName: "trash").font(.system(size: 13, weight: .medium))
        }
        .buttonStyle(RemovalStyle(compact: true))
        .help(label + "…")
        .accessibilityLabel(label)
    }
}

struct RoundButton: View {
    let icon: String
    let label: String
    var diameter: CGFloat = 30
    var action: () -> Void
    @State private var hovered = false

    init(_ icon: String, _ label: String, diameter: CGFloat = 30, action: @escaping () -> Void) {
        self.icon = icon
        self.label = label
        self.diameter = diameter
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: diameter * 0.48, weight: .medium))
                .frame(width: diameter, height: diameter)
                .background(.primary.opacity(hovered ? 0.085 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

extension ModelCatalog {
    var activeName: String {
        if isRemote { return remoteProfile.displayName }
        return current?.displayName ?? "Выбрать модель"
    }

    var compactName: String {
        isRemote ? activeName : current?.compactName ?? activeName
    }

    var hasSelection: Bool { isRemote || current != nil }
}

extension ModelFile {
    var compactName: String {
        if family == .gigachat, let suffix = displayName.range(of: " · Q") {
            return String(displayName[..<suffix.lowerBound])
        }
        return displayName
    }
}

extension ToolGroup {
    var icon: String {
        switch self {
        case .kiwix: "books.vertical"
        case .web: "globe"
        case .files: "folder"
        case .facts: "brain.head.profile"
        case .mcp: "cable.connector"
        }
    }
}

extension SkillInfo {
    var icon: String {
        switch id {
        case "converter": "arrow.left.arrow.right"
        case "currency": "banknote"
        case "diagram": "point.3.connected.trianglepath.dotted"
        case "expenses": "wallet.bifold"
        case "chart": "chart.xyaxis.line"
        case "qr": "qrcode"
        case "recipes": "fork.knife"
        case "weather": "cloud.sun"
        case "reminders": "checklist"
        case "randomizer": "dice"
        default: "puzzlepiece.extension"
        }
    }
}

struct ModelFeatures: View {
    let vision: Bool
    let thinking: Bool
    let tools: Bool

    init(_ model: ModelFile, installed: Bool, capabilities: ModelCapabilities?) {
        if installed {
            vision = capabilities?.vision == true
            thinking = (capabilities?.thinking ?? .none) != .none
        } else {
            vision = model.projector != nil
            thinking = RecommendedModels.current.suggestsThinking(for: model)
        }
        tools = capabilities?.templateTools == true
    }

    init(_ profile: RemoteProfile) {
        vision = profile.vision
        thinking = profile.thinkingSupport != .none
        tools = profile.tools
    }

    var body: some View {
        if vision || thinking || tools {
            HStack(spacing: 5) {
                if vision { badge("Зрение", "eye", .accentForeground) }
                if thinking { badge("Рассуждения", "brain.head.profile", .reasoningForeground) }
                if tools { badge("Инструменты", "wrench.and.screwdriver", .toolsForeground) }
            }.fixedSize()
        }
    }

    private func badge(_ title: String, _ symbol: String, _ tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 24, height: 24)
            .background(tint.opacity(0.13), in: Circle())
            .help(title).accessibilityLabel(title)
    }
}

struct CPUThreadPicker: View {
    @ObservedObject var chat: ChatSession
    let model: ModelFile

    var selection: Binding<Int> {
        Binding(get: { Int(chat.computeSettings(for: model).threads) },
                set: { chat.setCPUThreads($0, for: model) })
    }

    var body: some View {
        Picker("Потоки CPU", selection: selection) {
            ForEach(1...DesktopCompute.maximum, id: \.self) { count in
                Text("\(count)").tag(count)
            }
        }
    }
}

struct ComputeModePicker: View {
    @ObservedObject var chat: ChatSession
    let model: ModelFile

    var body: some View {
        Picker("Вычисления", selection: Binding(
            get: { chat.computeMode(for: model) },
            set: { chat.setComputeMode($0, for: model) }
        )) {
            ForEach(chat.computeModes(for: model), id: \.self) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .disabled(chat.localGenerationActive)
    }
}

struct ModelMemoryButton: View {
    @ObservedObject var memory: ModelMemory
    var compact = false

    private var title: String {
        if memory.isLoading { return compact ? "Отменить" : "Отменить загрузку в память" }
        if memory.isLoaded { return compact ? "Выгрузить" : "Выгрузить из памяти" }
        return compact ? "Загрузить" : "Загрузить в память"
    }

    var body: some View {
        Button(title) {
            if memory.isLoaded || memory.isLoading { memory.unload() }
            else { memory.load() }
        }
        .disabled(memory.target == nil)
        .accessibilityIdentifier("ToggleModelMemory")
    }
}

struct ModelMenu: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var models: ModelCatalog
    @ObservedObject var chat: ChatSession
    @ObservedObject var memory: ModelMemory
    var quick = false
    @State private var renaming: Conversation?
    @State private var title = ""

    private var toolsLabel: String {
        guard chat.conversationToolsEnabled else { return "Выключены для чата" }
        if chat.conversationRemote?.tools == false { return "Выключены у модели" }
        return chat.conversationSupportsTools ? "Включены" : "Недоступны для модели"
    }

    var body: some View {
        if chat.configuration != nil {
            Menu {
                let host = chat.conversationRemote?.endpoint?.host
                Text(chat.conversationModelName)
                Text(host ?? (chat.conversationModel == nil ? "Модель недоступна" : "На Mac"))
                Text("Инструменты · " + toolsLabel)
                if let entry = app.workspace.conversations.first(where: { $0.id == app.workspace.tab.id }) {
                    Divider()
                    Button("Переименовать чат…", systemImage: "pencil") {
                        title = entry.title
                        renaming = entry
                    }
                }
            } label: {
                modelLabel(name: chat.conversationModelName, icon: chat.conversationRemote == nil ? "macbook" : "cloud")
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .help("Модель этого чата · " + chat.conversationModelName)
            .accessibilityLabel("Модель")
            .accessibilityValue(chat.conversationModelName)
            .alert("Название чата", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
                   presenting: renaming) { row in
                TextField("Название", text: $title)
                Button("Отмена", role: .cancel) {}
                Button("Сохранить") { app.workspace.rename(row.id, to: title) }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } else {
            picker
        }
    }

    private var picker: some View {
        let selection = ChatModelSelection(chat: chat) { chat.error = $0 }
        return Menu {
            if !models.installed.isEmpty {
                Section("На Mac") {
                    ForEach(models.installed) { model in
                        Button {
                            selection.local(model)
                        } label: {
                            Label(model.displayName, systemImage: models.selection == model.id ? "checkmark" : "cpu")
                        }
                        .disabled(!models.canUse(model) || chat.busy)
                    }
                    if let model = models.current {
                        Divider()
                        let mode = chat.computeMode(for: model)
                        Menu("Вычисления · \(mode.rawValue)") {
                            ComputeModePicker(chat: chat, model: model).pickerStyle(.inline)
                        }.disabled(chat.localGenerationActive)
                        if mode.usesCPUThreads {
                            Menu("Потоки CPU · \(chat.computeSettings(for: model).threads)") {
                                CPUThreadPicker(chat: chat, model: model).pickerStyle(.inline)
                            }
                        }
                        ModelMemoryButton(memory: memory)
                            .disabled(chat.localGenerationActive || models.checkingModel)
                    }
                }
            }
            if !models.providers.isEmpty {
                Section("Облако") {
                    ForEach(models.providers) { provider in
                        Menu {
                            if provider.chatModels.isEmpty {
                                Text("Список моделей пуст")
                            } else {
                                ForEach(provider.chatModels, id: \.model) { profile in
                                    let selected = models.isRemote && models.activeProviderID == provider.id
                                        && models.remoteProfile.model == profile.model
                                    Button {
                                        selection.remote(profile, provider: provider.id)
                                    } label: {
                                        Label(profile.displayName, systemImage: selected ? "checkmark" : "cloud")
                                    }
                                }
                            }
                        } label: {
                            Label(provider.name, systemImage: models.isRemote && models.activeProviderID == provider.id ? "checkmark" : "cloud")
                        }
                        .disabled(chat.busy)
                    }
                }
            }
            if !chat.adapters.available.isEmpty {
                Menu("Адаптер LoRA") {
                    Button(chat.adapters.selected == nil ? "✓ Без адаптера" : "Без адаптера") { chat.adapters.select(nil) }
                    ForEach(chat.adapters.available) { adapter in
                        Button((adapter.id == chat.adapters.selected?.id ? "✓ " : "") + adapter.title) {
                            chat.adapters.select(adapter.id)
                        }
                    }
                }
                .disabled(chat.localGenerationActive)
            }
            Divider()
            Button("Управление моделями…") { app.openSettings(.models) }
            Button("Параметры ответа…") { app.openSettings(.generation) }
        } label: {
            modelLabel(name: models.compactName, icon: models.hasSelection ? (models.isRemote ? "cloud" : "macbook") : nil)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .help(memory.loadError ?? models.activeName)
        .accessibilityLabel("Модель")
        .accessibilityValue(models.activeName)
    }

    // The title bar already supplies its own glass background.
    private func modelLabel(name: String, icon: String?) -> some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: quick ? 13 : 15, weight: .medium))
                    .foregroundStyle(Color.accentForeground)
            }
            Text(verbatim: name)
                .font(.system(size: quick ? 13 : 15, weight: .semibold))
                .truncationMode(.middle).lineLimit(1)
            if chat.configuration == nil, models.checkingModel || memory.isLoading {
                ProgressView().controlSize(.mini)
            } else if chat.configuration == nil && memory.loadError != nil {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.warningText)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
        }
        .frame(minHeight: 28)
        .contentShape(Rectangle())
    }
}
