import SwiftUI

/// The preview comes from the same validated plan that will be applied.
struct ReviewFiles: View {
    let approval: ToolApproval
    @State private var selected: FolderChanges.File?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(approval.detail, systemImage: "folder").font(.subheadline)
                .foregroundStyle(.secondary).textSelection(.enabled)
            ForEach(approval.files) { file in
                Button {
                    selected = file
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: file.before == nil ? "doc.badge.plus" : "square.and.pencil")
                            .foregroundStyle(.tint)
                        Text(verbatim: file.path).font(.body.weight(.medium))
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .frame(minHeight: ChatFolderBadge.size)
                    .background(.secondary.opacity(0.09), in: .rect(cornerRadius: 11))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Посмотреть изменения, " + file.path)
                .accessibilityIdentifier("previewFile." + file.path)
            }
        }
        .sheet(item: $selected) { file in FileReview(file: file) }
    }
}

private struct FileReview: View {
    let file: FolderChanges.File
    @Environment(\.dismiss) private var dismiss
    @State private var changesOnly = true

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: file.path).font(.headline).textSelection(.enabled)
                if file.before != nil {
                    Picker("Предпросмотр", selection: $changesOnly) {
                        Text("Изменения").tag(true)
                        Text("Итоговый файл").tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if changesOnly, let removed = file.removed, let inserted = file.inserted {
                            block("Было", text: removed, color: .red)
                            block("Станет", text: inserted, color: .green)
                        } else {
                            source(file.after)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(changesOnly)
            }
            .padding()
            .navigationTitle(file.before == nil ? "Новый файл" : "Правка файла")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 430, idealWidth: 580, minHeight: 320, idealHeight: 460)
        #endif
    }

    private func block(_ label: String, text: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.subheadline.weight(.semibold))
            source(text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(color.opacity(0.09), in: .rect(cornerRadius: 12))
    }

    @ViewBuilder private func source(_ text: String) -> some View {
        if text.isEmpty {
            Text("Пусто").foregroundStyle(.secondary)
        } else {
            Text(verbatim: text).font(.system(.callout, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

#if os(iOS)
struct ActionReview: View {
    let approval: ToolApproval
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(approval.title).font(.title2.bold())
            ScrollView {
                if approval.files.isEmpty {
                    Text(verbatim: approval.detail).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ReviewFiles(approval: approval)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack { decline.fixedSize(); Spacer(); accept.fixedSize() }
                VStack { accept; decline }.frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(22).padding(.top, 6)
    }

    private var decline: some View {
        Button("Отмена", role: .cancel) { answer(false) }.buttonStyle(.bordered)
    }

    private var accept: some View {
        Button(approval.actionTitle) { answer(true) }
            .buttonStyle(.borderedProminent).accessibilityIdentifier("AllowOnce")
    }
}
#endif
