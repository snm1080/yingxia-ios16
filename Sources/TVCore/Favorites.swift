import Foundation
import Perception

public enum FavoriteKind: String, Codable, Sendable {
    case live, video, episode, music, cloud
}

public struct FavoriteVideo: Codable, Hashable, Sendable {
    public var origin: URL
    public var sourceKey: String
    public var sourceName: String
    public var videoID: String
    public var videoName: String
    public var poster: URL?
    public var posterHeaders: [String: String]
    public var year: String?

    public init(origin: URL, sourceKey: String, sourceName: String, videoID: String, videoName: String, poster: URL?, posterHeaders: [String: String], year: String?) {
        self.origin = origin
        self.sourceKey = sourceKey
        self.sourceName = sourceName
        self.videoID = videoID
        self.videoName = videoName
        self.poster = poster
        self.posterHeaders = posterHeaders
        self.year = year
    }

    public init(origin fallback: URL, site: Site, video: Video) {
        self.init(origin: site.origin(or: fallback), sourceKey: site.sourceKey, sourceName: site.name, videoID: video.id, videoName: video.name, poster: video.poster, posterHeaders: video.posterHeaders, year: video.year)
    }

    /// Enough for the detail page to refetch this title. Playback addresses are not stored.
    public func listingVideo() -> Video? {
        var json: [String: JSONValue] = ["vod_id": .string(videoID), "vod_name": .string(videoName)]
        if let year { json["vod_year"] = .string(year) }
        if let poster { json["vod_pic"] = .string(posterField(poster)) }
        return Video(json: json, origin: origin)
    }

    /// `Video` reads artwork headers from the TVBox suffix on `vod_pic`.
    private func posterField(_ poster: URL) -> String {
        let headers = posterHeaders.filter { name, value in
            name.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil && !value.contains("\r") && !value.contains("\n")
        }
        guard !headers.isEmpty else { return poster.absoluteString }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(headers), let json = String(data: data, encoding: .utf8) else { return poster.absoluteString }
        return poster.absoluteString + "@Headers=" + json
    }
}

public struct FavoriteEpisode: Codable, Hashable, Sendable {
    public var video: FavoriteVideo
    public var episodeFlag: String
    public var episodeName: String
    public var episodeID: String

    public init(video: FavoriteVideo, episodeFlag: String, episodeName: String, episodeID: String) {
        self.video = video
        self.episodeFlag = episodeFlag
        self.episodeName = episodeName
        self.episodeID = episodeID
    }

    public func historyContext() -> PlaybackHistoryContext {
        var context = PlaybackHistoryContext(origin: video.origin, sourceKey: video.sourceKey, sourceName: video.sourceName, videoID: video.videoID, videoName: video.videoName, poster: video.poster, episodeID: episodeID, episodeName: episodeName, episodeFlag: episodeFlag)
        context.year = video.year
        context.posterHeaders = video.posterHeaders.isEmpty ? nil : video.posterHeaders
        return context
    }

    /// Continue Watching's position only when that entry is still this episode. A later episode of the same video starts at 0. A finished entry also starts at 0, matching `resumePosition`.
    public func resumePosition(in entries: [PlaybackHistoryEntry]) -> Double {
        guard let entry = entries.first(where: { item in
            item.context.origin == video.origin && item.context.sourceKey == video.sourceKey && item.context.videoID == video.videoID
                && item.context.episodeFlag == episodeFlag && item.context.episodeName == episodeName
        }) else { return 0 }
        return entry.resumePosition
    }
}

public struct FavoriteCloudFile: Codable, Hashable, Sendable {
    public var driveKey: String
    public var folderID: String
    public var folderName: String
    public var fileID: String
    public var fileName: String
    public var size: Int64

    public init(driveKey: String, folderID: String, folderName: String, fileID: String, fileName: String, size: Int64) {
        self.driveKey = driveKey
        self.folderID = folderID
        self.folderName = folderName
        self.fileID = fileID
        self.fileName = fileName
        self.size = size
    }
}

public enum FavoriteItem: Codable, Hashable, Sendable, Identifiable {
    case live(Channel)
    case video(FavoriteVideo)
    case episode(FavoriteEpisode)
    case music(MusicTrack)
    case cloud(FavoriteCloudFile)

