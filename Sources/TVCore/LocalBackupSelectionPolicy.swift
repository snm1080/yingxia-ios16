import Foundation

/// A single owner per setting makes export and replacement use the same category boundaries.
public enum LocalBackupSelectionPolicy {
    public static func category(for key: String) -> LocalBackupCategory? {
        if key == "local.followedShows.v1" || key.hasPrefix("local.following.") { return .following }
        guard !key.hasPrefix("qa"), !key.hasPrefix("NS"), !key.hasPrefix("Apple"),
              key != "local.hiddenFeatures", !key.hasPrefix("sync."),
              !["subscriptions", "localSourceGroups", "subscription", "subscriptionAddress", "favorites", "videoFavorites"].contains(key) else { return nil }
        if key.hasPrefix("music") { return .music }
        if key.hasPrefix("manga.") { return .manga }
        if key.hasPrefix("novel.") { return .reading }
        if key.hasPrefix("local.telegram.") { return .telegram }
        if key.hasPrefix("danmaku") { return .danmaku }
        if key.hasPrefix("onlineSubtitle.") { return .onlineSubtitles }
        if key.hasPrefix("aiSubtitle.") { return .aiSubtitles }
        if key.hasPrefix("episodeSkip.") { return .episodeSkip }
        if key.hasPrefix("local.videoCache.") || ["local.playback.prefetchNext", "downloadsSimultaneous"].contains(key) { return .videoCache }
        if key.hasPrefix("local.mediaBadges.") { return .mediaBadges }
        if key.hasPrefix("local.htmlHome.") { return .html }
        if key.hasPrefix("local.iptv.") { return .liveSubscriptions }
        if key.hasPrefix("local.tmdb."), key != "local.tmdb.cache" { return .tmdb }
        if key == "tmdbLookups" || key.hasPrefix("tmdbMatch") { return .tmdb }
        if key == "local.hlsAdClean" || key.hasPrefix("local.adClean") { return .adCleaning }
        if key.hasPrefix("local.search."), !key.hasSuffix(".cache") { return .globalSearch }
        if ["videoSearchHistory", "local.home.search.history.v1", "local.home.detailSearchEntry.v1", "local.home.indexDetailSearchEntry.v1", "searchResultsAsList", "searchShowsActivity"].contains(key)
            || key.hasPrefix("discover.search.") || key.hasPrefix("local.pan.") { return .globalSearch }
        if ["cloudDriveAccounts", "alistServers", "bilibiliAccount", "douyinAccount", "pluginAnswers"].contains(key) { return .accounts }
        if key.hasPrefix("sourceOrder.") || key.hasPrefix("hiddenSources.") || key.hasPrefix("local.subscription.")
            || key == "sources.foldedGroups" { return .sources }
        if key.hasPrefix("local.source.panel.python.") { return .python }
        if key.hasPrefix("local.source.panel.") { return .sources }
        let settings: Set<String> = ["autoPlayNextEpisode", "audioSourcesWithVideo", "episodesReversed", "subtitleStyle",
            "subtitleDelay", "subtitleTimings", "phoneTabLabels", "phoneTabOrder", "playOnReceives", "bilibiliCastEnabled",
            "searchShowsActivity", "showsHistoryFileDetails", "showsPlaybackInfo", "videoSmoothMotion", "videoUpscale",
            "sendsErrorReports", "downloadsSimultaneous", "recommendationSource"]
        if settings.contains(key) || key.hasPrefix("local.") || key.hasPrefix("player.") || key.hasPrefix("reader.")
            || key.hasPrefix("discover.") { return .settings }
        return nil
    }

    /// Rebase only file URLs and absolute filesystem paths inside the old app container.
    /// Remote URLs (including signed/query-authenticated subscription addresses) stay byte-for-byte intact.
    public static func relocate(_ value: Any, from oldContainer: String?, to newContainer: String) -> Any {
        guard let oldContainer, !oldContainer.isEmpty, oldContainer != newContainer else { return value }
        if let object = value as? [String: Any] {
            return object.mapValues { relocate($0, from: oldContainer, to: newContainer) }
        }
        if let array = value as? [Any] { return array.map { relocate($0, from: oldContainer, to: newContainer) } }
        guard let string = value as? String else { return value }
        let prefix = oldContainer.hasSuffix("/") ? oldContainer : oldContainer + "/"
        if string.hasPrefix(prefix) { return newContainer + "/" + string.dropFirst(prefix.count) }
        if let url = URL(string: string), url.isFileURL, url.path.hasPrefix(prefix) {
            return URL(fileURLWithPath: newContainer + "/" + url.path.dropFirst(prefix.count)).absoluteString
        }
        return value
    }

    public static func merged(_ old: Any?, incoming: Any, replacing: Bool) -> Any {
        guard !replacing, let old else { return incoming }
        if let old = old as? [String: Any], let incoming = incoming as? [String: Any] {
            return old.merging(incoming) { current, _ in current }
        }
        if let old = old as? [String], let incoming = incoming as? [String] {
            var seen = Set<String>(); return (old + incoming).filter { seen.insert($0).inserted }
        }
        if let old = old as? Data, let incoming = incoming as? Data,
           let left = try? JSONSerialization.jsonObject(with: old), let right = try? JSONSerialization.jsonObject(with: incoming),
           let data = try? JSONSerialization.data(withJSONObject: mergeJSON(left, right)) { return data }
        return old
    }

    private static func mergeJSON(_ old: Any, _ incoming: Any) -> Any {
        if let old = old as? [[String: Any]], let incoming = incoming as? [[String: Any]] {
            func identities(_ row: [String: Any]) -> Set<String> {
                var channel = Set<String>()
                if let peer = row["peerID"] as? String, !peer.isEmpty { channel.insert("peer:" + peer) }
                if let username = row["username"] as? String, !username.isEmpty { channel.insert("username:" + username.lowercased()) }
                if !channel.isEmpty { return channel }
                if let tmdbID = row["tmdbID"] as? Int, tmdbID > 0 { return ["tv:\(tmdbID)"] }
                for key in ["id", "key", "address", "url"] { if let value = row[key] as? String { return [key + ":" + value] } }
                return []
            }
            var seen = Set(old.flatMap(identities))
            return old + incoming.filter { row in
                let keys = identities(row), missing = keys.isDisjoint(with: seen)
                seen.formUnion(keys)
                return missing
            }
        }
        if let old = old as? [String: Any], let incoming = incoming as? [String: Any] {
            return old.merging(incoming) { current, next in
                if current is [Any] || current is [String: Any] { return mergeJSON(current, next) }
                return current
            }
        }
        if let old = old as? [String], let incoming = incoming as? [String] {
            var seen = Set<String>(); return (old + incoming).filter { seen.insert($0).inserted }
        }
        return old
    }
}
