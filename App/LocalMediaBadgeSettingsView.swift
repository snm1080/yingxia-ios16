#if os(iOS)
import SwiftUI

struct LocalMediaBadgeSettingsView: View {
    @AppStorage(LocalMediaBadgeStore.enabledKey) private var enabled = true
    @State private var store = LocalMediaBadgeStore()
    @State private var address = ""
    @State private var busy = false
    @State private var message = ""
    @State private var preview: LocalMediaBadgeSource?
    @State private var hydrationErrors: [String: String] = [:]
    @State private var hydrating = false
    @State private var hydrationRevision = 0
    @State private var importTask: Task<Void, Never>?
    @State private var importID = UUID()
    var body: some View {
        SettingsPage(title: "媒体徽章", symbol: "seal.fill") {
            SettingsGroup { Toggle("开启媒体徽章", isOn: $enabled) }
            SettingsGroup(title: "添加徽章方案") {
                TextField("HTTP / HTTPS 徽章地址", text: $address).keyboardType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.go).onSubmit(add)
                Button(busy ? "正在导入…" : "添加地址", action: add).disabled(busy || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            SettingsGroup(title: "徽章方案", footer: "每次应用一个方案；删除当前方案后恢复内置徽章。") {
                ForEach(store.sources) { source in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(source.name).font(.headline)
                        Text("\(source.rules?.rules.count ?? 0) 枚徽章").font(.caption).foregroundStyle(.secondary)
                        if !source.isBuiltin, source.data.isEmpty {
                            Text(hydrationErrors[source.id] ?? "方案内容将在联网后载入。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("重试载入") { hydrationRevision &+= 1 }.disabled(busy || hydrating)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(Array((source.rules?.rules.map(\.row) ?? []).prefix(8))) { badge in
                                    LocalMediaBadgeImage(badge: badge, builtin: source.isBuiltin)
                                }
                            }.frame(minHeight: 26)
                        }
                        if !source.address.isEmpty { Text(source.address).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                        HStack {
                            Button("预览") { preview = source }.buttonStyle(.bordered).frame(minHeight: 44)
                            Spacer(minLength: 0)
                            Button(store.activeID == source.id ? "已应用" : "应用") { change { $0.apply(source.id) } }
                                .buttonStyle(.bordered).disabled(store.activeID == source.id)
                            if !source.isBuiltin {
                                Button(role: .destructive) { change { $0.remove(source.id) } } label: {
                                    Image(systemName: "trash").frame(width: 44, height: 44)
                                }.buttonStyle(.plain).accessibilityLabel("删除 " + source.name)
                            }
                        }
                    }.padding(.vertical, 4).accessibilityElement(children: .contain).accessibilityIdentifier("settings.badges." + source.name)
                }
            }
        }
        .task(id: hydrationRevision) {
            guard !Task.isCancelled else { return }
            store = LocalMediaBadgeStore.load()
            await hydrate()
        }
        .onDisappear { cancelImport() }
        .onReceive(NotificationCenter.default.publisher(for: LocalMediaBadgeStore.changed)) { _ in
            store = LocalMediaBadgeStore.load()
            if let id = preview?.id { preview = store.sources.first { $0.id == id } }
        }
        .onReceive(NotificationCenter.default.publisher(for: LocalBackupReload.changed)) { note in
            guard LocalBackupReload.includes(note, [.mediaBadges]) else { return }
            cancelImport()
            hydrationRevision &+= 1
            store = LocalMediaBadgeStore.load(); message = ""
            if let id = preview?.id { preview = store.sources.first { $0.id == id } }
        }
        .localGlassDialog(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } }), title: preview?.name ?? "徽章预览") {
            if let source = preview {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 16) {
                        ForEach(source.rules?.rules.map(\.row) ?? []) { badge in
                            VStack(spacing: 7) {
                                LocalMediaBadgeImage(badge: badge, builtin: source.isBuiltin).frame(height: 24)
                                Text(badge.name).font(.caption).lineLimit(2)
                            }.frame(minHeight: 62)
                        }
                    }.padding()
                }.localGlassBackdrop()
            }
        }
    }
    private func hydrate() async {
        guard !Task.isCancelled else { return }
        hydrating = true
        defer { if !Task.isCancelled { hydrating = false } }
        let failures = await LocalMediaBadgeStore.refreshMissingAfterBackup()
        guard !Task.isCancelled else { return }
        hydrationErrors = failures
        store = LocalMediaBadgeStore.load()
    }
    private func change(_ mutate: (inout LocalMediaBadgeStore) -> Void) {
        var next = LocalMediaBadgeStore.load(); mutate(&next)
        do { try next.save(); store = next; message = "" } catch { message = error.localizedDescription }
    }
    private func add() {
        guard !busy else { return }
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            message = "请填写有效的 HTTP / HTTPS 地址。"; return
        }
        dismissAppKeyboard()
        busy = true
        let id = UUID(); importID = id
        importTask = Task {
            defer { if importID == id { busy = false; importTask = nil } }
            do {
                let data = try await LocalMediaBadgeStore.download(address: url.absoluteString)
                guard !Task.isCancelled, importID == id else { return }
                var next = LocalMediaBadgeStore.load(); try next.add(address: value, data: data); try next.save()
                store = next; address = ""; message = "已添加徽章方案，可预览后应用。"
            } catch {
                if !Task.isCancelled, importID == id { message = error.localizedDescription }
            }
        }
    }
    private func cancelImport() {
        importID = UUID()
        importTask?.cancel(); importTask = nil
        busy = false
    }
}

struct LocalMediaBadgeImage: View {
    let badge: PlayerBadgeRules.Row
    let builtin: Bool
    var body: some View {
        if builtin, let image = UIImage(named: "MediaBadge-" + badge.id) {
            Image(uiImage: image).resizable().scaledToFit()
                .frame(width: min(110, max(1, image.size.width / max(1, image.size.height) * 22)), height: 22)
                .accessibilityLabel(badge.name)
        } else {
            AsyncImage(url: URL(string: badge.imageURL)) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else { Text(badge.name).font(.caption2).padding(.horizontal, 5).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 4)) }
            }.frame(maxWidth: 110, minHeight: 22, maxHeight: 22).accessibilityLabel(badge.name)
        }
    }
}
#endif
