import SwiftUI

struct QRForm: View {
    private enum ContactField { case phone, email }

    private let photo: Data?
    @StateObject private var editing: QRCardEditingState
    private var mode: QRSeed.Kind {
        get { editing.mode }
        nonmutating set { editing.mode = newValue }
    }
    private var fields: [QRSeed.Kind: String] {
        get { editing.fields }
        nonmutating set { editing.fields = newValue }
    }
    private var phone: String { editing.phone }
    private var email: String { editing.email }
    @State private var showsPhone = false
    @State private var showsEmail = false
    @FocusState private var contactFocus: ContactField?
    @State private var password = ""
    private var open: Bool { editing.open }
    @State private var result = ""
    @State private var problem: String?
    @State private var importing = false
    @State private var reading = false
    @State private var copied: String?
    @Environment(\.colorScheme) private var scheme

    init(seed: QRSeed, photo: Data?, stateKey: ArtifactStateStore.Key? = nil, stateStore: ArtifactStateStore = .shared) {
        self.photo = photo
        _editing = StateObject(wrappedValue: QRCardEditingState(seed: seed, mode: photo == nil ? seed.kind : .scan, key: stateKey, store: stateStore))
    }

    private var code: String {
        let field = fields[mode, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        if field.isEmpty { return "" }
        switch mode {
        case .wifi:
            return open || !password.isEmpty ? QRCodec.wifi(name: field, password: password, open: open) : ""
        case .contact:
            return QRCodec.contact(name: field, phone: phone.trimmingCharacters(in: .whitespacesAndNewlines),
                                   email: email.trimmingCharacters(in: .whitespacesAndNewlines))
        case .url:
            let url = field.contains("://") ? field : "https://" + field
            guard let parts = URLComponents(string: url),
                  ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
                  let host = parts.host, !host.isEmpty else { return "" }
            return url
        case .scan, .text: return field
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            ChoiceBar(title: "Тип", choices: QRSeed.Kind.allCases, selection: $editing.mode, compact: true) { kind in
                switch kind {
                case .url: Text("Ссылка")
                case .text: Text("Текст")
                case .wifi: Text("Wi-Fi")
                case .contact: Text("Контакт")
                case .scan: Text("Сканер")
                }
            }
            if mode == .scan {
                if reading {
                    ProgressView().frame(height: 126)
                } else if result.isEmpty {
                    symbol("qrcode.viewfinder")
                } else {
                    ScrollView {
                        Text(verbatim: result).textSelection(.enabled).font(.body.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }.frame(height: 116).background(.background.opacity(0.7), in: .rect(cornerRadius: 13))
                    Button(copied == result ? "Скопировано" : "Скопировать", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        if NSPasteboard.general.setString(result, forType: .string) { copied = result }
                    }.buttonStyle(.borderless)
                }
                if let problem { Text(problem).foregroundStyle(.secondary) }
                Button("Открыть изображение…", systemImage: "photo") { importing = true }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(reading)
            } else {
                let field = Binding(get: { fields[mode, default: ""] }, set: { fields[mode] = $0 })
                switch mode {
                case .url: TextField("Адрес сайта", text: field)
                case .text: TextField("Текст", text: field, axis: .vertical).lineLimit(1...4)
                case .wifi:
                    TextField("Сеть Wi-Fi", text: field)
                    HStack {
                        if !open { SecureField("Пароль", text: $password) }
                        Toggle("Без пароля", isOn: $editing.open)
                    }
                    Text("Пароль остаётся в карточке.").font(.caption).foregroundStyle(.secondary)
                case .contact:
                    TextField("Имя", text: field)
                    contactFields
                case .scan: EmptyView()
                }
                if let image = QRCodec.image(code) {
                    Image(nsImage: image).resizable().interpolation(.none).scaledToFit()
                        .frame(width: 174, height: 174).padding(5)
                        .background(.white, in: .rect(cornerRadius: 16))
                        .shadow(color: .indigo.opacity(0.12), radius: 8, y: 4)
                        .accessibilityLabel("Готовый QR-код")
                    Button(copied == code ? "Скопировано" : "Скопировать QR-код", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        if NSPasteboard.general.writeObjects([image]) { copied = code }
                    }.controlSize(.large).buttonStyle(.borderedProminent)
                } else if !code.isEmpty {
                    Text("Слишком много данных для QR-кода.").foregroundStyle(.secondary)
                } else {
                    symbol("qrcode")
                    if mode == .url, !(fields[.url] ?? "").isEmpty {
                        Text("Проверьте адрес сайта.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(18).frame(maxWidth: .infinity)
        .background(LinearGradient(colors: [.indigo.opacity(scheme == .dark ? 0.30 : 0.12), .teal.opacity(0.12)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(.rect(cornerRadius: 18))
        .onChange(of: mode) { _, _ in
            showsPhone = false
            showsEmail = false
        }
        .onChange(of: code) { _, _ in copied = nil }
        .onChange(of: photo, initial: true) { _, value in if let value { read { value } } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            read {
                let url = try result.get()
                let file = try Attachment.read(url)
                guard let photo = file.jpeg else { throw NoikosError("Выберите изображение.") }
                return photo
            }
        }
    }

    @ViewBuilder private var contactFields: some View {
        let phoneVisible = showsPhone || !phone.isEmpty
        let emailVisible = showsEmail || !email.isEmpty
        if phoneVisible {
            TextField("Телефон", text: $editing.phone)
                .focused($contactFocus, equals: .phone)
        }
        if emailVisible {
            TextField("Почта", text: $editing.email)
                .autocorrectionDisabled()
                .focused($contactFocus, equals: .email)
        }
        if !phoneVisible || !emailVisible {
            HStack(spacing: 14) {
                if !phoneVisible {
                    Button {
                        showsPhone = true
                        contactFocus = .phone
                    } label: {
                        Label("Телефон", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Добавить телефон")
                }
                if !emailVisible {
                    Button {
                        showsEmail = true
                        contactFocus = .email
                    } label: {
                        Label("Почта", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Добавить почту")
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 66, weight: .light))
            .foregroundStyle(LinearGradient(colors: [.indigo, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 124, height: 124)
            .background(.background.opacity(0.6), in: .rect(cornerRadius: 24))
            .padding(.vertical, 12).accessibilityHidden(true)
    }

    private func read(_ load: @escaping @Sendable () throws -> Data) {
        guard !reading else { return }
        reading = true
        result = ""
        copied = nil
        problem = nil
        Task {
            defer { reading = false }
            do {
                result = try await Task.detached {
                    try QRCodec.read(load()).joined(separator: "\n")
                }.value
            } catch { problem = error.localizedDescription }
        }
    }
}
