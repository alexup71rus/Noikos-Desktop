import SwiftUI
import UniformTypeIdentifiers

struct CompanionPreferences: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var filePanel = FilePanelHost()
    @ObservedObject var companion: DesktopCompanion
    @State private var help = false
    @State private var gallery = false
    @State private var animations = false
    @State private var dropping = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Показывать на рабочем столе") {
                    if companion.enabled {
                        Button("Вернуть на экран", action: companion.resetPosition)
                            .buttonStyle(AccentLinkStyle())
                            .accessibilityIdentifier("RestoreCompanion")
                            .help("Заново показать персонажа в правом нижнем углу")
                    }
                    Toggle("Показывать на рабочем столе", isOn: $companion.enabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityIdentifier("ShowCompanion")
                }
                HStack(spacing: 20) {
                    CompanionPreview(companion: companion)
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Персонаж", selection: Binding(get: { companion.selection }, set: companion.select)) {
                            Text("Облако").tag(DesktopCompanion.cloud)
                            Text("Arch-chan").tag(DesktopCompanion.arch)
                            ForEach(CompanionModelPack.allCases) { pack in
                                if companion.installedModels.contains(pack) || companion.selection == pack.id {
                                    Text(pack.name).tag(pack.id)
                                }
                            }
                            if !companion.recent.isEmpty {
                                Divider()
                                ForEach(companion.recent, id: \.self) { path in
                                    Text(DesktopCompanion.localModelName(path))
                                        .tag(path)
                                }
                            }
                        }
                        .labelsHidden()
                        .accessibilityLabel("Персонаж")
                        .accessibilityIdentifier("SelectCompanion")
                        .lineLimit(1)
                        .frame(maxWidth: 250, alignment: .leading)
                        HStack(spacing: 8) {
                            Button("Библиотека моделей…") {
                                companion.refreshModels()
                                gallery = true
                            }
                            .accessibilityIdentifier("CompanionModelLibrary")
                            Button("Анимации…", systemImage: "play.circle") { animations = true }
                                .accessibilityIdentifier("CompanionAnimations")
                        }
                        HStack(spacing: 8) {
                            Button("Открыть свою модель…") { filePanel.chooseCompanion(companion.select) }
                            Button { help.toggle() } label: { Image(systemName: "questionmark.circle") }
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.accentForeground)
                                .accessibilityLabel("Как подключить свою модель")
                                .popover(isPresented: $help, arrowEdge: .bottom) { ModelHelp() }
                        }
                        if companion.recent.contains(companion.selection) {
                            Menu("Файлы модели") {
                                Button("Перечитать файлы") { companion.select(companion.selection) }
                                Button("Показать в Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: companion.selection)])
                                }
                                Button("Убрать из списка") { companion.forget(companion.selection) }
                            }
                            .menuStyle(.borderlessButton).fixedSize()
                        } else {
                            Text("Перетащите папку модели, .model3.json или pet.json на портрет.")
                                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 6)
                .overlay { if dropping { RoundedRectangle(cornerRadius: 16).stroke(Color.actionFill, lineWidth: 2) } }
                .dropDestination(for: URL.self) { urls, _ in
                    guard urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                    companion.select(url.path)
                    return true
                } isTargeted: { dropping = $0 }
                if let error = companion.error {
                    Text(error).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section {
                HStack(spacing: 10) {
                    Slider(value: $companion.height, in: DesktopCompanion.heightRange, step: 1) { Text("Высота") }
                    TextField("Высота в пунктах", value: $companion.height, format: .number.precision(.fractionLength(0)))
                        .labelsHidden().textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing).monospacedDigit().frame(width: 54)
                        .accessibilityIdentifier("CompanionHeight")
                    Text("пт").foregroundStyle(.secondary)
                    Button("Сбросить", action: companion.resetHeight).disabled(!companion.hasCustomHeight)
                        .help("Вернуть высоту по умолчанию")
                }
                if let character = companion.character {
                    if character.hasPhysics && !reduceMotion {
                        HStack(spacing: 10) {
                            Slider(value: $companion.physicsStrength, in: 0...2, step: 0.01) { Text("Физика") }
                                .accessibilityIdentifier("CompanionPhysics")
                                .accessibilityValue(physicsPercent)
                                .help("0% отключает физику, 100% — исходное значение модели")
                            Button(physicsPercent) { companion.physicsStrength = 1 }
                                .buttonStyle(AccentLinkStyle()).monospacedDigit()
                                .frame(width: 54, alignment: .trailing)
                                .help("Вернуть 100%")
                                .accessibilityIdentifier("ResetCompanionPhysics")
                                .accessibilityLabel("Вернуть физику к 100%")
                        }
                    } else {
                        LabeledContent("Физика") {
                            Text(character.hasPhysics ? "В macOS включено уменьшение движения" : "Модель не поддерживает физику")
                                .foregroundStyle(.secondary).font(.callout)
                        }
                    }
                }
                LabeledContent("Частота кадров") {
                    ChoiceBar(title: "Частота кадров", choices: CompanionFrameRate.allCases,
                              selection: $companion.frameRate, compact: true) { rate in
                        Text(String(rate.rawValue)).monospacedDigit()
                    }
                    .frame(width: 190)
                    .accessibilityIdentifier("CompanionFPS")
                }
                Toggle("Субтитры", isOn: $companion.subtitlesEnabled)
                if let app = companion.app {
                    ScreenCommentsRow(comments: app.dialogue.screenComments, dialogue: app.dialogue,
                                      companion: companion, models: app.workspace.models, chat: app.workspace.chat)
                }
                DisclosureGroup("Поведение") {
                    HStack {
                        Slider(value: $companion.opacity, in: 0.35...1, step: 0.05) { Text("Непрозрачность") }
                        Text(companion.opacity, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().frame(minWidth: 48, alignment: .trailing)
                    }
                    Toggle("Следить за курсором вблизи", isOn: $companion.followsPointer)
                        .disabled(companion.sprite != nil)
                        .help("Персонаж переводит взгляд на курсор, когда вы двигаете им рядом.")
                    if companion.sprite != nil {
                        Text("Доступно для облака и моделей Live2D.").font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Движения в покое", isOn: $companion.animateIdle)
                        .help("У облака и Live2D в покое взгляд плавно перемещается по центру экрана.")
                    Toggle("Поверх полноэкранных приложений", isOn: $companion.showInFullScreen)
                    Toggle("Пропускать клики", isOn: $companion.clickThrough)
                        .accessibilityIdentifier("CompanionClickThrough")
                }
            } footer: {
                Text(companion.clickThrough ? "Чтобы переместить персонажа, снимите галочку «Пропускать клики» здесь или в меню SuperGem." :
                     "Клик запускает анимацию. Для чата и других действий нажмите правой кнопкой. Персонажа можно перетащить за край экрана.")
            }
        }
        .formStyle(.grouped)
        .background(filePanel)
        .sheet(isPresented: $gallery) {
            CompanionModelGallery(companion: companion)
        }
        .sheet(isPresented: $animations) {
            CompanionMotionBrowser(companion: companion, modelID: companion.selection)
                .frame(height: 508)
        }
        .onAppear {
            companion.refreshModels()
            companion.loadPreview()
        }
    }

    private var physicsPercent: String {
        companion.physicsStrength.formatted(.percent.precision(.fractionLength(0)))
    }
}

