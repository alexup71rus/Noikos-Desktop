import SwiftUI

enum CompanionGalleryFilter: String, CaseIterable {
    case all, live2D, frames

    var title: String {
        switch self {
        case .all: "Все"
        case .live2D: "Live2D"
        case .frames: "Покадровые"
        }
    }

    var hint: String {
        switch self {
        case .all: "Все персонажи, включая Нойкоса"
        case .live2D: "Модели с подвижными частями. Могут следить за курсором и двигать губами в такт речи."
        case .frames: "Готовые последовательности кадров и спрайты. Без слежения за курсором."
        }
    }

    func includes(_ id: String) -> Bool {
        if self == .all { return true }
        if id == DesktopCompanion.cloud { return false }
        let live = id == DesktopCompanion.arch || CompanionModelPack(rawValue: id)?.isLive2D == true
            || id.lowercased().hasSuffix(".model3.json")
        return self == .live2D ? live : !live
    }
}

struct CompanionModelGallery: View {
    private enum Tab: String, CaseIterable {
        case recommended = "Рекомендуемое"
        case installed = "Мои модели"
    }

    @ObservedObject var companion: DesktopCompanion
    @State private var filePanel = FilePanelHost()
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.recommended
    @AppStorage("companion.galleryFilter") private var filter = CompanionGalleryFilter.all
    @State private var pendingDeletion: CompanionModelPack?
    @State private var previewID: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 4)

    private var characters: [GalleryCharacter] {
        let catalog: [GalleryCharacter] = [.cloud, .arch] + CompanionModelPack.allCases.map(GalleryCharacter.pack)
        return catalog.filter { filter.includes($0.id) && (tab == .recommended || isInstalled($0)) }
    }

    private var files: [String] {
        tab == .installed ? companion.recent.filter(filter.includes) : []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text("Модели персонажей").font(.title2.weight(.semibold))
                Spacer()
                Button("Открыть файл…", systemImage: "folder") { filePanel.chooseCompanion(select) }
                    .accessibilityIdentifier("OpenCompanionFile")
                Button("Закрыть") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 12)

            HStack {
                ChoiceBar(title: "Раздел библиотеки", choices: Tab.allCases, selection: $tab, compact: true) { item in
                    Text(item.rawValue)
                }
                .frame(width: 272)
                Spacer()
                ChoiceBar(title: "Тип анимации", choices: CompanionGalleryFilter.allCases,
                          selection: $filter, compact: true) { option in
                    Text(option.title).help(option.hint)
                }
                .frame(width: 300)
                .accessibilityIdentifier("CompanionGalleryFilter")
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 12)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if characters.isEmpty && files.isEmpty {
                        ContentUnavailableView {
                            Label("Нет покадровых персонажей", systemImage: "photo.stack")
                        } description: {
                            Text("Скачайте персонажа из библиотеки или откройте свой pet.json.")
                        } actions: {
                            Button("К рекомендациям") { tab = .recommended }
                        }
                        .frame(maxWidth: .infinity, minHeight: 420)
                    } else {
                        if !characters.isEmpty {
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                                ForEach(characters) { item in card(item) }
                            }
                        }
                        if !files.isEmpty { recentModels }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
            }
            .id(tab.rawValue + filter.rawValue)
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
        .background(filePanel)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("CompanionModelGallery")
        .disabled(previewID != nil)
        .accessibilityHidden(previewID != nil)
        .overlay {
            if let previewID {
                CompanionMotionBrowser(companion: companion, modelID: previewID, back: { self.previewID = nil })
            }
        }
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
        if companion.error == nil { dismiss() }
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
            .overlay(alignment: .bottomLeading) {
                if isInstalled(item) {
                    Button { previewID = item.id } label: {
                        Image(systemName: "play.fill").font(.caption.weight(.bold))
                            .foregroundStyle(Color.accentForeground)
                            .frame(width: 26, height: 26).background(.regularMaterial, in: Circle())
                            .padding(8)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Анимации \(item.name)")
                    .accessibilityIdentifier("CompanionAnimations-\(item.id)")
                    .help("Посмотреть анимации")
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(item.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    .help(item.name)
                HStack(spacing: 5) {
                    if let source = item.source {
                        Text(item.kind).foregroundStyle(.secondary)
                            .help(CompanionGalleryFilter.live2D.includes(item.id) ? CompanionGalleryFilter.live2D.hint : CompanionGalleryFilter.frames.hint)
                        Text("·").foregroundStyle(.secondary).accessibilityHidden(true)
                        Link(item.author, destination: source)
                            .buttonStyle(AccentLinkStyle())
                            .help(item.authorHelp)
                    } else {
                        Text(item.author).foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .lineLimit(1)
                Group {
                    if let license = item.license {
                        Link(license.name, destination: license.url)
                            .buttonStyle(AccentLinkStyle())
                            .help(license.help)
                            .accessibilityHint(license.help)
                    } else {
                        Text(item.kind).foregroundStyle(.secondary)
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
            NoikosCat(phase: .idle, animateIdle: false)
                .frame(width: 106, height: 101)
        case .arch, .pack:
            if let image = item.image {
                Image(nsImage: image).resizable().scaledToFit()
            } else if case .pack(let pack) = item, !pack.isLive2D {
                SpritePreview(pack: pack, installed: companion.installedSpriteURL(pack), tint: item.tint)
            } else {
                Image(systemName: "person.crop.artframe").font(.largeTitle).foregroundStyle(item.tint)
            }
        }
    }

    @ViewBuilder
    private func actions(_ item: GalleryCharacter, active: Bool) -> some View {
        if case .pack(let pack) = item, companion.downloadingModels.contains(pack) {
            HStack(spacing: 8) {
                ProgressView(value: companion.downloadProgress[pack])
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .accessibilityLabel("Загрузка \(item.name)")
                Button { companion.cancelDownload(pack) } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Отменить загрузку")
                .accessibilityLabel("Отменить загрузку \(item.name)")
            }
        } else if case .pack(let pack) = item, !companion.installedModels.contains(pack) {
            Button {
                companion.downloadModel(pack)
            } label: {
                Label("Скачать · \(ModelFile.format(Int64(pack.transferBytes)))", systemImage: "arrow.down.circle")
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
            ForEach(files, id: \.self) { path in
                let url = URL(fileURLWithPath: path)
                let name = DesktopCompanion.localModelName(path)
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
                    Button { previewID = path } label: { Image(systemName: "play.circle") }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentForeground)
                        .accessibilityLabel("Анимации \(name)")
                        .help("Посмотреть анимации")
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

private struct SpritePreview: View {
    let pack: CompanionModelPack
    let installed: URL?
    let tint: Color
    @State private var frame: CGImage?

    var body: some View {
        Group {
            if let frame {
                Image(decorative: frame, scale: 1).resizable().scaledToFit()
            } else if installed == nil {
                AsyncImage(url: pack.spritePreviewURL) { phase in
                    if let image = phase.image {
                        if pack == .starry, let rows = pack.spriteRows {
                            let (w, h) = CompanionSprite.cell(for: pack)
                            Color.clear.aspectRatio(CGFloat(w) / CGFloat(h), contentMode: .fit)
                                .overlay {
                                    GeometryReader { frame in
                                        image.resizable()
                                            .frame(width: frame.size.width * CGFloat(CompanionSprite.columns),
                                                   height: frame.size.height * CGFloat(rows))
                                    }
                                }
                                .clipped()
                        } else {
                            image.resizable().scaledToFit()
                        }
                    } else if phase.error != nil {
                        placeholder
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            } else {
                placeholder
            }
        }
        .task(id: installed) {
            guard let installed else { return }
            frame = await CompanionSprite.preview(at: installed, pack: pack)
        }
    }

    private var placeholder: some View {
        Image(systemName: "person.crop.artframe").font(.largeTitle).foregroundStyle(tint)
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
        case .cloud: "Кот Нойкос"
        case .arch: "Arch-chan"
        case .pack(let pack): pack.name
        }
    }

    var kind: String {
        switch self {
        case .cloud: "Встроенный персонаж"
        case .arch: "Live2D"
        case .pack(let pack) where pack.isFrames: "Кадры"
        case .pack(let pack) where pack.isLive2D: "Live2D"
        case .pack: "Спрайт"
        }
    }

    var author: String {
        switch self {
        case .cloud: "Noikos"
        case .arch: "RavioliMavioli"
        case .pack(let pack): pack.author
        }
    }

    var authorHelp: String {
        switch self {
        case .pack(.dsGirl): "Модель Ruka2 по мотивам рисунка Earmer Carey"
        case .pack(.ds): "Неофициальный персонаж по мотивам логотипа DeepSeek"
        case .pack(.longNiang): "Автор персонажа — ZipZipPipe. Адаптация для dsh-pet — zhangyue311."
        default: "Страница модели от \(author)"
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
            ("MIT", Self.dshPetNotice("mit-license-copyright-c-2026-pessimist0906"),
             "Разрешено коммерческое использование. Сохраняйте уведомление об авторстве и лицензию при распространении.")
        case .pack(.starry), .pack(.longNiang):
            ("CC BY-NC-SA 4.0", URL(string: "https://creativecommons.org/licenses/by-nc-sa/4.0/deed.ru")!,
             "Только для некоммерческого использования. Укажите авторов и сохраните лицензию при публикации изменений.")
        case .pack(.whale):
            ("BSD 3-Clause", URL(string: "https://opensource.org/license/bsd-3-clause")!,
             "При распространении сохраняйте авторство, условия лицензии и отказ от гарантий.")
        case .pack(.refined):
            ("MIT", URL(string: "https://opensource.org/license/mit")!,
             "По мотивам DreamSkin DeepSeek-Whale от powerdog996. Сохраняйте уведомление об авторстве и лицензию.")
        case .pack(.deepChan):
            ("Только для себя", Self.dshPetNotice("deep-chan-pet-assetsdeep-chan"),
             "Неофициальная работа Daizhdd. Только для личного некоммерческого использования.")
        case .pack(.doro):
            ("Только для себя", Self.dshPetNotice("doro-pet-assetsdoro"),
             "Фан-арт по мотивам персонажа Dorothy из Goddess of Victory: Nikke (SHIFT UP). Только для личного некоммерческого использования. Кадры автора распространяются по MIT.")
        case .pack(.jyn), .pack(.jynFoxtail), .pack(.jynLoli):
            ("Только для себя", Self.dshPetNotice("jyn-loli-pet-assetsjyn-loli"),
             "Фан-арт по мотивам знака DeepSeek. Для личного некоммерческого использования. Кадры автора распространяются по MIT.")
        case .pack(.miku):
            ("MIT · Piapro", URL(string: "https://piapro.jp/license/pcl")!,
             "Кадры автора распространяются по MIT. Использование образа Хацунэ Мику регулирует Piapro Character License (Crypton Future Media).")
        case .pack(.gothicAristocrat), .pack(.snowAngel), .pack(.gothicLolita), .pack(.pinkKawaii), .pack(.snowDancer):
            ("CC BY-NC 4.0", URL(string: "https://github.com/xShiroeNguyenx/desktop-companion/blob/2cfbfddc7ed326083d389b31d6efa0e847d6ec86/ASSETS-LICENSE.md")!,
             "Только для некоммерческого использования. Укажите автора, лицензию и внесённые изменения.")
        case .pack(.dsGirl):
            ("CC BY-NC 4.0", URL(string: "https://creativecommons.org/licenses/by-nc/4.0/deed.ru")!,
             "Только для некоммерческого использования. Укажите автора и источник. Автор запрещает прямые трансляции с готовой моделью.")
        case .arch, .pack(.inori), .pack(.ds), .pack(.tml), .pack(.starLan), .pack(.mio), .pack(.puer), .pack(.radium):
            ("CC0", URL(string: "https://creativecommons.org/publicdomain/zero/1.0/deed.ru")!,
             "CC0 1.0 разрешает использование, изменение и распространение, в том числе в коммерческих целях.")
        }
    }

    private static func dshPetNotice(_ section: String) -> URL {
        URL(string: "https://github.com/zhu1090093659/dsh-pet/blob/\(CompanionModelPack.spriteRevision)/THIRD_PARTY_NOTICES.md#\(section)")!
    }

    var tint: Color {
        switch self {
        case .cloud: .purple
        case .arch: .blue
        case .pack(.bird), .pack(.mio), .pack(.miku): .teal
        case .pack(.radium), .pack(.jynFoxtail), .pack(.inori): .orange
        case .pack(.puer), .pack(.longNiang), .pack(.jynLoli), .pack(.gothicAristocrat), .pack(.gothicLolita): .purple
        case .pack(.tml), .pack(.starLan), .pack(.refined), .pack(.jyn): .indigo
        case .pack(.neko), .pack(.starry), .pack(.doro), .pack(.pinkKawaii): .pink
        case .pack(.ds), .pack(.dsGirl), .pack(.snowAngel), .pack(.snowDancer), .pack(.whale), .pack(.deepChan): .cyan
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
