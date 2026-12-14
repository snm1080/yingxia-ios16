import SwiftUI
import TVCore

/// Official discovery rankings remain available even before a reading source is enabled.
struct NovelSearchDiscovery: View {
    let onSelect: (String) -> Void
    @State private var selected: NovelRankingProvider = .qidian

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 4) {
                ForEach(NovelRankingProvider.allCases) { provider in
                    Button { selected = provider } label: {
                        Text(provider.title)
                            .font(.subheadline.weight(selected == provider ? .semibold : .regular))
                            .lineLimit(1).minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(selected == provider ? Brand.accent : Color.secondary)
                            .background(selected == provider ? Brand.accent.opacity(0.12) : .clear,
                                        in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected == provider ? [.isSelected] : [])
                    .accessibilityIdentifier("novel.discovery.provider.\(provider.rawValue)")
                }
            }
            .padding(4).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
            NovelRankingSection(provider: selected, onSelect: onSelect)
                .id(selected)
        }
        .padding(.horizontal, Layout.gutter)
    }
}

/// Each selected provider owns its request; switching cancels the old view's load.
private struct NovelRankingSection: View {
    let provider: NovelRankingProvider
    let onSelect: (String) -> Void
    @State private var books: [NovelRankingBook] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var failure: String?
    @State private var refresh = 0
    @State private var request = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .disabled(loading)
                    .accessibilityLabel("刷新" + provider.title)
            }
            if books.isEmpty, loading {
                Text("正在加载榜单…").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(books.prefix(10)) { book in
                Button { onSelect(book.title) } label: {
                    HStack(spacing: 12) {
                        Text("\(book.rank)").font(.headline.monospacedDigit())
                            .foregroundStyle(book.rank <= 3 ? Brand.accent : Color.secondary)
                            .frame(width: 26, alignment: .leading)
                        VStack(alignment: .center, spacing: 4) {
                            Text(book.title).font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary).lineLimit(2)
                            if !book.author.isEmpty {
                                Text(book.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.tertiary)
                            .frame(width: 26, alignment: .trailing)
                    }
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索《\(book.title)》")
            }
            if let failure {
                VStack(alignment: .leading, spacing: 8) {
                    if !books.isEmpty { Text("更新失败，以下为上次加载的榜单。").font(.caption).foregroundStyle(.secondary) }
                    Text(failure).font(.footnote).foregroundStyle(.secondary)
                    Button("重试") { refresh += 1 }.font(.footnote.weight(.semibold)).buttonStyle(.borderless)
                }
            }
        }
        .task(id: refresh) { await load(force: refresh > 0) }
    }

    private func load(force: Bool) async {
        guard force || !loaded else { return }
        let identity = UUID()
        request = identity
        loading = true; failure = nil
        defer { if request == identity { loading = false } }
        do {
            let result = try await NovelRankings.shared.load(provider, forceRefresh: force)
            guard !Task.isCancelled, request == identity else { return }
            books = result; loaded = true
        } catch {
            guard !Task.isCancelled, request == identity else { return }
            failure = error.localizedDescription
        }
    }
}
