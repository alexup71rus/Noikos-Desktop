import SwiftUI

struct ReminderDraft: Identifiable {
    let item: NoikosReminder
    let isNew: Bool

    var id: UUID { item.id }

    init(title: String = "") {
        item = NoikosReminder(title: title)
        isNew = true
    }

    init(editing item: NoikosReminder) {
        self.item = item
        isNew = false
    }
}

struct ReminderPreferences: View {
    @Environment(\.locale) private var locale
    @ObservedObject var store: ReminderStore
    let edit: (NoikosReminder) -> Void
    @State private var removing: NoikosReminder?
    @State private var problem: String?
    @State private var requesting = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            #if os(macOS)
            Form { sections(now: context.date) }.formStyle(.grouped)
            #else
            List { sections(now: context.date) }.listStyle(.insetGrouped)
            #endif
        }
        .confirmationDialog("Удалить напоминание?", isPresented: isRemoving, titleVisibility: .visible,
                            presenting: removing) { item in
            Button("Удалить", role: .destructive) { perform { try store.remove(item.id) } }
        } message: { item in
            Text(item.title)
        }
        .alert("Не удалось изменить напоминание", isPresented: hasProblem) {
            Button("Закрыть", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private var isRemoving: Binding<Bool> {
        Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
    }

    private var hasProblem: Binding<Bool> {
        Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })
    }

    @ViewBuilder private func sections(now: Date) -> some View {
        let pending = store.items.filter { !$0.completed }
            .map { (item: $0, next: $0.nextFire(after: now)) }
            .sorted {
                if $0.item.paused != $1.item.paused { return !$0.item.paused }
                let first = $0.next ?? $0.item.snoozedUntil ?? $0.item.due ?? .distantFuture
                let second = $1.next ?? $1.item.snoozedUntil ?? $1.item.due ?? .distantFuture
                return first == second ? $0.item.modifiedAt > $1.item.modifiedAt : first < second
            }
        let completed = store.items.filter(\.completed).sorted { $0.modifiedAt > $1.modifiedAt }

        if store.notificationsDenied || store.notificationIssue != nil {
            Section {
                if let issue = store.notificationIssue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Уведомления выключены", systemImage: "bell.slash")
                        .foregroundStyle(.secondary)
                }
                if store.notificationsDenied {
                    Button("Открыть настройки", action: store.openNotificationSettings)
                        .accessibilityLabel("Открыть настройки уведомлений")
                }
            }
        }

        Section {
            if pending.isEmpty {
                Label(completed.isEmpty ? "Пока нет напоминаний" : "Нет активных напоминаний", systemImage: "bell")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            ForEach(pending, id: \.item.id) { row($0.item, next: $0.next, now: now) }
        }

        if !completed.isEmpty {
            Section {
                DisclosureGroup("Выполненные · \(completed.count)") {
                    ForEach(completed) { row($0, next: nil, now: now) }
                }
            }
        }

        Section {
            Picker("Добавлять в", selection: $store.defaultDestination) {
                Text("Noikos").tag(ReminderDestination.noikos)
                Text("Apple «Напоминания»").tag(ReminderDestination.apple)
            }
            .pickerStyle(.menu)
            #if os(iOS)
            .labelsHidden()
            #endif
        } header: {
            Text("Напоминания из чата")
        } footer: {
            if store.defaultDestination == .apple {
                Text("Эти записи открываются в приложении «Напоминания».")
            }
        }

        Section {
            if !store.notificationsAllowed && !store.notificationsDenied {
                Button {
                    requesting = true
                    Task {
                        await store.requestNotifications()
                        requesting = false
                    }
                } label: {
                    Label("Разрешить уведомления", systemImage: "bell.badge")
                }
                .disabled(requesting)
            }
            Toggle(isOn: $store.speechEnabled) {
                Label("Озвучивать напоминания", systemImage: "speaker.wave.2")
            }
        } header: {
            Text("Уведомления Noikos")
        } footer: {
            #if os(iOS)
            Text("Готовая реплика может прозвучать и при заблокированном экране.")
            #endif
        }
    }

    private func row(_ item: NoikosReminder, next: Date?, now: Date) -> some View {
        HStack(spacing: 8) {
            Button {
                perform { try store.complete(item.id, completed: !item.completed) }
            } label: {
                Image(systemName: item.completed ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(item.completed ? Color.accentColor : Color.secondary)
                    .frame(width: controlSize, height: controlSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.completed ? "Вернуть напоминание" : "Отметить выполненным")
            .accessibilityHint(item.title)

            Button { edit(item) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text(detail(for: item, next: next, now: now))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Редактировать напоминание")

            Menu {
                Button("Изменить…", systemImage: "pencil") { edit(item) }
                if !item.completed {
                    Button(item.paused ? "Возобновить" : "Поставить на паузу",
                           systemImage: item.paused ? "play" : "pause") {
                        perform { try store.pause(item.id, paused: !item.paused) }
                    }
                    if item.mostRecentFire(through: .now) != nil {
                        Menu("Отложить", systemImage: "clock") {
                            Button("На 10 минут") { snooze(item, minutes: 10) }
                            Button("На 1 час") { snooze(item, minutes: 60) }
                            Button("На сутки") { snooze(item, minutes: 1_440) }
                        }
                    }
                }
                Divider()
                Button("Удалить…", systemImage: "trash", role: .destructive) { removing = item }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(Color.secondary)
                    .frame(width: controlSize, height: controlSize)
                    .contentShape(Rectangle())
            }
            #if os(macOS)
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityLabel("Действия с напоминанием")
            .accessibilityHint(item.title)
        }
        .padding(.vertical, 2)
    }

    private var controlSize: CGFloat {
        #if os(macOS)
        28
        #else
        44
        #endif
    }

    private func snooze(_ item: NoikosReminder, minutes: Int) {
        perform { try store.snooze(item.id, minutes: minutes) }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { problem = error.localizedDescription }
    }

    private func detail(for item: NoikosReminder, next: Date?, now: Date) -> String {
        if item.completed { return "Выполнено" }
        let schedule: String
        if item.paused {
            schedule = "На паузе"
        } else if let next {
            let time = dateText(next, now: now)
            schedule = next == item.snoozedUntil ? "Отложено · \(time)" : time
        } else if let due = item.snoozedUntil ?? item.due {
            schedule = "Просрочено · \(dateText(due, now: now))"
        } else {
            schedule = "Без срока"
        }
        return item.cadence == .none ? schedule : "\(schedule) · \(item.cadence.preferenceTitle)"
    }

    private func dateText(_ date: Date, now: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(Date.FormatStyle().hour().minute().locale(locale))
        if calendar.isDate(date, inSameDayAs: now) { return "Сегодня, \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) { return "Завтра, \(time)" }
        let style = Date.FormatStyle().month(.abbreviated).day().hour().minute().locale(locale)
        return date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? style : style.year())
    }
}

struct ReminderEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ReminderStore
    let draft: ReminderDraft
    @State private var title: String
    @State private var notes: String
    @State private var comment: String
    @State private var hasDue: Bool
    @State private var due: Date
    @State private var cadence: ReminderRepeat
    @State private var problem: String?
    private enum Field { case title, notes, comment }
    @FocusState private var writing: Field?

    init(store: ReminderStore, draft: ReminderDraft) {
        self.store = store
        self.draft = draft
        let item = draft.item
        _title = State(initialValue: item.title)
        _notes = State(initialValue: item.notes)
        _comment = State(initialValue: item.comment ?? "")
        _hasDue = State(initialValue: draft.isNew || item.due != nil)
        let now = Date.now.addingTimeInterval(300)
        _due = State(initialValue: item.due ?? Calendar.current.dateInterval(of: .hour, for: now)?.end
                     ?? now.addingTimeInterval(3_600))
        _cadence = State(initialValue: item.cadence)
    }

    var body: some View {
        Group {
            #if os(macOS)
            VStack(spacing: 0) {
                Text(heading)
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top], 20)
                form.formStyle(.grouped)
                HStack {
                    Spacer()
                    Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                    saveButton.keyboardShortcut(.defaultAction)
                }
                .padding([.horizontal, .bottom], 20)
            }
            .frame(width: 440, height: 410)
            #else
            NavigationStack {
                form
                    .scrollDismissesKeyboard(.interactively)
                    .navigationTitle("Напоминание")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Отмена", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Сохранить", systemImage: "checkmark", action: save)
                                .labelStyle(.iconOnly).disabled(!canSave)
                        }
                    }
            }
            .tint(.indigo)
            #endif
        }
        .alert("Не удалось сохранить напоминание", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        )) {
            Button("Закрыть", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private var heading: String {
        draft.isNew ? "Новое напоминание" : "Редактирование"
    }

    private var form: some View {
        Form {
            Section {
                TextField("Название", text: $title, axis: .vertical)
                    .lineLimit(1...3).focused($writing, equals: .title)
                TextField("Заметка", text: $notes, axis: .vertical)
                    .lineLimit(1...5).focused($writing, equals: .notes)
                if store.speechEnabled || draft.item.comment != nil {
                    TextField("Реплика для озвучки", text: $comment, axis: .vertical)
                        .lineLimit(1...3).focused($writing, equals: .comment)
                }
            } footer: {
                if cleanComment.count > 240 {
                    Text("Сократите реплику до 240 символов.").foregroundStyle(.red)
                }
                if cleanTitle.count > 400 {
                    Text("Название должно быть не длиннее 400 символов.").foregroundStyle(.red)
                }
                if cleanNotes.count > 2_000 {
                    Text("Заметка должна быть не длиннее 2000 символов.").foregroundStyle(.red)
                }
            }
            Section {
                Toggle("Дата и время", isOn: $hasDue.animation())
                    .onChange(of: hasDue) { _, _ in writing = nil }
                if hasDue {
                    DatePicker("Дата", selection: $due, displayedComponents: .date)
                    DatePicker("Время", selection: $due, displayedComponents: .hourAndMinute)
                    Picker("Повтор", selection: $cadence) {
                        ForEach(ReminderRepeat.allCases, id: \.self) { Text($0.preferenceTitle).tag($0) }
                    }
                }
            } footer: {
                if past {
                    Text("Выберите время в будущем.").foregroundStyle(.red)
                }
            }
        }
    }

    private var cleanTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanNotes: String { notes.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var cleanComment: String { comment.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var past: Bool {
        hasDue && cadence == .none && due <= Date() && (draft.item.due != due || draft.item.cadence != cadence)
    }

    private var canSave: Bool {
        !cleanTitle.isEmpty && cleanTitle.count <= 400 && cleanNotes.count <= 2_000 && cleanComment.count <= 240 && !past
    }

    private var saveButton: some View {
        Button("Сохранить", action: save).disabled(!canSave)
    }

    private func save() {
        guard !past else { problem = "Выберите время в будущем."; return }
        var item = draft.item
        item.title = cleanTitle
        item.notes = cleanNotes
        item.comment = cleanComment.isEmpty ? nil : cleanComment
        let newDue = hasDue ? due : nil
        let newCadence = hasDue ? cadence : .none
        if newDue != item.due || newCadence != item.cadence {
            item.snoozedUntil = nil
            item.skippedThrough = nil
            item.timeZoneID = TimeZone.current.identifier
            if newDue != nil { item.completed = false; item.paused = false }
        }
        item.due = newDue
        item.cadence = newCadence
        do {
            if draft.isNew || item != draft.item { try store.save(item, prepared: cleanComment) }
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}

private extension ReminderRepeat {
    var preferenceTitle: String {
        switch self {
        case .none: "Без повтора"
        case .daily: "Каждый день"
        case .weekdays: "По будням"
        case .weekly: "Каждую неделю"
        case .monthly: "Каждый месяц"
        case .yearly: "Каждый год"
        }
    }
}

struct ReminderSignalView: View {
    let title: String
    let time: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "bell")
                .font(.caption.weight(.medium))
                .accessibilityLabel("Сработало напоминание")
            Text(time, style: .time)
                .font(.caption.monospacedDigit())
                .fixedSize()
            Text(verbatim: title)
                .font(.footnote.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("reminder.signal")
    }
}

struct ChatReminderReceipts: View {
    let receipts: [ReminderReceipt]
    @ObservedObject var store: ReminderStore
    var prepareToEdit: () -> Void = {}
    @State private var draft: ReminderDraft?

    private var needsNotifications: Bool {
        guard store.notificationsDenied else { return false }
        let now = Date()
        return receipts.contains { receipt in
            guard receipt.operation != .undone, receipt.target == .noikos, let id = UUID(uuidString: receipt.id) else { return false }
            return store.items.first { $0.id == id }?.nextFire(after: now) != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(receipts.indices, id: \.self) { index in
                let receipt = receipts[index]
                if receipt.operation != .undone, receipt.target == .noikos, let id = UUID(uuidString: receipt.id),
                   store.items.contains(where: { $0.id == id }) {
                    Button {
                        if let current = store.items.first(where: { $0.id == id }) {
                            prepareToEdit()
                            draft = ReminderDraft(editing: current)
                        }
                    } label: {
                        ReminderReceiptCard(receipt: receipt, opensEditor: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Открыть редактор напоминания")
                } else {
                    ReminderReceiptCard(receipt: receipt)
                }
            }
            if needsNotifications {
                Button(action: store.openNotificationSettings) {
                    Label("Уведомления выключены · Настройки", systemImage: "bell.slash")
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.borderless)
            }
        }
        .sheet(item: $draft) { item in ReminderEditor(store: store, draft: item) }
    }
}

struct ReminderReceiptCard: View {
    let receipt: ReminderReceipt
    var opensEditor = false
    private var status: String { receipt.operation == .undone ? "Отменено" : receipt.when }
    @ScaledMetric(relativeTo: .caption) private var iconSize: CGFloat = 26

    private var accent: Color {
        #if os(macOS)
        .accentForeground
        #else
        .indigo
        #endif
    }

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: receipt.operation == .undone ? "bell.slash" : "bell.badge")
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
                .frame(width: iconSize, height: iconSize)
                .background(accent.opacity(0.10), in: .rect(cornerRadius: 7))
                .accessibilityLabel(receipt.operation == .undone ? "Напоминание отменено" : "Сохранённое напоминание")
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: receipt.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: status + " · " + receipt.destination)
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: status)
                        Text(verbatim: receipt.destination)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if opensEditor {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(minHeight: 44)
        .background(accent.opacity(0.07), in: .rect(cornerRadius: 11))
        .frame(maxWidth: 350, alignment: .leading)
        .contentShape(.rect(cornerRadius: 11))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("reminder.receipt")
    }
}
