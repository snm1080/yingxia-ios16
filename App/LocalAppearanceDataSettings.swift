#if os(iOS)
import SwiftUI
import TVCore
import Perception
import UniformTypeIdentifiers
import UIKit

extension LocalAppearance {
    var colorScheme: ColorScheme? { switch self { case .system: nil; case .light: .light; case .dark: .dark } }
}

struct LocalAppearanceSettingsView: View {
    var body: some View {
        SettingsPage(title: "主题", symbol: "circle.lefthalf.filled") {
            LocalAppearanceSettingsSection()
        }
    }
}

struct LocalAppearanceSettingsSection: View {
    @AppStorage(LocalAppearance.key) private var appearance = LocalAppearance.system
    var body: some View {
        SettingsGroup(title: "主题", footer: "立即应用并自动保存；跟随系统会使用设备当前的亮暗外观。") {
            Picker("主题", selection: $appearance) { ForEach(LocalAppearance.allCases) { Text($0.title).tag($0) } }
                .pickerStyle(.segmented).accessibilityIdentifier("settings.appearance")
        }
    }
}

private struct LocalBackupExport: Identifiable {
    let id = UUID()
    let url: URL
}

/// Files receives a file URL, keeping multi-gigabyte archives out of SwiftUI FileDocument/Data.
private struct LocalBackupExporter: UIViewControllerRepresentable {
    let url: URL
    let completion: (Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: (Bool) -> Void
        init(completion: @escaping (Bool) -> Void) { self.completion = completion }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { completion(!urls.isEmpty) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion(false) }
    }
}

