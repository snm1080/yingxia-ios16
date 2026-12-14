import Foundation

/// An imported list entry keeps its publisher identity separate from the installed script ID.
public struct MusicSourceSubscription: Codable, Hashable, Sendable {
    public var url: URL
    public var entryID: String
    public var name: String
    public init(url: URL, entryID: String, name: String) { self.url = url; self.entryID = entryID; self.name = name }
}

public enum MusicSourceUpdates {
    public struct Entry: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var url: URL
    }

    public static func canonicalURL(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.host?.lowercased() == "github.com" else { return url }
        var path = parts.percentEncodedPath.split(separator: "/").map(String.init)
        guard path.count >= 5, path[2] == "blob" || path[2] == "raw" else { return url }
        path.remove(at: 2)
        parts.host = "raw.githubusercontent.com"; parts.percentEncodedPath = "/" + path.joined(separator: "/")
        parts.query = nil; parts.fragment = nil
        return parts.url ?? url
    }

    public static func webURL(_ text: String, relativeTo base: URL? = nil) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = URL(string: text, relativeTo: base)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return canonicalURL(url)
    }

    public static func embeddedURL(in script: String, relativeTo base: URL?) -> URL? {
        let text = script.drop { $0 == "\u{FEFF}" || $0.isWhitespace }
        if text.hasPrefix("/*"), let end = text.range(of: "*/") {
            for line in text[..<end.lowerBound].split(whereSeparator: \.isNewline) {
                let content = line.drop { $0 == " " || $0 == "\t" || $0 == "*" || $0 == "!" || $0 == "/" }
                let fields = content.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                if fields.count == 2, ["@updateUrl", "@updateURL", "@update_url", "@update", "@downloadURL"].contains(String(fields[0])),
                   fields[1].count <= 4096, let url = webURL(String(fields[1])) { return url }
            }
        }
        // Static updateAlert addresses used by LX scripts, without evaluating arbitrary code.
        let expression = try? NSRegularExpression(pattern: #"(?:updateUrl|updateURL|update_url)\s*[:=]\s*['\"](https?://[^'\"\s]+)['\"]"#)
        if let match = expression?.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
           let range = Range(match.range(at: 1), in: script) { return webURL(String(script[range]), relativeTo: base) }
        return nil
    }

    /// Nil means JavaScript; a JSON source list is recognized before runtime validation.
    public static func entries(in text: String, relativeTo base: URL) throws -> [Entry]? {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return nil }
        guard let list = json["sources"]?.array ?? json.array else { return nil }
        var seen = Set<String>()
        let result = list.compactMap { value -> Entry? in
            guard let address = value["url"]?.string ?? value["scriptUrl"]?.string,
                  let url = webURL(address, relativeTo: base) else { return nil }
            let id = value["id"]?.string ?? url.absoluteString
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return Entry(id: id, name: value["name"]?.string ?? url.lastPathComponent, url: url)
        }
        guard !result.isEmpty else { throw TVError.unsupported("音源清单中没有可用的 HTTP 或 HTTPS 脚本地址。") }
        return result
    }

    public static func entry(in list: [Entry], subscription: MusicSourceSubscription, origin: URL?) throws -> Entry {
        if let match = list.first(where: { $0.id == subscription.entryID }) { return match }
        if let origin, let match = list.first(where: { $0.url == canonicalURL(origin) }) { return match }
        let names = list.filter { $0.name == subscription.name }
        guard names.count == 1, let match = names.first else { throw TVError.unsupported("音源清单中的原条目已移除或无法唯一匹配。旧音源已保留。") }
        return match
    }

    static func download(_ address: URL, limit: Int, transport: MusicTransport) async throws -> String {
        var url = canonicalURL(address), seen = Set<URL>()
        for _ in 0..<4 {
            guard webURL(url.absoluteString) != nil, seen.insert(url).inserted else { throw TVError.invalidURL }
            let request = MusicHTTP.request(url, timeout: 30)
            let response = try await MusicHTTP.withTimeout(30) { try await transport.send(request, limit: limit + 1) }
            guard (200..<300).contains(response.status) else { throw TVError.http(response.status) }
            guard response.body.count <= limit, let text = String(data: response.body, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TVError.unsupported("音源文件为空、过大或不是 UTF-8 文本。") }
            // Update endpoints may publish JSON metadata pointing to the current script.
            if let json = try? JSONDecoder().decode(JSONValue.self, from: response.body), json["sources"] == nil,
               let next = [json, json["data"] ?? .null].flatMap({ value in
                   ["scriptUrl", "script_url", "downloadUrl", "downloadURL", "download_url", "updateUrl", "update_url", "url"].compactMap { value[$0]?.string }
               }).compactMap({ webURL($0, relativeTo: url) }).first {
                url = next; continue
            }
            return text
        }
        throw TVError.unsupported("音源更新地址重定向过多。旧音源已保留。")
    }
}

/// Stable moves keep pinned rows ahead of ordinary rows; dragging does not silently unpin.
enum MusicSourceOrder {
    static func move<T: Identifiable>(_ list: inout [T], id: T.ID, onto target: T.ID, pinned: (T) -> Bool) {
        guard id != target, let from = list.firstIndex(where: { $0.id == id }),
              let to = list.firstIndex(where: { $0.id == target }) else { return }
        let item = list.remove(at: from)
        list.insert(item, at: min(to, list.count))
        list = list.filter(pinned) + list.filter { !pinned($0) }
    }
}

/// Backup replacement retires operations admitted against the old files/defaults.
/// A commit holds this lock so restore cannot begin between its epoch check and disk write.
final class MusicSourceOperationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var revision = UUID()
    private var accepting = true
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func snapshot() throws -> UUID {
        try lock.withLock {
            guard accepting else { throw CancellationError() }
            return revision
        }
    }
    func begin(expected: UUID? = nil) throws -> UUID {
        try lock.withLock {
            guard accepting, expected == nil || expected == revision else { throw CancellationError() }
            active += 1
            return revision
        }
    }
    func end() {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            active -= 1
            guard active == 0 else { return [] }
            defer { waiters.removeAll() }
            return waiters
        }
        for continuation in ready { continuation.resume() }
    }
    func check(_ token: UUID) throws {
        try lock.withLock {
            guard accepting, token == revision else { throw CancellationError() }
        }
        try Task.checkCancellation()
    }
    func commit<T>(_ token: UUID, _ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard accepting, token == revision else { throw CancellationError() }
            return try body()
        }
    }
    func current(_ body: () -> Void) {
        lock.withLock { if accepting { body() } }
    }
    func prepare() async {
        await withCheckedContinuation { continuation in
            let immediate = lock.withLock {
                accepting = false; revision = UUID()
                guard active > 0 else { return true }
                waiters.append(continuation)
                return false
            }
            if immediate { continuation.resume() }
        }
    }
    func resume() { lock.withLock { accepting = true } }
}
