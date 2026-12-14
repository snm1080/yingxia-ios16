#if os(iOS)
import SwiftUI
import Perception
import PhotosUI
import CryptoKit
import TVCore

/// Always reachable before the first book source is added.
struct LocalReadingSettingsView: View {
    @State private var store = NovelStore.shared
    @State private var address = ""
    @State private var importing = false
    @State private var showsFile = false
    @State private var message: String?
    @State private var operation: Task<Void, Never>?
    @State private var operationID: UUID?
    @State private var photo: PhotosPickerItem?

    var body: some View {
        WithPerceptionTracking {
            SettingsPage(title: "阅读", symbol: "text.book.closed.fill") {
                SettingsGroup(title: "添加阅读源", footer: "支持阅读（Legado）书源 JSON、书源订阅地址及 legado / yuedu 导入链接。添加有效书源后，底栏会显示“阅读”。") {
                    TextField("阅读源地址", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.go).onSubmit(importAddress).disabled(importing)
                        .accessibilityIdentifier("reading.source.address")
                    HStack {
                        Button { showsFile = true } label: {
                            Text("导入 JSON 文件").frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(systemAccent)
                        .disabled(importing || showsFile).accessibilityIdentifier("reading.source.file")
                        Spacer()
                        if importing { ProgressView(); Button("取消") { cancel() } }
                        else { Button("添加", action: importAddress).disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                    }.buttonStyle(.borderless).frame(minHeight: 44)
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }
                SettingsGroup(title: "阅读源", footer: "删除最后一份书源后，底栏隐藏“阅读”；书架、书签与阅读进度会保留。") {
                    SettingsLinkRow(symbol: "list.bullet.rectangle", title: "书源管理") { NovelSourcesView() }
                    if store.lists.isEmpty { Text("尚未添加阅读源").foregroundStyle(.secondary) }
                    ForEach(store.lists) { list in
                        WithPerceptionTracking {
                            HStack {
                                RouteLink { NovelListView(url: list.address) } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(NovelSources.title(of: list)).font(.body.weight(.medium))
                                        Text("\(list.count) 个书源").font(.caption).foregroundStyle(.secondary)
                                    }.frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                                }
                                Button(role: .destructive) { store.removeList(list.address) } label: {
                                    Image(systemName: "trash").frame(width: 44, height: 44).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityLabel("删除 " + NovelSources.title(of: list))
                            }
                        }
                    }
                }
                SettingsGroup(title: "阅读方式") {
                    Picker("翻页方式", selection: $store.pageTurn) {
                        ForEach(NovelPageTurn.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("仿真翻页", isOn: $store.curl)
                    Picker("字体", selection: $store.font) {
                        ForEach(NovelFontChoice.allCases) { Text($0.title).tag($0) }
                    }
                    Stepper("字号：\(Int(store.fontSize))", value: $store.fontSize, in: NovelStore.fontRange, step: 1)
                    adjust("行高", value: $store.lineHeight, range: NovelStore.lineHeightRange, step: 0.05)
                    adjust("段间距", value: $store.paragraphSpacing, range: NovelStore.paragraphSpacingRange, step: 0.1)
                    Stepper("左右边距：\(Int(store.margin))", value: $store.margin, in: NovelStore.marginRange, step: 2)
                    Stepper("上下边距：\(Int(store.verticalMargin))", value: $store.verticalMargin, in: NovelStore.verticalMarginRange, step: 2)
                    Picker("简繁转换", selection: $store.script) {
                        Text("原文").tag(NovelScript.original)
                        Text("简体").tag(NovelScript.simplified)
                        Text("繁体").tag(NovelScript.traditional)
                    }
                }
                SettingsGroup(title: "阅读外观") {
                    Picker("外观", selection: $store.appearance) {
                        ForEach(NovelAppearance.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("主题", selection: $store.theme) {
                        ForEach(NovelTheme.allCases) { Text($0.title).tag($0) }
                    }
                    PhotosPicker(selection: $photo, matching: .images) { Label("选择阅读背景", systemImage: "photo") }
                    adjust("背景透明度", value: $store.backgroundOpacity, range: NovelStore.backgroundOpacityRange, step: 0.05)
                    Button("移除阅读背景", role: .destructive) { photo = nil; store.removeBackground() }
                }
            }
            .onAppear { store.reloadSources() }
            .onDisappear { cancel(); photo = nil }
            .localDocumentImporter(isPresented: $showsFile, kind: .subscriptionFile) { result in
                switch result {
                case .success(let selection): importFile(selection)
                case .failure(let error): message = error.localizedDescription
                }
            } cancelled: { message = "已取消文件选择" }
            .task(id: photo) {
                guard !Task.isCancelled, let item = photo else { return }
                let generation = store.migrationGeneration
                guard let data = try? await item.loadTransferable(type: Data.self),
                      !Task.isCancelled, store.accepts(generation) else { return }
                let used = await store.setBackground(data)
                guard !Task.isCancelled, store.accepts(generation) else { return }
                message = used ? "已更新阅读背景。" : "无法读取这张图片。"
                photo = nil
            }
        }
    }

    private func adjust(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        HStack {
            Text(title)
            Slider(value: value, in: range, step: step).frame(maxWidth: 180)
            Text(String(format: "%.2f", value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func importAddress() {
        guard !importing else { return }
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entered = URL(string: text), let url = NovelSources.importAddress(entered) ?? URL(string: text),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else {
            message = "请输入有效的 HTTP(S) 书源地址或阅读导入链接。"; return
        }
        dismissAppKeyboard()
        let request = UUID()
        operationID = request; importing = true; message = nil
        operation = Task { @MainActor in
            defer { if operationID == request { importing = false; operation = nil; operationID = nil } }
            do {
                let (data, _) = try await HTTPClient().get(url, headers: ["User-Agent": HTTPClient.subscriptionUserAgent], maximumBytes: NovelSources.maximumListBytes)
                try await add(data, from: url, request: request)
                guard !Task.isCancelled, operationID == request else { return }
                address = ""
            } catch is CancellationError { }
            catch { if !Task.isCancelled, operationID == request { message = error.novelMessage } }
        }
    }

    private func importFile(_ selection: LocalDocumentSelection) {
        guard !importing else { selection.release(); return }
        let request = UUID()
        operationID = request; importing = true; message = nil
        operation = Task { @MainActor in
            defer { selection.release(); if operationID == request { importing = false; operation = nil; operationID = nil } }
            do {
                let data = try await selection.readData(maxBytes: NovelSources.maximumListBytes)
                let url = URL(string: "legado-local://" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())!
                try await add(data, from: url, name: selection.urls.first?.deletingPathExtension().lastPathComponent, request: request)
            } catch is CancellationError { }
            catch { if !Task.isCancelled, operationID == request { message = error.novelMessage } }
        }
    }

    private func add(_ data: Data, from url: URL, name: String? = nil, request: UUID) async throws {
        let parsed = await Task.detached(priority: .userInitiated) { NovelSource.list(from: data) }.value
        try Task.checkCancellation()
        if parsed?.isEmpty == false {
            // Validation and writing the large JSON file stay off the UI thread.
            let writer = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try NovelSources.shared.add(url, data: data, name: name)
            }
            let list = try await withTaskCancellationHandler {
                try await writer.value
            } onCancel: { writer.cancel() }
            try Task.checkCancellation()
            guard operationID == request else { throw CancellationError() }
            store.reloadSources()
            message = "已添加 \(list.count) 个阅读源。"
        } else if let pages = NovelSourceIndex.pages(from: data) {
            let offers = try await NovelSourceIndex.offers(pages: pages, http: HTTPClient())
            try Task.checkCancellation()
            guard operationID == request else { throw CancellationError() }
            store.offer(offers)
            message = "已发现书源列表，请在“书源管理”中选择要添加的列表。"
        } else {
            throw TVError.unsupported("文件没有有效的阅读书源，请选择 Legado 书源 JSON。")
        }
    }

    private func cancel() {
        operation?.cancel()
        if importing { message = "已取消导入。" }
    }
}
#endif