struct LocalBackupSettingsView: View {
    @Environment(Store.self) private var store
    @State private var importing = false
    @State private var exportItem: LocalBackupExport?
    @State private var exportedDirectory: URL?
    @State private var exportCategories = LocalBackupCategory.defaultSelection
    @State private var exportExpanded = false
    @State private var package: LocalBackupPackage?
    @State private var legacy: LocalBackupPayload?
    @State private var createdAt: Date?
    @State private var selected: Set<LocalBackupCategory> = []
    @State private var replacing = false
    @State private var busy = false
    @State private var undo = LocalBackupMigration.undoAvailable || LocalBackupCoordinator.undoAvailable
    @State private var status = ""
    @State private var operation: Task<Void, Never>?
    @State private var mounted = false
    @State private var previewRevision: UUID?
    private var previewCategories: [LocalBackupCategory] {
        if let package { return LocalBackupCategory.allCases.filter { package.manifest.categories.contains($0) } }
        return legacy?.restoreCategories ?? []
    }
    var body: some View {
        ScrollViewReader { scroll in
            SettingsPage(title: "备份迁移", symbol: "archivebox") {
                SettingsGroup(title: "备份内容", footer: "所选内容保存为 ZIP。远程来源保存链接，本地导入的文件随备份保存；视频缓存只保存设置。AI 离线语音包可单独勾选。备份可能包含服务密钥和登录配置，请妥善保存。") {
                    DisclosureGroup(isExpanded: $exportExpanded) {
                        HStack {
                            Button("全选") { exportCategories = Set(LocalBackupCategory.allCases) }
                            Spacer()
                            Button("默认选择") { exportCategories = LocalBackupCategory.defaultSelection }
                        }.disabled(busy)
                        ForEach(LocalBackupCategory.allCases) { category in
                            Toggle(category.title, isOn: Binding(get: { exportCategories.contains(category) }, set: {
                                if $0 { exportCategories.insert(category) } else { exportCategories.remove(category) }
                            })).settingsSwitch().disabled(busy)
                        }
                    } label: {
                        HStack {
                            Text("选择备份内容")
                            Spacer()
                            Text("已选 \(exportCategories.count) 项").foregroundStyle(.secondary)
                        }
                    }.disabled(busy).accessibilityIdentifier("settings.backup.contents")
                }
                .id("settings.backup.top")
                SettingsGroup(title: "备份与迁移", footer: "不限制备份文件总大小，导出与导入需要足够的可用空间。导出和恢复期间会暂停播放与来源更新。也可导入旧版映匣 iOS JSON 备份。") {
                    Button("导出备份") {
                        run {
                            let url = try await LocalBackupMigration.export(store, categories: exportCategories)
                            guard !Task.isCancelled else {
                                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                                throw CancellationError()
                            }
                            exportedDirectory = url.deletingLastPathComponent()
                            exportItem = LocalBackupExport(url: url)
                        }
                    }.disabled(busy || exportCategories.isEmpty || store.restoringBackup).accessibilityIdentifier("settings.backup.export")
                    Button { importing = true } label: {
                        Text("导入备份").frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(systemAccent)
                    .disabled(importing || busy || store.restoringBackup).accessibilityIdentifier("settings.backup.import")
                    Button("撤回上次恢复") {
                        run {
                            if LocalBackupMigration.undoAvailable,
                               !LocalBackupCoordinator.undoAvailable || (LocalBackupMigration.undoDate ?? .distantPast) >= (LocalBackupCoordinator.undoDate ?? .distantPast) {
                                try await LocalBackupMigration.undo(store)
                            }
                            else { try await LocalBackupCoordinator.undo(store) }
                            status = "已撤回上次恢复"
                            undo = LocalBackupMigration.undoAvailable || LocalBackupCoordinator.undoAvailable
                        }
                    }.disabled(busy || !undo || store.restoringBackup)
                    if store.restoringBackup {
                        Button("重试上次未完成的恢复") {
                            run {
                                if await LocalBackupCoordinator.recover(store) {
                                    status = "已恢复上次操作前的数据"
                                    await store.restoreSubscription(); store.cloudSync?.start()
                                } else { status = store.error ?? "恢复未完成，日志已保留" }
                            }
                        }.disabled(busy)
                    }
                    if busy { ProgressView("正在处理备份…") }
                    if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                }
                if !previewCategories.isEmpty {
                    SettingsGroup(title: "恢复预览", footer: "只恢复勾选内容。恢复前会保存这些分类的数据和文件，可撤回本次恢复。远程来源在恢复后或首次使用时重新载入。") {
                        if let createdAt { Text(createdAt.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
                        ForEach(previewCategories) { category in
                            Toggle(category.title, isOn: Binding(get: { selected.contains(category) }, set: {
                                if $0 { selected.insert(category) } else { selected.remove(category) }
                            })).settingsSwitch().disabled(busy)
                        }
                        if let package {
                            let bytes = package.manifest.files.reduce(UInt64(0)) { $0 + $1.bytes }
                            Text("\(package.manifest.files.count) 个本地文件 · " + ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Picker("恢复模式", selection: $replacing) {
                            Text("合并，保留现有配置和较新记录").tag(false)
                            Text("替换所选分类").tag(true)
                        }.disabled(busy)
                        Button("确认导入") {
                            run {
                                if let package {
                                    try await LocalBackupMigration.restore(package, categories: selected, replacing: replacing, store: store)
                                } else if let legacy {
                                    try await LocalBackupCoordinator.restore(legacy, categories: selected, replacing: replacing, store: store)
                                }
                                clearPreview(); undo = true; status = "恢复完成，可撤回到恢复前的数据。"
                            }
                        }.settingsButton(prominent: true).disabled(busy || selected.isEmpty)
                            .accessibilityIdentifier("settings.backup.confirm")
                        Button("取消") { clearPreview() }.disabled(busy)
                            .id("settings.backup.confirmation")
                    }
                }
            }
            .localDocumentImporter(isPresented: $importing, kind: .backupFile) { result in
                switch result {
                case .failure(let error): status = error.localizedDescription
                case .success(let selection):
                    guard mounted else { selection.release(); return }
                    run {
                        defer { selection.release() }
                        clearPreview()
                        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("backup-import-" + UUID().uuidString)
                        defer { try? FileManager.default.removeItem(at: directory) }
                        let file = try await selection.copyFile(to: directory)
                        let zip = try await Task.detached(priority: .userInitiated) {
                            let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
                            return try handle.read(upToCount: 4) == Data([0x50, 0x4b, 0x03, 0x04])
                        }.value
                        if zip {
                            let value = try await LocalBackupMigration.inspect(file)
                            guard !Task.isCancelled else {
                                try? FileManager.default.removeItem(at: value.directory)
                                throw CancellationError()
                            }
                            package = value; createdAt = value.manifest.createdAt
                            selected = value.manifest.categories
                        } else {
                            let data = try await selection.readData(maxBytes: LocalBackupArchive.maximumBytes)
                            let (archive, payload) = try LocalBackupCoordinator.inspect(data)
                            try Task.checkCancellation()
                            legacy = payload; createdAt = archive.createdAt; selected = Set(payload.restoreCategories)
                        }
                        status = ""
                        previewRevision = UUID()
                    }
                }
            } cancelled: { status = "已取消文件选择" }
            .sheet(item: $exportItem, onDismiss: {
                if let directory = exportedDirectory { try? FileManager.default.removeItem(at: directory) }
                exportedDirectory = nil
            }) { item in
                LocalBackupExporter(url: item.url) { saved in
                    status = saved ? "备份已导出" : "已取消导出"
                    exportItem = nil
                }
            }
            .onAppear { mounted = true }
            .onChange(of: previewRevision) { revision in
                guard revision != nil, !previewCategories.isEmpty else {
                    scroll.scrollTo("settings.backup.top", anchor: .top)
                    return
                }
                withAnimation(.easeInOut(duration: 0.25)) {
                    scroll.scrollTo("settings.backup.confirmation", anchor: .bottom)
                }
            }
            .onDisappear {
                // System document panels retain their presenting settings page.
                // Navigation away cancels its owned work; rollback remains the
                // coordinator's responsibility before it releases the file lease.
                guard exportItem == nil, !importing else { return }
                mounted = false
                operation?.cancel()
                if !busy { clearPreview() }
            }
        }
    }
    private func clearPreview() {
        if let package { try? FileManager.default.removeItem(at: package.directory) }
        package = nil; legacy = nil; selected = []; createdAt = nil
        previewRevision = nil
    }
    private func run(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true; status = ""
        operation = Task {
            defer {
                busy = false; operation = nil
                if !mounted { clearPreview() }
            }
            do { try await action() }
            catch is CancellationError { if mounted { status = "已取消操作" } }
            catch { if mounted { status = error.localizedDescription } }
        }
    }
}
#endif
