import SwiftUI

struct VoiceSourcePreferences: View {
    @ObservedObject var dialogue: VoiceDialogue
    @ObservedObject var chat: ChatSession
    @ObservedObject var hub: ToolHub
    @ObservedObject var skills: SkillLibrary
    @ObservedObject var models: ModelCatalog
    @EnvironmentObject private var app: ApplicationController
    @Environment(\.dismiss) private var dismiss

    private var supported: Bool {
        chat.modelSupportsTools && (!models.isRemote || models.remoteProfile.tools)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Источники и навыки").font(.title2.weight(.semibold))
                Spacer()
                Button("Готово") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("VoiceSourcesDone")
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
            Divider()
            Form {
                Section {
                    ScreenViewingSettingsLink {
                        dismiss()
                        app.preferences = .screen
                    }
                }
                if !chat.toolsEnabled {
                    Section {
                        Toggle("Использовать инструменты", isOn: $chat.toolsEnabled)
                    }
                } else if !supported {
                    Section {
                        HStack {
                            Text("Модель чата не использует инструменты.")
                            Spacer()
                            settingsLink("Модели", .models)
                        }
                    }
                }
                Section {
                    source("Веб-поиск", "globe", $dialogue.sources.web, id: "Web", available: hub.webEnabled,
                           hint: hub.webSearchProvider.rawValue)
                    source("Погода", "cloud.sun", $dialogue.sources.weather, id: "Weather",
                           available: skills.isEnabled("weather") && skills.isBundled("weather"),
                           hint: "Open-Meteo", page: .skills)
                    source("Знания Kiwix", "books.vertical", $dialogue.sources.knowledge, id: "Knowledge",
                           available: hub.kiwixEnabled && hub.kiwix.enabledCount > 0,
                           page: hub.kiwixEnabled ? .kiwix : .tools)
                    source("Напоминания", "bell", $dialogue.sources.reminders, id: "Reminders",
                           available: skills.isEnabled("reminders") && skills.isBundled("reminders"),
                           hint: "Создавать голосом", page: .skills)
                    source("Память", "brain.head.profile", $dialogue.sources.memory, id: "Memory",
                           available: hub.factsEnabled)
                    source("Документы", "folder", $dialogue.sources.documents, id: "Documents",
                           available: hub.libraryEnabled && hub.documents.enabledCount > 0,
                           page: hub.libraryEnabled ? .documents : .tools)
                    source("Другие навыки", "square.stack.3d.up", $dialogue.sources.skills, id: "Skills")
                } footer: {
                    Text("Поиск и чтение работают без подтверждения. Облачная модель получает найденные данные, поисковик — запрос, Open-Meteo — город.")
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(!supported || !chat.toolsEnabled)
            }
            .formStyle(.grouped)
            .disabled(dialogue.active)
        }
        .frame(width: 498, height: supported && chat.toolsEnabled ? 536 : 592)
    }

    private func source(_ label: String, _ symbol: String, _ selection: Binding<Bool>, id: String,
                        available: Bool = true, hint: String? = nil, page: PreferencesPage = .tools) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(Color.accentForeground)
            Text(label)
            Spacer()
            if !available {
                settingsLink(page == .tools ? "Включить в инструментах" : "Настроить", page)
            } else if let hint {
                Text(hint).font(.callout).foregroundStyle(.secondary)
            }
            Toggle(label, isOn: available ? selection : .constant(false))
                .labelsHidden().toggleStyle(.switch).disabled(!available)
                .accessibilityIdentifier("VoiceSource" + id)
        }
    }

    private func settingsLink(_ label: String, _ page: PreferencesPage) -> some View {
        Button(label) {
            dismiss()
            app.preferences = page
        }
        .buttonStyle(AccentLinkStyle())
    }
}
