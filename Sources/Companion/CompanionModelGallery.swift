import SwiftUI

struct CompanionModelGallery: View {
    private enum Tab: String, CaseIterable {
        case recommended = "Рекомендуемое"
        case installed = "Мои модели"
    }

    @ObservedObject var companion: DesktopCompanion
    let onImport: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.recommended
    @State private var pendingDeletion: CompanionModelPack?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 4)

    private var recommended: [GalleryCharacter] {
        [.cloud, .arch, .pack(.bird), .pack(.tml), .pack(.radium), .pack(.puer), .pack(.neko)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("Модели персонажей").font(.title2.weight(.semibold))
                Spacer()
                Button("Открыть файл…", systemImage: "folder", action: onImport)
                Button("Закрыть") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 12)

            ChoiceBar(title: "Раздел библиотеки", choices: Tab.allCases, selection: $tab, compact: true) { item in
                Text(item.rawValue)
            }
            .frame(width: 272)
            .padding(.horizontal, 22)
            .padding(.bottom, 12)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                        ForEach(recommended.filter { tab == .recommended || isInstalled($0) }) { item in
                            card(item)
                        }
                    }
                    if tab == .installed, !companion.recent.isEmpty {
                        recentModels
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
            }
            .id(tab)
            .frame(height: 472)
            if let error = companion.error {
                Divider()
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
            }
        }
        .frame(width: 730)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("CompanionModelGallery")
        .alert(item: $pendingDeletion) { pack in
            Alert(title: Text("Удалить \(pack.name)?"),
                  message: Text("Модель можно будет скачать снова."),
                  primaryButton: .destructive(Text("Удалить")) { companion.deleteModel(pack) },
                  secondaryButton: .cancel(Text("Отмена")))
        }
    }

    private func isInstalled(_ item: GalleryCharacter) -> Bool {
        guard case .pack(let pack) = item else { return true }
        return companion.installedModels.contains(pack)
    }

    private func select(_ id: String) {
        companion.select(id)
        if companion.selection == id, companion.error == nil { dismiss() }
    }

    private func card(_ item: GalleryCharacter) -> some View {
        let active = companion.selection == item.id
        return VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                LinearGradient(colors: [item.tint.opacity(0.10), item.tint.opacity(0.24)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                preview(item)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
                if active {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.actionFill)
                        .padding(9)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 112)

            VStack(alignment: .leading, spacing: 5) {
                Text(item.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    .help(item.name)
                Text(item.kind).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 5) {
                    if let source = item.source {
                        Link(item.author, destination: source)
                            .buttonStyle(AccentLinkStyle())
                            .help("Страница модели от \(item.author)")
                    } else {
                        Text(item.author).foregroundStyle(.secondary)
                    }
                    if let license = item.license {
                        Text("·").foregroundStyle(.secondary).accessibilityHidden(true)
                        Link(license.name, destination: license.url)
                            .buttonStyle(AccentLinkStyle())
                            .help(license.help)
                            .accessibilityHint(license.help)
                    }
                }
                .font(.caption)
                .lineLimit(1)
                .padding(.bottom, 4)
                actions(item, active: active)
                    .frame(height: 22)
                if case .pack(let pack) = item, let error = companion.modelErrors[pack] {
                    Text(error).font(.caption).foregroundStyle(Color.errorText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(active ? Color.accentForeground : Color.primary.opacity(0.10), lineWidth: active ? 2 : 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("CompanionCard-\(item.id)")
    }

    @ViewBuilder
    private func preview(_ item: GalleryCharacter) -> some View {
        switch item {
        case .cloud:
            GemCloud(phase: .idle, animateIdle: false)
                .frame(width: 106, height: 101)
        case .arch, .pack:
            if let image = item.image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "person.crop.artframe").font(.largeTitle).foregroundStyle(item.tint)
            }
        }
    }

    @ViewBuilder
    private func actions(_ item: GalleryCharacter, active: Bool) -> some View {
        if case .pack(let pack) = item, companion.downloadingModels.contains(pack) {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Загрузка…").font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityLabel("Загрузка \(item.name)")
        } else if case .pack(let pack) = item, !companion.installedModels.contains(pack) {
            Button {
                companion.downloadModel(pack)
            } label: {
                Label("Скачать · \((pack.download.bytes + 500_000) / 1_000_000) МБ", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderedProminent).tint(.actionFill)
            .controlSize(.small)
            .accessibilityLabel("Скачать \(item.name)")
        } else {
            HStack(spacing: 6) {
                if active {
                    Text("Выбрана").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                } else {
                    Button("Выбрать") { select(item.id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Выбрать \(item.name)")
                }
                Spacer(minLength: 0)
                if case .pack(let pack) = item {
                    Button { pendingDeletion = pack } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Удалить скачанную модель…")
                        .accessibilityLabel("Удалить \(item.name)")
                }
            }
        }
    }

    private var recentModels: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Открытые файлы").font(.headline)
            ForEach(companion.recent, id: \.self) { path in
                let url = URL(fileURLWithPath: path)
                let name = url.deletingPathExtension().deletingPathExtension().lastPathComponent
                HStack(spacing: 10) {
                    Button { select(path) } label: {
                        HStack {
                            Image(systemName: companion.selection == path ? "checkmark.circle.fill" : "folder")
                                .foregroundStyle(Color.accentForeground)
                            Text(name).fontWeight(.medium)
                            Text(url.deletingLastPathComponent().path).foregroundStyle(.secondary)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .lineLimit(1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(path)
                    Button { companion.forget(path) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Убрать из списка, сохранив файлы")
                        .accessibilityLabel("Убрать \(name) из списка")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}

private enum GalleryCharacter: Identifiable {
    case cloud, arch, pack(CompanionModelPack)

    var id: String {
        switch self {
        case .cloud: DesktopCompanion.cloud
        case .arch: DesktopCompanion.arch
        case .pack(let pack): pack.id
        }
    }

    var name: String {
        switch self {
        case .cloud: "Облако"
        case .arch: "Arch-chan"
        case .pack(let pack): pack.name
        }
    }

    var kind: String {
        switch self {
        case .cloud: "Встроенный персонаж"
        case .arch: "Live2D · встроенная"
        case .pack(let pack): pack.spriteRows == nil ? "Live2D" : "Спрайтовая анимация"
        }
    }

    var author: String {
        switch self {
        case .cloud: "SuperGem"
        case .arch: "RavioliMavioli"
        case .pack(let pack): pack.author
        }
    }

    var source: URL? {
        switch self {
        case .cloud: nil
        case .arch: URL(string: "https://github.com/LunaTheFoxgirl/archlive2d")!
        case .pack(let pack): pack.source
        }
    }

    var license: (name: String, url: URL, help: String)? {
        switch self {
        case .cloud: nil
        case .pack(.bird):
            ("Apache 2.0", URL(string: "https://www.apache.org/licenses/LICENSE-2.0")!,
             "Разрешено коммерческое использование. Сохраняйте уведомления об авторстве и лицензию при распространении.")
        case .pack(.neko):
            ("MIT", URL(string: "https://github.com/zhu1090093659/dsh-pet/blob/8c8e17d6f81b02f93c254e7da8a38c9489c5d105/THIRD_PARTY_NOTICES.md#mit-license-copyright-c-2026-pessimist0906")!,
             "Разрешено коммерческое использование. Сохраняйте уведомление об авторстве и лицензию при распространении.")
        case .arch, .pack:
            ("CC0", URL(string: "https://creativecommons.org/publicdomain/zero/1.0/deed.ru")!,
             "CC0 1.0 разрешает использование, изменение и распространение, в том числе в коммерческих целях.")
        }
    }

    var tint: Color {
        switch self {
        case .cloud: .purple
        case .arch: .blue
        case .pack(.bird): .teal
        case .pack(.radium): .orange
        case .pack(.puer): .purple
        case .pack(.tml): .indigo
        case .pack(.neko): .pink
        }
    }

    @MainActor var image: NSImage? { Self.previews[id] }

    @MainActor private static let previews: [String: NSImage] = {
        let arch = LiveCharacter.bundledURL
        let gallery = arch.deletingLastPathComponent().appending(path: "Gallery", directoryHint: .isDirectory)
        var images: [String: NSImage] = [:]
        images[DesktopCompanion.arch] = NSImage(contentsOf: arch.appending(path: "Preview.png"))
        for pack in CompanionModelPack.allCases {
            images[pack.id] = NSImage(contentsOf: gallery.appending(path: "\(pack.id).png"))
        }
        return images
    }()
}
