#if os(iOS)
import SwiftUI
import Perception
import TVCore

/// Reopens the saved source without a search, falling back to the existing home detail flow.
struct FollowingDetailView: View {
    @Environment(Store.self) private var store
    let show: FollowedShow
    @State private var resolved: Resolved?
    @State private var fallback = false
    @State private var notice: String?

    private struct Resolved {
        let video: Video
        let client: CatalogClient
    }
    private var current: FollowedShow { store.followedShows.show(show.tmdbID) ?? show }

    var body: some View {
        WithPerceptionTracking {
            Group {
                if let resolved {
                    VideoDetailView(video: resolved.video, client: resolved.client, preloaded: resolved.video,
                                    metadataHint: .init(id: show.tmdbID, mediaType: .tv), followedItem: current.catalogItem)
                } else if fallback {
                    DiscoverDetailView(item: current.catalogItem)
                } else {
                    ProgressView("正在打开追剧详情…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .overlay(alignment: .top) {
                if let notice {
                    Text(notice).font(.subheadline).foregroundStyle(Color.primary)
                        .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 20).padding(.top, 54).allowsHitTesting(false)
                }
            }
            .task(id: store.subscriptionRevision) {
                guard resolved == nil, !fallback else { return }
                await open()
            }
            .task(id: notice) {
                guard notice != nil else { return }
                do { try await Task.sleep(for: .seconds(4)); notice = nil } catch {}
            }
        }
    }

    private func open() async {
        guard let source = current.source else {
            useSearch("未保存原站点，已为你搜索播放资源。")
            return
        }
        guard let client = store.catalogClient(for: source) else {
            useSearch("原站点已不可用，已为你搜索其他播放资源。")
            return
        }
        do {
            let video = try await client.detail(source.videoID, cached: false)
            try Task.checkCancellation()
            guard !video.id.isEmpty, !video.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  client.site.isIndexSource || !video.episodes.isEmpty else {
                useSearch("原站点的剧集已不可用，已为你搜索其他播放资源。")
                return
            }
            resolved = Resolved(video: video, client: client)
        } catch {
            guard !Task.isCancelled else { return }
            useSearch("暂时无法打开原站点，已为你搜索其他播放资源。")
        }
    }
    private func useSearch(_ message: String) { notice = message; fallback = true }
}
#endif
