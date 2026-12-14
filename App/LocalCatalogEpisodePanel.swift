#if os(iOS)
import SwiftUI
import Perception
import TVCore

/// The ordinary, home and index detail pages share one grouping/order/layout
/// presentation. Episode identity and playback order remain the source's values.
struct LocalCatalogEpisodePanel<Metadata: View, EpisodeContent: View>: View {
    let input: LocalCatalogEpisodeSnapshot.Input
    let owner: String
    var watchedEpisodeID: Episode.ID? = nil
    let loading: Bool
    @ViewBuilder let metadata: () -> Metadata
    @ViewBuilder let episode: (LocalCatalogDetailEpisode, Bool) -> EpisodeContent
    @AppStorage("episodesReversed") private var reversesEpisodes = false
    @State private var selectedGroup = 0
    @State private var groupOwner: String?
    @State private var list = false
    @State private var prepared: LocalCatalogEpisodeSnapshot?
    @State private var positionedOwner: String?
    @State private var positionedEpisodeID: Episode.ID?
    @State private var revealRevision = UUID()

    var body: some View {
        WithPerceptionTracking {
            let snapshot = prepared?.input == input ? prepared : nil
            let entries = snapshot?.entries ?? []
            let ordered = snapshot?.ordered ?? []
            let count = (input.episodes.count + LocalCatalogDetailRules.groupSize - 1) / LocalCatalogDetailRules.groupSize
            let group = groupOwner == owner ? min(selectedGroup, max(0, count - 1)) : 0
            let visible = LocalCatalogDetailRules.page(ordered, group: group, descending: reversesEpisodes).map { entries[$0.index] }
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("剧集").font(.headline)
                        Text("\(input.episodes.count) 集").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                        if count > 1 {
                            ScrollViewReader { groupProxy in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 5) {
                                        ForEach(0..<count, id: \.self) { index in
                                            let start = index * LocalCatalogDetailRules.groupSize + 1
                                            let end = min((index + 1) * LocalCatalogDetailRules.groupSize, input.episodes.count)
                                            Button { groupOwner = owner; selectedGroup = index } label: {
                                                Text(start == end ? "\(start)" : "\(start)-\(end)")
                                                    .font(.system(size: 11)).monospacedDigit().padding(.horizontal, 10).frame(minHeight: 44)
                                                    .foregroundStyle(index == group ? Brand.accent : Color.secondary)
                                                    .background(index == group ? Brand.accent.opacity(0.1) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                                                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(index == group ? Brand.accent.opacity(0.45) : Color.primary.opacity(0.12), lineWidth: 0.5) }
                                            }.buttonStyle(.plain).accessibilityLabel("剧集分段 \(start) 到 \(end)")
                                                .accessibilityAddTraits(index == group ? .isSelected : [])
                                                .accessibilityIdentifier("detail.episodeGroup.\(index)")
                                                .id(index)
                                        }
                                    }
                                    .background {
                                        IPTVPanelInitialReveal(target: group) { groupProxy.scrollTo($0, anchor: .center) }
                                            .id("\(owner):\(group)")
                                    }
                                }
                            }
                        } else { Spacer(minLength: 0) }
                    }
                    HStack(spacing: 4) {
                        metadata()
                        Spacer(minLength: 0)
                        if input.episodes.count > 1 {
                            Button { reversesEpisodes.toggle() } label: {
                                Label(reversesEpisodes ? "倒序" : "正序", systemImage: reversesEpisodes ? "arrow.up" : "arrow.down")
                                    .font(.system(size: 11)).padding(.horizontal, 8).frame(minHeight: 44)
                            }.buttonStyle(.plain).accessibilityLabel(reversesEpisodes ? "切换为正序" : "切换为倒序")
                                .accessibilityIdentifier("episodes.reverse")
                        }
                        Button { list.toggle() } label: {
                            Label(list ? "缩略图" : "列表", systemImage: list ? "rectangle.stack" : "list.bullet")
                                .font(.system(size: 11)).padding(.horizontal, 8).frame(minHeight: 44)
                                .foregroundStyle(list ? Brand.accent : Color.primary)
                        }.buttonStyle(.plain).accessibilityLabel(list ? "显示剧集缩略图" : "显示默认剧集列表")
                            .accessibilityIdentifier("detail.episodes.layout")
                    }
                }
                if loading {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在解析播放地址…").font(.system(size: 12)).foregroundStyle(.secondary) }
                        .accessibilityElement(children: .combine)
                }
                if snapshot == nil {
                    ProgressView().frame(maxWidth: .infinity).frame(height: 80)
                } else if list {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10, alignment: .top)], spacing: 10) {
                                ForEach(visible) { value in WithPerceptionTracking { episode(value, true) }.id(value.id) }
                            }
                            .background { reveal(in: visible, proxy: proxy) }
                        }.frame(height: min(420, CGFloat((visible.count + 1) / 2) * 74))
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 16) {
                                ForEach(visible) { value in WithPerceptionTracking { episode(value, false) }.id(value.id) }
                            }.padding(.vertical, 2)
                                .background { reveal(in: visible, proxy: proxy) }
                        }.id("\(owner):\(group):\(reversesEpisodes)")
                    }
                }
            }
            .task(id: input) {
                guard prepared?.input != input else { return }
                guard let value = await LocalCatalogEpisodeSnapshot.prepare(input), !Task.isCancelled else { return }
                prepared = value
                restoreHistoryPosition(value)
            }
            .appOnChange(of: owner) { _, _ in restoreHistoryPosition(prepared?.input == input ? prepared : nil) }
            .appOnChange(of: watchedEpisodeID) { _, _ in restoreHistoryPosition(prepared?.input == input ? prepared : nil) }
            .accessibilityIdentifier("detail.episodes")
        }
    }

    private func restoreHistoryPosition(_ snapshot: LocalCatalogEpisodeSnapshot?) {
        guard let snapshot, positionedOwner != owner || positionedEpisodeID != watchedEpisodeID else { return }
        groupOwner = owner
        selectedGroup = watchedEpisodeID.flatMap { snapshot.group(containing: $0) } ?? 0
        positionedOwner = owner; positionedEpisodeID = watchedEpisodeID
        revealRevision = UUID()
    }

    private func reveal(in visible: [LocalCatalogDetailEpisode], proxy: ScrollViewProxy) -> some View {
        let target = watchedEpisodeID.flatMap { id in visible.first(where: { $0.id == id })?.id }
        return IPTVPanelInitialReveal(target: target) { proxy.scrollTo($0, anchor: .center) }
            .id(revealRevision)
    }
}
#endif
