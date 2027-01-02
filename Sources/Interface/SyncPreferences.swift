import SwiftUI
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif

struct SyncPreferences: View {
    @ObservedObject var sync: DeviceSync
    let database: URL
    @State private var wireless = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "macbook.and.iphone")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color.accentForeground)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("С iPhone по USB").font(.headline)
                        status.font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    if sync.running {
                        Button("Остановить") { sync.cancel() }
                            .disabled(sync.stopping)
                            .accessibilityIdentifier("sync.cancel")
                    } else {
                        Button("Синхронизировать") { sync.start() }
                            .buttonStyle(.borderedProminent)
                            .tint(Color.actionFill)
                            .disabled(sync.chosen.isEmpty)
                            .accessibilityIdentifier("sync.start")
                    }
                }
                .controlSize(.large).frame(minHeight: 50).padding(.vertical, 6)
            }
            Section {
                ForEach(DeviceSync.Part.allCases) { part in
                    row(part)
                }
            } header: {
                Text("Что синхронизировать")
            } footer: {
                Text("Обмен в обе стороны. Удаления переносятся только для напоминаний Noikos.")
            }
#if canImport(NoikosSearchKit) && NOIKOS_SEARCH_USB_SYNC
            Section {
                Button {
                    wireless = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi").foregroundStyle(Color.accentForeground).frame(width: 26)
                        Text("Поиск и новости по Wi-Fi")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(sync.running)
                .accessibilityIdentifier("sync.wifi")
                .sheet(isPresented: $wireless) {
                    NavigationStack {
                        SearchSyncView(database: database)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Закрыть") { wireless = false }.keyboardShortcut(.cancelAction)
                                }
                            }
                    }
                    .frame(minWidth: 450, idealWidth: 490, minHeight: 470, idealHeight: 530)
                }
            }
#endif
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var status: some View {
        if let message = sync.problem {
            Text(message).foregroundStyle(Color.warningText)
        } else if sync.running {
            Text(sync.stopping ? "Останавливаю…" : sync.current == nil ? "Подключаюсь к iPhone…" : "Проверено \(sync.finishedCount) из \(sync.chosen.count)")
                .monospacedDigit().foregroundStyle(.secondary)
        } else if sync.failedCount > 0 {
            Text("Не удалось синхронизировать \(sync.failedCount) из \(sync.chosen.count)").foregroundStyle(Color.warningText)
        } else if !sync.results.isEmpty {
            Label("Синхронизация завершена", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        } else {
            Text("Подключите iPhone кабелем и откройте на нём Noikos.").foregroundStyle(.secondary)
        }
    }

    private func row(_ part: DeviceSync.Part) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { sync.chosen.contains(part) }, set: { sync.choose(part, $0) })) {
                HStack(spacing: 10) {
                    Image(systemName: part.icon).font(.system(size: 15, weight: .medium))
                        .frame(width: 30, height: 30).foregroundStyle(.white)
                        .background(part.tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(part.title).fontWeight(.medium).foregroundStyle(Color.primary)
                        detail(part).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .toggleStyle(.checkbox)
            .disabled(sync.running || !part.available)
            .accessibilityIdentifier("sync." + part.rawValue)
            if sync.current == part {
                ProgressView().controlSize(.small)
            } else if let result = sync.results[part] {
                switch result {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            } else if let date = sync.updated[part] {
                Text(date, format: .dateTime.day().month().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
    }

    @ViewBuilder private func detail(_ part: DeviceSync.Part) -> some View {
        if !part.available {
            Text("Требуется обновление Noikos Search").foregroundStyle(.secondary)
        } else if sync.current == part, let progress = sync.progress {
            Text(progress).foregroundStyle(Color.accentForeground)
        } else if let result = sync.results[part] {
            switch result {
            case .done(let text): Text(text).foregroundStyle(.secondary)
            case .failed(let text): Text(text).foregroundStyle(Color.errorText)
            }
        } else {
            Text(part.detail).foregroundStyle(.secondary)
        }
    }
}

private extension DeviceSync.Part {
    var detail: String {
        switch self {
        case .search: "Сохранённые страницы, статьи и RSS-подписки"
        case .kiwix: "Недостающие офлайн-справочники"
        case .roles: "Названия, промпты и роль для новых чатов"
        case .memory: "Личные факты"
        case .reminders: "Созданные в Noikos напоминания и их состояние"
        }
    }
    var icon: String {
        switch self {
        case .search: "globe"
        case .kiwix: "books.vertical.fill"
        case .roles: "person.2.fill"
        case .memory: "brain.head.profile"
        case .reminders: "checklist"
        }
    }
    var tint: Color {
        switch self {
        case .search: .teal
        case .kiwix: .orange
        case .roles: .indigo
        case .memory: .purple
        case .reminders: .blue
        }
    }
}
