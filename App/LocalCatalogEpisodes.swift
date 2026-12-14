import SwiftUI
import TVCore

#if os(iOS)
struct LocalCatalogDetailEpisode: Identifiable, Sendable {
    let episode: Episode
    let info: TMDBMatch.EpisodeInfo?
    let title: String
    let numberLabel: String?
    let fileDetail: String?
    let key: LocalCatalogDetailRules.EpisodeKey
    var id: Episode.ID { episode.id }

    static func entries(_ episodes: [Episode], metadata: [Episode.ID: TMDBMatch.EpisodeInfo], details: TMDBMatch.Details?,
                        sourceTitle: String, flag: String, fileDetails: [Episode.ID: String]) -> [Self] {
        let titleSeason = LocalCatalogDetailRules.numbers(flag).season ?? LocalCatalogDetailRules.numbers(sourceTitle).season ?? 1
        let movieTitle = details?.mediaType == .movie ? details?.name : nil
        return episodes.enumerated().map { index, episode in
            let numbers = LocalCatalogDetailRules.numbers(episode.name)
            let info = metadata[episode.id]
            let number = info?.number ?? numbers.episode
            let season = info == nil ? numbers.season ?? titleSeason : details?.season?.number ?? numbers.season ?? titleSeason
            let extra = LocalCatalogDetailRules.isExtra(episode.name)
            let prefix = season == 0 ? "特别篇 · " : season > 1 ? "第 \(season) 季 · " : ""
            let label = movieTitle == nil && !extra ? number.map { prefix + "第 \($0) 集" } : nil
            let title = movieTitle ?? (info?.name.isEmpty == false ? info!.name : episode.name)
            return Self(episode: episode, info: info, title: title, numberLabel: label, fileDetail: fileDetails[episode.id],
                        key: .init(index: index, season: season, number: number, extra: extra))
        }
    }
}

struct LocalCatalogDetailEpisodeCard: View {
    let value: LocalCatalogDetailEpisode
    let video: Video
    let movieArtwork: URL?
    let movie: Bool
    let loading: Bool
    private var size: String? { value.fileDetail?.components(separatedBy: " · ").last.flatMap { ["M", "G", "T"].contains(where: $0.hasSuffix) ? $0 : nil } }
    private var overview: String { value.info?.overview.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
                Color.clear.aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay { LocalCatalogEpisodeArtwork(primary: movieArtwork ?? value.info?.still, fallback: video.poster, headers: video.posterHeaders) }
                    .overlay {
                        if loading { ProgressView().tint(.white).padding(12).background(.black.opacity(0.5), in: Circle()) }
                        else { Image(systemName: "play.fill").font(.system(size: 17)).foregroundStyle(.white).padding(11).background(.black.opacity(0.35), in: Circle()) }
                    }
                    .overlay(alignment: .top) { badges.padding(8) }
                    .overlay(alignment: .bottomTrailing) {
                        if let runtime = value.info?.runtime, runtime.isFinite, runtime > 0 {
                            badge("\(Int(runtime)) 分钟").padding(8)
                        }
                    }.clipped()
            VStack(alignment: overview.isEmpty ? .center : .leading, spacing: 6) {
                Text(value.title).font(.system(size: 13, weight: .medium)).lineLimit(overview.isEmpty ? 2 : 1)
                    .frame(maxWidth: .infinity, alignment: overview.isEmpty ? .center : .leading)
                if movie, value.title != value.episode.name {
                    Text(value.episode.name).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
                if !overview.isEmpty { Text(overview).font(.system(size: 11)).lineSpacing(4).foregroundStyle(.secondary).lineLimit(3) }
            }.padding(.horizontal, 13).padding(.top, 12).padding(.bottom, 14)
        }
        .frame(width: 216, alignment: .topLeading)
        .background(.primary.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
    }
    private var badges: some View {
        HStack(alignment: .top, spacing: 6) {
            if let number = value.numberLabel { badge(number) }
            Spacer(minLength: 0)
            if let size { badge(size) }
        }
    }
    private func badge(_ title: String) -> some View {
        Text(title).font(.system(size: 10, weight: .medium)).monospacedDigit().lineLimit(1).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 5))
    }
}