    public var kind: FavoriteKind {
        switch self {
        case .live: .live
        case .video: .video
        case .episode: .episode
        case .music: .music
        case .cloud: .cloud
        }
    }

    public var key: String {
        switch self {
        case .live(let channel):
            if LiveCatalog.isRoomAddress(channel.url) { return "live|" + channel.url.absoluteString }
            // Build 69: the key names the channel port-free, so the same
            // channel saved under two worker generations is one item.
            return "live|" + channel.group + "|" + channel.name + "|" + WorkerAddress.matchingKey(channel.url)
        case .video(let video):
            return "video|" + EpisodeSkipSettings.scope(origin: video.origin, source: video.sourceKey, video: video.videoID)
        case .episode(let episode):
            let videoKey = EpisodeSkipSettings.scope(origin: episode.video.origin, source: episode.video.sourceKey, video: episode.video.videoID)
            return "episode|" + videoKey + "|" + episode.episodeFlag + "|" + episode.episodeName
        case .music(let track):
            return "music|" + track.id
        case .cloud(let file):
            return "cloud|" + file.driveKey + "|" + file.fileID
        }
    }

    public var id: String { key }

    public func matches(_ other: FavoriteItem) -> Bool {
        switch (self, other) {
        case (.live(let saved), .live(let channel)):
            // Build 69: two writings of one channel — canonical, or
            // loopback under different ports — are the same favourite.
            let savedKey = saved.group + "|" + saved.name + "|" + WorkerAddress.matchingKey(saved.url)
            let channelKey = channel.group + "|" + channel.name + "|" + WorkerAddress.matchingKey(channel.url)
            return savedKey == channelKey || (LiveCatalog.isRoomAddress(channel.url) && saved.url == channel.url)
        default:
            return key == other.key
        }
    }

    /// Build 69: a saved live channel whose address a bundle worker
    /// minted is rewritten to canonical form when the listing registry
    /// can still name its bundle (a channel saved this session, from
    /// the list that recorded it). One the registry cannot attribute
    /// keeps its written address — playback resolves or relocates it at
    /// use, and the port-free key above keeps it one item either way.
    public func canonicalizingLiveAddress() -> FavoriteItem {
        guard case .live(let channel) = self, WorkerAddress.isLoopbackWorker(channel.url),
              let entry = LiveBundleSources.entry(for: channel), let bundle = URL(string: entry.identity) else { return self }
        WorkerAddress.noteBundle(bundle: bundle, origin: entry.source.url)
        let url = WorkerAddress.canonicalURL(channel.url, bundle: bundle, origin: entry.source.url)
        let logo = channel.logo.map { WorkerAddress.canonicalURL($0, bundle: bundle, origin: entry.source.url) }
        guard url != channel.url || logo != channel.logo else { return self }
        return .live(Channel(name: channel.name, group: channel.group, url: url, logo: logo, tvgId: channel.tvgId,
                             headers: channel.headers, skipScope: channel.skipScope, historyContext: channel.historyContext,
                             resumePosition: channel.resumePosition, subtitles: channel.subtitles, playback: channel.playback))
    }
}

struct FavoriteDocument: Codable {
    var version: Int
    var items: [FavoriteItem]
}

