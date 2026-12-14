#if os(iOS)
import SwiftUI
import Perception
import TVCore

struct TelegramBatchImportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var rows: [ImportRow] = []
    @State private var importing = false
    @State private var task: Task<Void, Never>?
    @State private var generation: UUID?
    private struct ImportRow: Identifiable {
        let id = UUID()
        let name: String
        let status: String
        let failed: Bool
    }
    var body: some View {
        Form {
            Section {
                TextEditor(text: $text).frame(minHeight: 150).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(importing).accessibilityLabel("批量频道地址")
            } header: { Text("频道地址") } footer: { Text("每行一个 @用户名、用户名或 t.me 链接，也可用逗号或空格分隔。重复频道自动跳过，每批最多 500 项。") }
            if importing { ProgressView("正在导入频道…") }
            if !rows.isEmpty {
                Section("导入结果") {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.name).lineLimit(2)
                            Text(row.status).font(.footnote).foregroundStyle(row.failed ? Color.red : Color.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("批量导入频道").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(importing ? "停止" : "完成") { task?.cancel(); if !importing { dismiss() } } }
            ToolbarItem(placement: .confirmationAction) { Button("导入", action: start).disabled(importing || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
        }
        .onAppear { if generation == nil { generation = TelegramLibrary.shared.migrationGeneration } }
        .onDisappear { task?.cancel() }
    }
    private func start() {
        guard let generation, TelegramLibrary.shared.accepts(generation) else {
            rows = [ImportRow(name: "频道设置已改变", status: "请关闭此页面后重新导入。", failed: true)]; return
        }
        let batch = TelegramChannelSettings.batch(text)
        rows = batch.duplicates.map { ImportRow(name: $0, status: "重复输入，已跳过", failed: false) }
            + batch.invalid.map { ImportRow(name: $0, status: "无法识别的频道地址", failed: true) }
        let existing = Set(TelegramLibrary.shared.records.map { $0.username.lowercased() })
        let channels = batch.channels.filter { channel in
            guard existing.contains(channel.lowercased()) else { return true }
            rows.append(ImportRow(name: "@" + channel, status: "已订阅，已跳过", failed: false)); return false
        }
        guard !channels.isEmpty else { return }
        dismissAppKeyboard()
        importing = true
        task = Task {
            defer { importing = false }
            await withTaskGroup(of: (String, String?, String?).self) { group in
                var iterator = channels.makeIterator()
                func enqueue(_ channel: String) {
                    group.addTask {
                        do { return (channel, try await TelegramSource.preview(channel: channel).title, nil) }
                        catch { return (channel, nil, error.localizedDescription) }
                    }
                }
                for _ in 0..<min(3, channels.count) { if let channel = iterator.next() { enqueue(channel) } }
                for await (channel, title, error) in group {
                    guard !Task.isCancelled, TelegramLibrary.shared.accepts(generation) else { group.cancelAll(); continue }
                    if let title {
                        do {
                            try TelegramLibrary.shared.save(username: channel, actualTitle: title, customName: "", generation: generation)
                            rows.append(ImportRow(name: title + " · @" + channel, status: "导入成功", failed: false))
                        } catch { rows.append(ImportRow(name: "@" + channel, status: error.localizedDescription, failed: true)) }
                    } else { rows.append(ImportRow(name: "@" + channel, status: error ?? "读取失败", failed: true)) }
                    if let next = iterator.next() { enqueue(next) }
                }
            }
        }
    }
}
#endif