/// Keep the source poster visible if a TMDB still is missing or its download/decoding fails.
/// Source-specific headers belong only to that source's poster, never to image.tmdb.org.
struct LocalCatalogEpisodeArtwork: View {
    @AppStorage("local.tmdb.custom.v1") private var tmdbSettings = Data()
    @Environment(\.isLocalPageActive) private var pageActive
    let primary: URL?
    let fallback: URL?
    let headers: [String: String]
    @State private var loaded: CGImage?
    @State private var sourceLoaded: CGImage?
    @State private var loadedRequest: Request?
    @State private var sourceRequest: Request?
    @State private var cacheRevision = MediaCache.shared.revision
    private struct Request: Equatable {
        let url: URL?
        let headers: [String: String]
        let revision: UInt64
        let active: Bool
    }
    private var sourceKey: Request {
        _ = tmdbSettings
        return Request(url: fallback.map { TMDBServiceSettings.artworkURL($0) }, headers: headers,
                       revision: cacheRevision, active: pageActive)
    }
    private var primaryKey: Request {
        _ = tmdbSettings
        let url = primary.map { TMDBServiceSettings.artworkURL($0) }
        return Request(url: url == sourceKey.url ? nil : url, headers: [:], revision: cacheRevision, active: pageActive)
    }
    var body: some View {
        ZStack {
            LocalEpisodeArtworkPlaceholder()
            if sourceRequest == sourceKey, let sourceLoaded { Color.clear.overlay { Image(decorative: sourceLoaded, scale: 1).resizable().scaledToFill() } }
            if loadedRequest == primaryKey, let loaded { Color.clear.overlay { Image(decorative: loaded, scale: 1).resizable().scaledToFill() } }
        }.clipped()
            .task(id: sourceKey) {
                let owner = sourceKey
                guard owner.active else { return }
                sourceLoaded = nil
                let image = await Self.loadSource(owner.url, headers: owner.headers)
                guard !Task.isCancelled else { return }
                sourceRequest = owner; sourceLoaded = image
            }
            .task(id: primaryKey) {
                let owner = primaryKey
                guard owner.active else { return }
                loaded = nil
                // Independent tasks display whichever cover arrives first.
                // A stalled source never delays a successful TMDB still.
                let image = await Self.loadSource(owner.url, headers: [:])
                guard !Task.isCancelled else { return }
                loadedRequest = owner; loaded = image
            }
            .onReceive(NotificationCenter.default.publisher(for: MediaCache.invalidated).receive(on: DispatchQueue.main)) { _ in
                cacheRevision = MediaCache.shared.revision
            }
    }
    private static func loadSource(_ url: URL?, headers: [String: String]) async -> CGImage? {
        guard let url else { return nil }
        return try? await PosterLoader.shared.load(PosterResource(url: url, headers: headers)).image
    }
}

/// A local image surface remains visible during loading, with missing metadata,
/// and after either image host fails. It does not depend on the icon font loader.
struct LocalEpisodeArtworkPlaceholder: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.16, green: 0.22, blue: 0.28),
                                    Color(red: 0.08, green: 0.12, blue: 0.18)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.white.opacity(0.04)).padding(12)
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.10), lineWidth: 1).padding(12) }
            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    ForEach(0..<4) { _ in RoundedRectangle(cornerRadius: 2).fill(.white.opacity(0.12)).frame(width: 13, height: 5) }
                }
                Color.clear.frame(height: 40)
                Text("暂无剧照").font(.caption2.weight(.medium)).foregroundStyle(.white.opacity(0.65))
            }
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}

struct LocalCatalogDetailEpisodeRow: View {
    let value: LocalCatalogDetailEpisode
    let movie: Bool
    let loading: Bool
    var body: some View {
        HStack(spacing: 8) {
            if loading { ProgressView().controlSize(.small) } else { Image(systemName: "play.fill").font(.system(size: 12)) }
            VStack(alignment: .leading, spacing: 4) {
                Text(movie ? value.title : value.numberLabel ?? value.episode.name).font(.system(size: 13, weight: .medium)).lineLimit(2)
                if value.episode.name != (movie ? value.title : value.numberLabel ?? value.episode.name) {
                    Text(value.episode.name).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }.padding(12).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.09), lineWidth: 0.5) }
            .contentShape(Rectangle())
    }
}
#endif
