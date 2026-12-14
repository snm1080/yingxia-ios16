#if os(iOS)
import SwiftUI
import Perception
import TVCore

struct TelegramSettingsView: View {
    private let library = TelegramLibrary.shared
    @State private var adding = false
    @State private var batchAdding = false
    @State private var account = false
    @State private var editing: TelegramChannelRecord?
    @State private var removing: TelegramChannelRecord?
    @State private var error: String?
    @State private var reorder = LocalSettingsReorderSession()

    var body: some View {
        WithPerceptionTracking {
            SettingsPage(title: "TG视频", symbol: "paperplane.fill") {
                SettingsGroup {
                    Button { adding = true } label: { Label("订阅频道", systemImage: "plus.circle").frame(minHeight: 44) }
                        .disabled(library.loadError != nil || library.migrating).accessibilityIdentifier("telegram.add")
                    Button { batchAdding = true } label: { Label("批量导入频道", systemImage: "text.badge.plus").frame(minHeight: 44) }
                        .disabled(library.loadError != nil || library.migrating)
                    Button { account = true } label: { Label("Telegram 账号与私密频道", systemImage: "person.crop.circle").frame(minHeight: 44) }
                        .disabled(library.migrating)
                    Text("公开频道可直接浏览；登录账号后可导入账号已加入的私密频道。频道内容需要能够访问 Telegram 的网络。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let message = library.loadError ?? error { Text(message).font(.footnote).foregroundStyle(.red) }
                }
                SettingsGroup(title: "频道") {
                    if library.records.isEmpty { Text("尚未订阅频道").foregroundStyle(.secondary) }
                    LocalSettingsReorderList(validIDs: library.records.map(\.id), enabled: true, session: $reorder, move: move) {
                        ForEach(library.records) { record in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(record.title).font(.headline).lineLimit(2)
                                    Text(record.subtitle).font(.footnote).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Menu {
                                    Button("编辑名称") { editing = record }
                                    Button("上移") { shift(record.id, by: -1) }.disabled(library.records.first?.id == record.id)
                                    Button("下移") { shift(record.id, by: 1) }.disabled(library.records.last?.id == record.id)
                                    Button("取消订阅", role: .destructive) { removing = record }
                                } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                                .accessibilityLabel(record.title + "的操作")
                                LocalSettingsReorderHandle(title: record.title, id: record.id, enabled: true, session: $reorder)
                            }.localSettingsReorderRow(id: record.id)
                        }
                    }
                }
            }
            .sheet(isPresented: $account) { NavigationStack { TelegramAccountView() } }
            .sheet(isPresented: $batchAdding) { NavigationStack { TelegramBatchImportView() } }
            .sheet(isPresented: $adding) { NavigationStack { TelegramChannelEditor(record: nil) } }
            .sheet(item: $editing) { record in NavigationStack { TelegramChannelEditor(record: record) } }
            .confirmationDialog("取消订阅频道？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { record in
                Button("取消订阅", role: .destructive) { apply { try library.remove(record.id) } }
                Button("保留", role: .cancel) {}
            } message: { record in Text(record.title) }
            .onDisappear { reorder.cancel() }
        }
    }
    private func apply(_ body: () throws -> Void) { do { try body(); error = nil } catch { self.error = error.localizedDescription } }
    private func move(_ id: String, _ target: String) { apply { try library.move(id, onto: target) } }
    private func shift(_ id: String, by offset: Int) {
        guard let index = library.records.firstIndex(where: { $0.id == id }), library.records.indices.contains(index + offset) else { return }
        move(id, library.records[index + offset].id)
    }
}

private struct TelegramChannelEditor: View {
    @Environment(\.dismiss) private var dismiss
    let record: TelegramChannelRecord?
    @State private var address = ""
    @State private var name = ""
    @State private var error: String?
    @State private var saving = false
    @State private var task: Task<Void, Never>?
    @State private var editingGeneration: UUID?
    var body: some View {
        Form {
            if let record {
                Section("频道") { Text(record.actualTitle); Text(record.subtitle).foregroundStyle(.secondary) }
            } else {
                Section("频道地址") {
                    TextField("https://t.me/频道 或 @用户名", text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .accessibilityIdentifier("telegram.address")
                }
            }
            Section {
                TextField("自定义名称（可留空）", text: $name).submitLabel(.done).onSubmit(save).accessibilityIdentifier("telegram.name")
            } footer: { Text("留空时显示频道的实际名称。") }
            if let error { Text(error).foregroundStyle(.red).font(.footnote) }
            if saving { ProgressView("正在读取频道") }
        }
        .navigationTitle(record == nil ? "订阅频道" : "编辑名称").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("保存", action: save).disabled(saving || (record == nil && address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)) }
        }
        .onAppear {
            if editingGeneration == nil {
                editingGeneration = TelegramLibrary.shared.migrationGeneration
                if let record { name = record.customName }
            }
        }
        .onDisappear { task?.cancel() }
    }
    private func save() {
        guard !saving else { return }
        guard let generation = editingGeneration, TelegramLibrary.shared.accepts(generation) else {
            error = "频道设置已恢复，请关闭此页面后重新编辑。"; return
        }
        if let record {
            do { try TelegramLibrary.shared.rename(record, name: name, generation: generation); dismiss() }
            catch { self.error = error.localizedDescription }
            return
        }
        guard let channel = TelegramPublicPreview.channel(address: address) else {
            error = "请输入频道地址或 @用户名。私密频道请从 Telegram 账号页面导入。"; return
        }
        dismissAppKeyboard()
        saving = true; error = nil
        task = Task {
            defer { saving = false }
            do {
                let page = try await TelegramSource.preview(channel: channel)
                try Task.checkCancellation()
                try TelegramLibrary.shared.save(username: channel, actualTitle: page.title, customName: name, generation: generation)
                dismiss()
            } catch is CancellationError {
                if !Task.isCancelled { self.error = "频道设置已恢复，请关闭此页面后重新订阅。" }
            } catch { self.error = error.localizedDescription }
        }
    }
}
#endif
