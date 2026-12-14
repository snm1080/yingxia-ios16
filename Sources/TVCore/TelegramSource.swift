import Foundation

/// Native public-preview catalog with authenticated joined-channel access through
/// the embedded Telegram service. All playback retains the originating channel.
public enum TelegramSource {
    public static let keyPrefix = "builtin.telegram."
    public static func site(_ channel: String, title: String? = nil) -> Site {
        let key = keyPrefix + channel.lowercased(), name = title ?? "@" + channel
        let raw: [String: JSONValue] = ["key": .string(key), "name": .string(name), "type": .number(3),
            "api": .string("csp_YingxiaTelegram"), "searchable": .number(0),
            "yingxia": .object(["builtin": .bool(true), "symbol": .string("paperplane.fill")]),
            "ext": .object(["channel": .string(channel)])]
        return Site(key: key, name: name, type: 3, api: "csp_YingxiaTelegram", raw: raw,
                    provenance: SourceProvenance(origin: origin(channel), spider: nil))
    }
    public static let aggregateKey = keyPrefix + "all"
    public static let searchOrigin = URL(string: "telegram://installed/")!
    public static var searchSites: [Site] {
        let records = (try? TelegramChannelSettings.load().records) ?? []
        guard !records.isEmpty else { return [] }
        let channels = records.map { JSONValue.object(["channel": .string($0.channel), "title": .string($0.title)]) }
        return [Site(key: aggregateKey, name: "TG视频", type: 3, api: "csp_YingxiaTelegram",
                     raw: ["searchable": .number(1), "accountRevision": .string(TelegramAccount.revision), "ext": .object(["channels": .array(channels)])],
                     provenance: SourceProvenance(origin: searchOrigin, spider: nil))]
    }
    static func withSearchBudget(_ site: Site, seconds: Double) -> Site {
        guard site.key == aggregateKey else { return site }
        var raw = site.raw; raw["telegramSearchBudget"] = .number(max(0.05, seconds - 0.75))
        return Site(key: site.key, name: site.name, type: site.type, api: site.api, raw: raw,
                    provenance: site.provenance, detectedRuntime: site.detectedRuntime)
    }
    public static var searchCatalog: Subscription? {
        guard !searchSites.isEmpty else { return nil }
        return Subscription(origin: searchOrigin, importedAt: Date(timeIntervalSince1970: 0), sites: [], lives: [], raw: [:])
    }
    public static func resultSite(for video: Video, aggregate: Site) -> Site {
        guard aggregate.key == aggregateKey, let parsed = resultID(video.id) else { return aggregate }
        let channels = aggregate.raw["ext"]?.object?["channels"]?.array ?? []
        let title = channels.first { $0.object?["channel"]?.string == parsed.channel }?.object?["title"]?.string
        return site(parsed.channel, title: title)
    }
    public static func resultVideo(_ video: Video) -> Video {
        guard let parsed = resultID(video.id) else { return video }
        return Video(id: String(parsed.id), name: video.name, poster: video.poster, posterHeaders: video.posterHeaders,
                     year: video.year, remarks: video.remarks, synopsis: video.synopsis, episodes: video.episodes, category: video.category)
    }
    private static func resultID(_ value: String) -> (channel: String, id: Int)? {
        let parts = value.split(separator: "/")
        guard parts.count == 2, validChannel(String(parts[0])), let id = Int(parts[1]), id > 0 else { return nil }
        return (String(parts[0]), id)
    }
    private static func validChannel(_ value: String) -> Bool {
        if value.hasPrefix("peer:") {
            let id = value.dropFirst(5)
            return (1...20).contains(id.count) && id.allSatisfy { $0.isASCII && $0.isNumber }
        }
        return TelegramPublicPreview.isUsername(value)
    }
    private static func publicAlias(_ channel: String) -> String? {
        guard channel.hasPrefix("peer:"), let record = try? TelegramChannelSettings.load().records.first(where: { $0.id == channel }),
              TelegramPublicPreview.isUsername(record.username) else { return nil }
        return record.username
    }
    private static func origin(_ channel: String) -> URL {
        URL(string: "https://t.me/" + (channel.hasPrefix("peer:") ? "c/" + channel.dropFirst(5) : channel))!
    }
    private static func aggregate(_ site: Site, params: [String: String], http: HTTPClient) async throws -> [String: JSONValue] {
        if let ids = params["ids"], let parsed = resultID(ids) {
            return ["list": .array([.object(try details(try await post(channel: parsed.channel, id: parsed.id, http: http)))])]
        }
        let channels = (site.raw["ext"]?.object?["channels"]?.array ?? []).compactMap { $0.object?["channel"]?.string }.filter(validChannel)
        let query = params["wd"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !query.isEmpty else { return ["list": .array([]), "pagecount": .number(1)] }
        guard !channels.isEmpty else { return ["list": .array([]), "pagecount": .number(1)] }
        let budget = max(0.05, min(24, site.raw["telegramSearchBudget"]?.string.flatMap(Double.init) ?? 12))
        let results = await withTaskGroup(of: (String, TelegramPublicPreview.Page?, String?).self) { group in
            var iterator = channels.makeIterator(), rows: [JSONValue] = [], failures: [String] = [], succeeded = 0, completed = 0
            group.addTask {
                do { try await Task.sleep(for: .seconds(budget)) } catch {}
                return ("", nil, nil)
            }
            func enqueue(_ channel: String) {
                group.addTask {
                    do { return (channel, try await preview(channel: channel, query: query, http: http), nil) }
                    catch { return (channel, nil, error.localizedDescription) }
                }
            }
            for _ in 0..<min(3, channels.count) { if let channel = iterator.next() { enqueue(channel) } }
            for await (channel, page, error) in group {
                if Task.isCancelled { group.cancelAll(); break }
                if channel.isEmpty { group.cancelAll(); break }
                completed += 1
                if let page {
                    succeeded += 1
                    for post in page.posts where post.title.localizedCaseInsensitiveContains(query) || post.text.localizedCaseInsensitiveContains(query) {
                        var fields = videoFields(post); fields["vod_id"] = .string(channel + "/" + String(post.id))
                        rows.append(.object(fields))
                    }
                } else if let error { failures.append(error) }
                if completed == channels.count { group.cancelAll(); break }
                if let next = iterator.next() { enqueue(next) }
            }
            return (rows, succeeded, failures)
        }
        try Task.checkCancellation()
        if results.1 == 0, let error = results.2.first { throw TVError.unsupported(error) }
        return ["list": .array(results.0), "pagecount": .number(1)]
    }
    public static func channel(of site: Site) -> String? {
        let value = site.raw["ext"]?.object?["channel"]?.string ?? String(site.key.dropFirst(keyPrefix.count))
        return site.isTelegram && validChannel(value) ? value : nil
    }
    public static func preview(channel: String, before: Int? = nil, query: String? = nil, http: HTTPClient = HTTPClient()) async throws -> TelegramPublicPreview.Page {
        guard validChannel(channel) else { throw TVError.invalidURL }
        let authorized = await TelegramAccount.isAuthorized()
        try Task.checkCancellation()
        if authorized { return try await TelegramAccount.preview(channel: channel, before: before, query: query) }
        if channel.hasPrefix("peer:") {
            do { return try await TelegramAccount.preview(channel: channel, before: before, query: query) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                guard let alias = publicAlias(channel) else { throw error }
                return try await preview(channel: alias, before: before, query: query, http: http)
            }
        }
        var url = URLComponents(string: "https://t.me/s/" + channel)!
        var items: [URLQueryItem] = []
        if let before { items.append(URLQueryItem(name: "before", value: String(before))) }
        if let query, !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        if !items.isEmpty { url.queryItems = items }
        let html = try await fetch(url.url!, http: http)
        let page = TelegramPublicPreview.parse(html, channel: channel)
        // Telegram redirects private, missing and non-channel usernames to a generic landing page.
        guard html.contains("tgme_channel_info") || !page.posts.isEmpty else {
            do { return try await TelegramAccount.preview(channel: channel, before: before, query: query) }
            catch is CancellationError { throw CancellationError() }
            catch { throw TVError.unsupported("此频道不提供公开预览。请登录 Telegram 后读取；私密频道还需要账号已加入。") }
        }
        return page
    }
    public static func video(_ post: TelegramPublicPreview.Post, channel: String) -> Video {
        Video(id: String(post.id), name: post.title, poster: post.poster.flatMap(URL.init(string:)),
              posterHeaders: ["Referer": "https://t.me/"], remarks: post.date, synopsis: post.text)
    }
    static func request(_ site: Site, params: [String: String], http: HTTPClient) async throws -> [String: JSONValue] {
        if let address = params["play"] { return try await play(address, http: http) }
        if site.key == aggregateKey { return try await aggregate(site, params: params, http: http) }
        guard let channel = channel(of: site) else { throw TVError.invalidURL }
        if let ids = params["ids"], let id = Int(ids) {
            return ["list": .array([.object(try details(try await post(channel: channel, id: id, http: http)))])]
        }
        let query = params["wd"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let page = try await preview(channel: channel, query: query, http: http)
        let posts = page.posts.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.text.localizedCaseInsensitiveContains(query) }
        return ["class": .array([]), "list": .array(posts.map { .object(videoFields($0)) }), "pagecount": .number(1)]
    }
    private static func post(channel: String, id: Int, http: HTTPClient) async throws -> TelegramPublicPreview.Post {
        let authorized = await TelegramAccount.isAuthorized()
        try Task.checkCancellation()
        if authorized { return try await TelegramAccount.resolve(channel: channel, id: id) }
        if channel.hasPrefix("peer:") {
            do { return try await TelegramAccount.resolve(channel: channel, id: id) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                guard let alias = publicAlias(channel) else { throw error }
                return try await post(channel: alias, id: id, http: http)
            }
        }
        if let html = try? await fetch(URL(string: "https://t.me/\(channel)/\(id)?embed=1")!, http: http),
           let post = TelegramPublicPreview.posts(in: html, channel: channel).first(where: { $0.id == id && $0.isPlayable }) { return post }
        guard let post = try await preview(channel: channel, before: id < Int.max ? id + 1 : id, http: http).posts.first(where: { $0.id == id }) else {
            return try await TelegramAccount.resolve(channel: channel, id: id)
        }
        return post
    }
    private static func play(_ address: String, http: HTTPClient) async throws -> [String: JSONValue] {
        let incoming = URL(string: address)
        let parts = incoming?.pathComponents.filter { $0 != "/" } ?? []
        let privateLink = ["t.me", "telegram.me", "telegram.dog"].contains(incoming?.host?.lowercased() ?? "")
            && parts.count == 3 && parts[0] == "c" && Int(parts[1]) != nil && Int(parts[2]) != nil
        if address.hasPrefix("tg://channel/") || privateLink {
            guard let result = try await TelegramAccount.call("play", ["address": .string(address)]).object else { throw TVError.invalidURL }
            if let preview = result["publicPreview"]?.string, let direct = try await publicPlayback(preview, http: http) {
                var preferred = result
                preferred["url"] = .string(direct)
                preferred["header"] = .object(["Referer": .string("https://t.me/"), "User-Agent": .string(HTTPClient.userAgent)])
                return preferred
            }
            return result
        }
        let headers: JSONValue = .object(["Referer": .string("https://t.me/"), "User-Agent": .string(HTTPClient.userAgent)])
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw TVError.invalidURL }
        if CatalogClient.isDirectMedia(address) { return ["parse": .number(0), "url": .string(address), "header": headers] }
        if let html = try? await fetch(url, http: http), let media = TelegramPublicPreview.video(in: html),
           let video = URL(string: media, relativeTo: url)?.absoluteURL, ["http", "https"].contains(video.scheme?.lowercased() ?? "") {
            return ["parse": .number(0), "url": .string(video.absoluteString), "header": headers]
        }
        let telegramPost = ["t.me", "telegram.me", "telegram.dog"].contains(url.host?.lowercased() ?? "")
            && parts.count == 2 && TelegramPublicPreview.isUsername(parts[0]) && Int(parts[1]) != nil
        let isComment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "comment" } == true
        if telegramPost && !isComment {
            do {
                if let result = try await TelegramAccount.call("play", ["address": .string(address)]).object { return result }
            } catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation() }
        }
        return ["parse": .number(1), "url": .string(address), "header": headers]
    }
    /// Public CDN bytes keep their original transport even when account metadata
    /// supplies the catalogue. Probe one byte before replacing the private route.
    private static func publicPlayback(_ address: String, http: HTTPClient) async throws -> String? {
        guard let url = URL(string: address), url.scheme == "https", url.host == "t.me" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 2, TelegramPublicPreview.isUsername(parts[0]), let id = Int(parts[1]) else { return nil }
        let result = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                guard let html = try? await fetch(url, http: http),
                      let post = TelegramPublicPreview.posts(in: html, channel: parts[0]).first(where: { $0.id == id }),
                      post.videos.count == 1, let media = post.video, let mediaURL = URL(string: media) else { return nil }
                let response = try? await http.get(mediaURL,
                    headers: ["Referer": "https://t.me/", "User-Agent": HTTPClient.userAgent, "Range": "bytes=0-0"],
                    cachePolicy: .reloadIgnoringLocalCacheData, maximumBytes: 1024)
                return response?.0.isEmpty == false ? media : nil
            }
            group.addTask { try? await Task.sleep(for: .seconds(6)); return nil }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
        try Task.checkCancellation()
        return result
    }
    private static func fetch(_ url: URL, http: HTTPClient) async throws -> String {
        let (data, _) = try await http.get(url, headers: ["User-Agent": HTTPClient.userAgent, "Referer": "https://t.me/"],
                                         cachePolicy: .reloadIgnoringLocalCacheData, maximumBytes: 4_000_000)
        try Task.checkCancellation()
        guard let html = String(data: data, encoding: .utf8) else { throw TVError.unsupported("频道返回了无法读取的页面。") }
        return html
    }
    static func videoFields(_ post: TelegramPublicPreview.Post) -> [String: JSONValue] {
        var fields: [String: JSONValue] = ["vod_id": .string(String(post.id)), "vod_name": .string(post.title), "vod_remarks": .string(post.date)]
        if let poster = post.poster { fields["vod_pic"] = .string(poster) }
        return fields
    }
    static func details(_ post: TelegramPublicPreview.Post) throws -> [String: JSONValue] {
        var episodes: [String] = [], seen = Set<String>()
        func add(_ name: String, _ address: String) {
            guard let url = URL(string: address), (["http", "https"].contains(url.scheme?.lowercased() ?? "") || address.hasPrefix("tg://channel/")), seen.insert(address).inserted else { return }
            let label = (name.isEmpty ? "播放" : name).replacingOccurrences(of: "$", with: "＄").replacingOccurrences(of: "#", with: "＃")
            episodes.append(label + "$" + address.replacingOccurrences(of: "#", with: "%23"))
        }
        if post.videos.isEmpty { if let video = post.video { add("播放", video) } }
        else { for video in post.videos { add(video.name, video.url) } }
        // A caption often includes channel promotions or an index of other
        // posts. Only use its media links when the post has no attached video.
        if episodes.isEmpty {
            for link in post.links where TelegramPublicPreview.isPlayableLink(link.url) {
                add(link.name, TelegramPublicPreview.embedAddress(link.url))
            }
        }
        guard !episodes.isEmpty else { throw TVError.unsupported("此帖子没有公开视频或播放链接。") }
        var fields = videoFields(post)
        fields["vod_content"] = .string(post.text)
        fields["vod_play_from"] = .string("Telegram")
        fields["vod_play_url"] = .string(episodes.joined(separator: "#"))
        return fields
    }
}

extension Site {
    public var isTelegram: Bool { key.hasPrefix(TelegramSource.keyPrefix) }
}
