import SwiftUI

struct ArchiveBrowser: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: KiwixStore
    var fetch: (String, String, Int) async throws -> KiwixPage = KiwixCatalog.page
    @State private var language = "rus"
    @State private var search = ""
    @State private var submitted = ""
    @State private var offsets = [0]
    @State private var request = UUID()
    @State private var page: KiwixPage?
    @State private var problem: String?
    @State private var selected: KiwixBook?

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Text("Каталог Kiwix").font(.title2.bold())
                if let page, page.total > 0 {
                    Text(page.total.formatted()).foregroundStyle(.secondary).monospacedDigit()
                        .accessibilityLabel("Всего архивов \(page.total)")
                }
                Spacer()
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            filters
            results.frame(maxWidth: .infinity, maxHeight: .infinity)
            if offsets.count > 1 || hasMore { navigation }
        }
        .padding(22)
        .frame(width: 620, height: 490, alignment: .top)
        .desktopPalette()
        .task(id: request) { await load() }
        .alert("Скачать архив?", isPresented: .init(get: { selected != nil }, set: { if !$0 { selected = nil } }),
               presenting: selected) { book in
            Button("Отмена", role: .cancel) {}
            Button("Скачать") {
                guard !store.busy else { return }
                store.download(book)
                dismiss()
            }
        } message: { book in
            let replaces = store.archives.contains { $0.book?.series == book.series }
            Text([book.label, details(book), replaces
                  ? "Noikos заменит предыдущий выпуск после проверки нового. На время загрузки нужно место для обоих."
                  : ""].filter { !$0.isEmpty }.joined(separator: "\n"))
        }
    }

    private var filters: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Название или тема", text: $search)
                    .textFieldStyle(.plain)
                    .onSubmit(submit)
                if !search.isEmpty || !submitted.isEmpty {
                    RoundButton("xmark.circle.fill", "Очистить поиск", diameter: 20, action: clearSearch)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
            Picker("Язык", selection: $language) {
                Text("Русский").tag("rus")
                Text("Английский").tag("eng")
                Text("Все языки").tag("")
            }.labelsHidden().frame(width: 135).onChange(of: language) { _, _ in submit() }
            Button("Найти", action: submit).buttonStyle(.borderedProminent).tint(.actionFill)
        }
    }

    @ViewBuilder private var results: some View {
        if let problem {
            ContentUnavailableView {
                Label("Не удалось открыть каталог", systemImage: "exclamationmark.triangle")
            } description: {
                Text(problem)
            } actions: {
                Button("Повторить", action: reload)
            }
        } else if let page {
            if page.books.isEmpty {
                ContentUnavailableView {
                    Label("Архивы не найдены", systemImage: "books.vertical")
                } description: {
                    Text(submitted.isEmpty ? "Выберите другой язык." : "Попробуйте другое название или смените язык.")
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(page.books) { book in
                            if book.id != page.books.first?.id { Divider() }
                            row(book)
                        }
                    }.padding(.horizontal, 5)
                }.id(request)
            }
        } else {
            ProgressView("Загружаю каталог…").controlSize(.small)
        }
    }

    private func row(_ book: KiwixBook) -> some View {
        let local = store.archives.first { $0.book?.id == book.id }
            ?? store.archives.first { $0.book?.series == book.series }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(book.label).fontWeight(.medium).lineLimit(2)
                if book.caption == book.title, !book.summary.isEmpty, book.summary != book.title {
                    Text(book.summary).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                }
                Text(details(book)).font(.caption).foregroundStyle(Color.userCaption)
            }
            Spacer(minLength: 0)
            if local?.book?.id == book.id {
                Label("На Mac", systemImage: "checkmark.circle.fill").foregroundStyle(Color.accentForeground)
            } else {
                Button(local == nil ? "Скачать" : "Обновить") { selected = book }
                    .buttonStyle(.bordered).disabled(store.busy)
                    .accessibilityHint(book.label + ", " + ModelFile.format(book.size))
            }
        }.padding(.vertical, 10)
    }

    private func details(_ book: KiwixBook) -> String {
        [ModelFile.format(book.size), book.issue, language.isEmpty ? book.language.uppercased() : "",
         book.indexed ? "" : "Поиск по заголовкам"].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var start: Int { offsets.last ?? 0 }
    private var hasMore: Bool {
        guard let page else { return false }
        return page.next > start && page.next < page.total
    }

    private var navigation: some View {
        HStack {
            Button("Назад") {
                guard offsets.count > 1 else { return }
                offsets.removeLast()
                reload()
            }.disabled(offsets.count < 2)
            Spacer()
            if let page, page.next > start {
                Text("\(start + 1)–\(page.next) из \(page.total)").foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            Button("Дальше") {
                guard let page, hasMore else { return }
                offsets.append(page.next)
                reload()
            }.disabled(!hasMore)
        }
    }

    private func clearSearch() {
        search = ""
        submit()
    }

    private func submit() {
        submitted = search.trimmingCharacters(in: .whitespacesAndNewlines)
        offsets = [0]
        reload()
    }

    private func reload() {
        page = nil
        problem = nil
        request = UUID()
    }

    private func load() async {
        let id = request
        do {
            var result = try await fetch(language, submitted, start)
            guard !Task.isCancelled, id == request else { return }
            if submitted.isEmpty { result.books.sort { $0.priority < $1.priority } }
            page = result
        } catch {
            guard !Task.isCancelled, id == request else { return }
            problem = error.localizedDescription
        }
    }
}
