import Foundation

/// Telegram account operations use the embedded MTProto service. Credentials and
/// session keys remain in its local profile; Swift receives display metadata only.
public enum TelegramAccount {
    private static let revisionLock = NSLock()
    nonisolated(unsafe) private static var revisionValue = UUID().uuidString
    public static var revision: String { revisionLock.withLock { revisionValue } }
    public static func invalidateRevision() { revisionLock.withLock { revisionValue = UUID().uuidString } }

    public static func call(_ method: String, _ params: [String: JSONValue] = [:]) async throws -> JSONValue {
        #if os(iOS) || os(tvOS)
        return try await EmbeddedNodeHost.shared.mediaService("telegram." + method, params: params)
        #else
        throw TVError.unsupported("Telegram 账号服务需要 iOS 运行库。")
        #endif
    }
    public static func isAuthorized() async -> Bool {
        guard let object = try? await call("status").object, case .bool(true) = object["authorized"] else { return false }
        return true
    }
    static func preview(channel: String, before: Int?, query: String? = nil) async throws -> TelegramPublicPreview.Page {
        var params: [String: JSONValue] = ["channel": .string(channel)]
        if let before { params["before"] = .number(Double(before)) }
        if let query, !query.isEmpty { params["query"] = .string(query) }
        let value = try await call("preview", params)
        guard let object = value.object else { throw TVError.unsupported("频道没有返回可读取的数据。") }
        return TelegramPublicPreview.Page(title: object["title"]?.string ?? channel,
            posts: (object["posts"]?.array ?? []).prefix(100).compactMap(post),
            before: object["before"]?.string.flatMap(Int.init))
    }
    static func resolve(channel: String, id: Int) async throws -> TelegramPublicPreview.Post {
        let value = try await call("resolve", ["channel": .string(channel), "id": .number(Double(id))])
        guard let post = post(value) else { throw TVError.unsupported("此频道帖子不可用。") }
        return post
    }
    private static func post(_ value: JSONValue) -> TelegramPublicPreview.Post? {
        guard let object = value.object, let id = object["id"]?.string.flatMap(Int.init), id > 0 else { return nil }
        let date: String
        if let raw = object["date"]?.string, let seconds = Double(raw) {
            date = String(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: seconds)).prefix(10))
        } else { date = String((object["date"]?.string ?? "").prefix(10)) }
        let links = (object["links"]?.array ?? []).prefix(200).compactMap { item -> TelegramPublicPreview.Link? in
            guard let row = item.object, let url = row["url"]?.string else { return nil }
            return .init(name: String((row["name"]?.string ?? "播放").prefix(256)), url: url)
        }
        let videos = (object["videos"]?.array ?? []).prefix(200).compactMap { item -> TelegramPublicPreview.Link? in
            guard let row = item.object, let url = row["url"]?.string, url.hasPrefix("tg://channel/") else { return nil }
            return .init(name: String((row["name"]?.string ?? "播放").prefix(256)), url: url)
        }
        return .init(id: id, title: String((object["title"]?.string ?? "Telegram 视频").prefix(256)),
                     text: String((object["text"]?.string ?? "").prefix(32_768)), poster: object["poster"]?.string,
                     date: date, video: object["video"]?.string, links: links, videos: videos)
    }
}