private struct CompanionPreview: View {
    @ObservedObject var companion: DesktopCompanion
    @State private var testing = false
    @State private var level: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let available = companion.phase == .idle || companion.phase == .happy
        let help = testing ? "Остановить показ" : "Показать реакцию на речь без звука"
        CompanionPortrait(companion: companion, speechPreview: testing && available ? level : nil)
            .frame(width: 158, height: 144)
            .background(Color.accentForeground.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
            .onTapGesture { testing = false; companion.react() }
            .help("Проверить анимацию")
            .overlay(alignment: .bottomTrailing) {
                if !reduceMotion || companion.character?.lipSyncIDs.isEmpty == false {
                    Button { testing.toggle() } label: {
                        Image(systemName: testing ? "stop.fill" : "waveform")
                            .frame(width: 26, height: 26)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentForeground)
                    .padding(6)
                    .help(help)
                    .accessibilityLabel(help)
                    .accessibilityIdentifier("PreviewSpeechMotion")
                    .disabled(!available)
                }
            }
            .onChange(of: available) { if !available { testing = false } }
            .onChange(of: companion.selection) { testing = false }
            .task(id: testing) {
                guard testing else { return }
                // A silent test in the portrait never starts audio or changes the desktop companion.
                for amplitude in [0.2, 0.75, 0.34, 0.6, 0, 0.1, 0.8, 0.36, 0.65, 0.2, 0, 0, 0.58, 0.85, 0.22, 0.48, 0.1, 0] {
                    level = amplitude
                    do { try await Task.sleep(for: .milliseconds(110)) } catch { return }
                }
                testing = false
            }
    }
}

extension FilePanelHost {
    func chooseCompanion(_ selected: @escaping (String) -> Void) {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = true
        picker.allowedContentTypes = [.json, .folder]
        picker.message = "Выберите папку модели, файл Live2D (.model3.json) или анимацию dsh-pet (pet.json)."
        picker.prompt = "Открыть"
        present(picker) { selected($0.path) }
    }
}

private struct ModelHelp: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Своя модель").font(.title2.bold())
            Text("Для покадровой анимации dsh-pet откройте pet.json с форматом frames2d. Оставьте папки с кадрами рядом с файлом.")
            Text("Live2D").font(.headline)
            HStack(spacing: 16) {
                Link("Примеры Live2D ↗", destination: URL(string: "https://www.live2d.com/en/learn/sample/")!)
                Link("Модели на BOOTH ↗", destination: URL(string: "https://booth.pm/en/search/vtuber%20model?max_price=0&tags%5B%5D=live2d")!)
            }
            Text("1. Распакуйте архив. Найдите файл .model3.json рядом с .moc3 и папкой текстур.")
            Text("2. Перетащите .model3.json или всю папку на портрет. Сохраните расположение файлов на диске.")
            Text("3. Для своего рисунка разделите лицо, глаза, рот и тело на слои в PSD. Настройте движение в Cubism Editor и экспортируйте модель в MOC3.")
            Text("После правок выберите «Файлы модели» → «Перечитать файлы».").foregroundStyle(.secondary)
            Link("Руководство по экспорту ↗", destination: URL(string: "https://docs.live2d.com/en/cubism-editor-manual/export-moc3-motion3-files/")!)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 310, alignment: .leading)
        .buttonStyle(AccentLinkStyle())
        .padding(20)
    }
}