@MainActor @Perceptible public final class Favorites {
    public private(set) var items: [FavoriteItem] = []
    public private(set) var persistenceError: String?
    public var isEnabled = true
    private let defaults: UserDefaults
    private static let storageKey = "favorites"
    /// Called after the viewer changes the list (not after `adopt`), for iCloud sync.
    @PerceptionIgnored public var onChange: (@MainActor () -> Void)?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var migrated = false
        if let data = defaults.data(forKey: Self.storageKey) {
            if let document = try? JSONDecoder().decode(FavoriteDocument.self, from: data), document.version == 2 {
                items = document.items.map { $0.canonicalizingLiveAddress() }
            } else if let channels = try? JSONDecoder().decode([Channel].self, from: data) {
                items = channels.map { FavoriteItem.live($0).canonicalizingLiveAddress() }
                migrated = true
            }
        }
        if adoptVideoFavorites() { migrated = true }
        if migrated { persist() }
    }

    /// Shows saved by the earlier favorites list, once. Unfavoriting one afterwards stays removed.
    private func adoptVideoFavorites() -> Bool {
        let adopted = "videoFavorites.adopted.v1"
        guard !defaults.bool(forKey: adopted) else { return false }
        defaults.set(true, forKey: adopted)
        guard let data = defaults.data(forKey: "videoFavorites"),
              let shows = try? JSONDecoder().decode([VideoFavorite].self, from: data) else { return false }
        var added = false
        for show in shows.reversed() {
            let video = FavoriteVideo(origin: show.origin, sourceKey: show.sourceKey, sourceName: show.sourceName, videoID: show.videoID, videoName: show.name, poster: show.poster, posterHeaders: show.posterHeaders ?? [:], year: show.year)
            let item = FavoriteItem.video(video)
            guard !items.contains(where: { $0.matches(item) }) else { continue }
            items.insert(item, at: 0)
            added = true
        }
        return added
    }

    public func contains(_ item: FavoriteItem) -> Bool {
        switch item {
        case .video(let video): return titleVideos.contains { FavoriteItem.video($0).key == FavoriteItem.video(video).key }
        case .episode(let episode): return contains(.video(episode.video))
        default: return items.contains { $0.matches(item) }
        }
    }

    public func toggle(_ item: FavoriteItem) {
        guard isEnabled else { return }
        let item = item.canonicalizingLiveAddress()
        if case .episode(let episode) = item { toggle(.video(episode.video)); return }
        if case .video(let video) = item, contains(item) { removeTitle(video); return }
        if let index = items.firstIndex(where: { $0.matches(item) }) { items.remove(at: index) }
        else { items.insert(item, at: 0) }
        persist()
        onChange?()
    }

    /// Earlier editions could save individual episodes. Present each as its title while preserving
    /// the original record until the viewer explicitly removes or clears that title.
    public var titleVideos: [FavoriteVideo] {
        var seen = Set<String>()
        return items.compactMap { item -> FavoriteVideo? in
            let video: FavoriteVideo
            switch item {
            case .video(let value): video = value
            case .episode(let value): video = value.video
            default: return nil
            }
            return seen.insert(FavoriteItem.video(video).key).inserted ? video : nil
        }
    }
    public func removeTitle(_ video: FavoriteVideo) {
        let key = FavoriteItem.video(video).key
        items.removeAll { item in
            switch item {
            case .video(let value): return FavoriteItem.video(value).key == key
            case .episode(let value): return FavoriteItem.video(value.video).key == key
            default: return false
            }
        }
        persist(); onChange?()
    }
    public func clearTitles() {
        items.removeAll { $0.kind == .video || $0.kind == .episode }
        persist(); onChange?()
    }

    /// Every item by its key, as iCloud sync compares them.
    public var syncValues: [String: FavoriteItem] { Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first }) }

    /// The list merged with other devices': the newest change first; items changed at the same moment keep this device's order.
    public func adopt(_ synced: [CloudSyncItem<FavoriteItem>]) {
        let rank = Dictionary(items.enumerated().map { ($0.element.key, $0.offset) }, uniquingKeysWith: min)
        items = synced.sorted { lhs, rhs in
            if lhs.stamp != rhs.stamp { return lhs.stamp > rhs.stamp }
            return (rank[lhs.id] ?? Int.max, lhs.id) < (rank[rhs.id] ?? Int.max, rhs.id)
        }.map(\.value)
        persist()
    }

    public func items(_ kind: FavoriteKind) -> [FavoriteItem] { items.filter { $0.kind == kind } }

    public var liveChannels: [Channel] {
        items.compactMap { if case .live(let channel) = $0 { channel } else { nil } }
    }

    /// The songs saved with Like, newest first, which Liked Songs plays as one list.
    public var musicTracks: [MusicTrack] {
        items.compactMap { if case .music(let track) = $0 { track } else { nil } }
    }

    private func persist() {
        do {
            defaults.set(try JSONEncoder().encode(FavoriteDocument(version: 2, items: items)), forKey: Self.storageKey)
            persistenceError = nil
        } catch {
            persistenceError = error.localizedDescription
        }
    }
}
