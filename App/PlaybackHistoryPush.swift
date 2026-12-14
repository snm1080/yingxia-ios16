import Foundation
import TVCore

/// A recent, successfully played 115 share or verified ED2K file. The provider
/// authorizes the file again on every play. Only its catalog file reference is
/// eligible for a history shortcut.
struct PlaybackHistoryPush {
    let context: PlaybackHistoryContext
    let observedAt: Date
    let profileRevision: Int
    let cacheRevision: UInt64

    init?(context: PlaybackHistoryContext, client: CatalogClient) {
        guard context.videoID == client.pushInput, Self.matches(context, client: client),
              let revision = client.pushHistoryProfileRevision else { return nil }
        self.context = context
        self.observedAt = Date()
        self.profileRevision = revision
        self.cacheRevision = MediaCache.shared.revision
    }

    static func matches(_ context: PlaybackHistoryContext, client: CatalogClient) -> Bool {
        share(context, client: client) != nil || ed2k(context, client: client) != nil
    }

    static func share(_ context: PlaybackHistoryContext, client: CatalogClient) -> (code: String, password: String)? {
        guard context.episodeFlag == "P115", client.site.type == 3, client.site.sourceKey == "nodejs_push",
              context.origin == client.origin, context.sourceKey == client.site.sourceKey,
              ["/spider/push/3", "/spider/push/4"].contains(client.site.raw["catPawOpen"]?.string ?? ""),
              let bundle = URL(string: client.site.api), bundle.scheme == "https", LocalSourceLibrary.profileIdentity(at: bundle) != nil,
              let url = URLComponents(string: context.videoID), url.scheme == "https", url.user == nil, url.password == nil,
              ["115.com", "115cdn.com", "anxia.com"].contains(url.host?.lowercased() ?? "") else { return nil }
        let path = url.path.split(separator: "/")
        let passwords = (url.queryItems ?? []).filter { $0.name == "password" }
        guard path.count == 2, path[0] == "s", passwords.count == 1,
              let password = passwords[0].value, !password.isEmpty else { return nil }
        return (String(path[1]), password)
    }

    static func ed2k(_ context: PlaybackHistoryContext, client: CatalogClient) -> (size: Int64, hash: String)? {
        guard context.episodeFlag == "磁力", client.site.type == 3, client.site.sourceKey == "nodejs_push",
              context.origin == client.origin, context.sourceKey == client.site.sourceKey,
              ["/spider/push/3", "/spider/push/4"].contains(client.site.raw["catPawOpen"]?.string ?? ""),
              let bundle = URL(string: client.site.api), bundle.scheme == "https", LocalSourceLibrary.profileIdentity(at: bundle) != nil else { return nil }
        let parts = context.videoID.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 6, parts[0].lowercased() == "ed2k://", parts[1].lowercased() == "file",
              !parts[2].isEmpty, let size = Int64(parts[3]), size > 0,
              parts[4].utf8.count == 32,
              parts[4].utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              parts.last == "/" else { return nil }
        return (size, parts[4].lowercased())
    }

    func video(in catalog: PlaybackCatalog, for current: PlaybackHistoryContext, client: CatalogClient,
               now: Date = Date()) -> Video? {
        let age = now.timeIntervalSince(observedAt)
        guard age >= 0, age < 6 * 3600, cacheRevision == MediaCache.shared.revision,
              context.libraryScope == current.libraryScope, context.id == current.id,
              context.episodeID == current.episodeID, context.episodeFlag == current.episodeFlag,
              context.episodeName == current.episodeName, catalog.video.id == current.videoID,
              catalog.client.origin == client.origin, catalog.client.site == client.site,
              catalog.client.site.api == client.site.api, catalog.client.pushInput == client.pushInput, client.pushInput == current.videoID,
              catalog.client.pushFlags == client.pushFlags, client.pushFlags.contains(current.episodeFlag),
              let episode = current.episode(in: catalog.video.episodes), episode.id == current.episodeID,
              episode.videoID == current.videoID, episode.address.utf8.count <= 1024,
              profileRevision == client.pushHistoryProfileRevision else { return nil }
        if let share = Self.share(current, client: client) {
            guard episode.address.hasPrefix("!vod1!") else { return nil }
            var base64 = episode.address.dropFirst(6).replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
            func fileID(_ value: String) -> Bool {
                (1...20).contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) }
            }
            guard let data = Data(base64Encoded: base64), let parts = try? JSONDecoder().decode([String].self, from: data),
                  parts.count == 4, parts[0] == share.code, parts[1] == share.password, fileID(parts[2]),
                  parts[3].isEmpty || fileID(parts[3]) else { return nil }
            return catalog.video
        }
        if let link = Self.ed2k(current, client: client) {
            let parts = episode.address.split(separator: "*", omittingEmptySubsequences: false)
            func pickCode(_ value: Substring) -> Bool {
                (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
                }
            }
            guard parts.count == 4, parts[0] == "own", pickCode(parts[1]), !parts[2].isEmpty,
                  Int64(parts[3]) == link.size else { return nil }
            return catalog.video
        }
        return nil
    }
}
