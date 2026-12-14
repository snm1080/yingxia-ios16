import Foundation

public enum NovelRankingProvider: String, CaseIterable, Identifiable, Sendable {
    case qidian, fanqie, zongheng
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .qidian: "起点月票榜"
        case .fanqie: "番茄巅峰榜"
        case .zongheng: "纵横月票榜"
        }
    }
    public var pageURL: URL {
        switch self {
        case .qidian: URL(string: "https://m.qidian.com/rank/yuepiao/")!
        case .fanqie: URL(string: "https://fanqienovel.com/")!
        case .zongheng: URL(string: "https://www.zongheng.com/rank?rankType=1")!
        }
    }
    var requestURL: URL {
        if self == .fanqie {
            // This is the official homepage's topRankList (番茄巅峰榜), not its category/read ranking.
            return URL(string: "https://fanqienovel.com/api/author/misc/top_book_list/v1/?limit=20&offset=0")!
        }
        return pageURL
    }
}

public struct NovelRankingBook: Identifiable, Hashable, Sendable {
    public let id: String
    public let rank: Int
    public let title: String
    public let author: String
}

enum NovelRankingError: LocalizedError {
    case response(Int), unavailable, format
    var errorDescription: String? {
        switch self {
        case .response(let status): "榜单网站暂时无法访问（HTTP \(status)），请稍后重试。"
        case .unavailable: "榜单网站暂未返回可用书名，请稍后重试。"
        case .format: "暂时无法读取榜单，网站可能要求验证或已调整页面，请稍后重试。"
        }
    }
}

/// These discovery lists do not depend on installed reading sources. Selecting a title
/// still searches the user's own enabled sources through the existing search session.
public actor NovelRankings {
    public static let shared = NovelRankings()
    private struct Cached { let books: [NovelRankingBook]; let date: Date }
    private var cache: [NovelRankingProvider: Cached] = [:]
    private var requests: [NovelRankingProvider: UUID] = [:]
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 12
            configuration.timeoutIntervalForResource = 20
            self.session = URLSession(configuration: configuration)
        }
    }

    public func load(_ provider: NovelRankingProvider, forceRefresh: Bool = false) async throws -> [NovelRankingBook] {
        try Task.checkCancellation()
        if !forceRefresh, let cached = cache[provider], Date().timeIntervalSince(cached.date) < 900 { return cached.books }
        let identity = UUID()
        requests[provider] = identity
        var request = URLRequest(url: provider.requestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        // Qidian's mobile ranking is a normal first navigation. Supplying a synthetic
        // Referer changes its response into a verification page, including HTTP 200.
        if provider != .qidian { request.setValue(provider.pageURL.absoluteString, forHTTPHeaderField: "Referer") }
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await BoundedHTTPData.load(request, session: session, maximumBytes: 2 * 1024 * 1024)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw NovelRankingError.format }
        guard http.statusCode == 200 else { throw NovelRankingError.response(http.statusCode) }
        let books = try NovelRankingParser.parse(data, provider: provider)
        if requests[provider] == identity { cache[provider] = Cached(books: books, date: Date()) }
        return books
    }
}

enum NovelRankingParser {
    static func parse(_ data: Data, provider: NovelRankingProvider) throws -> [NovelRankingBook] {
        let values: [(String, Int, String, String)]
        switch provider {
        case .qidian:
            let html = String(decoding: data, as: UTF8.self)
            guard let script = matches(#"<script\b[^>]*\bid=["']vite-plugin-ssr_pageContext["'][^>]*>(.*?)</script>"#, in: html).first?.first,
                  let root = json(Data(script.utf8)),
                  let context = root["pageContext"] as? [String: Any],
                  let props = context["pageProps"] as? [String: Any],
                  let page = props["pageData"] as? [String: Any],
                  let records = page["records"] as? [[String: Any]] else { throw NovelRankingError.format }
            values = records.enumerated().map { index, book in
                (string(book["bid"]), (book["rankNum"] as? NSNumber)?.intValue ?? index + 1,
                 string(book["bName"]), string(book["bAuth"]))
            }
        case .fanqie:
            guard let root = json(data), (root["code"] as? NSNumber)?.intValue == 0,
                  let books = root["book_list"] as? [[String: Any]] else { throw NovelRankingError.format }
            values = books.enumerated().map { index, book in
                (string(book["book_id"]), index + 1, string(book["book_name"]), string(book["author"]))
            }
        case .zongheng:
            let html = String(decoding: data, as: UTF8.self)
            // The overview is server rendered; the separate monthly-detail route renders
            // an empty client-side placeholder. Select the block labelled 月票, not the
            // first arbitrary list (new books, subscriptions and clicks share this page).
            let sections = matches(#"<section\b[^>]*class="zh-modules-rank\b[^>]*>(.*?)</section>"#, in: html)
            guard let section = sections.compactMap(\.first).first(where: { !matches(#">\s*月票\s*</span>"#, in: $0).isEmpty }) else {
                throw NovelRankingError.format
            }
            let rows = matches(#"<div\b(?=[^>]*\bdata-id="([^"]+)")(?=[^>]*class="[^"]*\bzh-modules-rank-book\b)[^>]*>(.*?)(?=<div\b[^>]*\bdata-id=|$)"#, in: section)
            values = rows.enumerated().map { index, row in
                let title = matches(#"<p\b[^>]*class="[^"]*\bbook-rank--title-text\b[^"]*"[^>]*>\s*<a\b[^>]*>(.*?)</a>"#, in: row[1]).first?.first ?? ""
                let author = matches(#"<a\b[^>]*href="[^"]*home\.zongheng\.com/show/userInfo/[^"]*"[^>]*>(.*?)</a>"#, in: row[1])
                    .compactMap(\.first).map(plainText).first(where: { !$0.isEmpty }) ?? ""
                return (row[0], index + 1, plainText(title), author)
            }
        }
        var seen = Set<String>()
        let books = values.compactMap { id, rank, rawTitle, rawAuthor -> NovelRankingBook? in
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let author = rawAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, rank > 0, !title.isEmpty, title.count <= 200,
                  // Font substitution can put private-use glyphs in web responses. They
                  // are not searchable titles and must never be passed to reading search.
                  !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .privateUse }),
                  seen.insert(id).inserted else { return nil }
            return NovelRankingBook(id: provider.rawValue + ":" + id, rank: rank, title: title, author: author)
        }
        guard !books.isEmpty else { throw NovelRankingError.unavailable }
        return Array(books.prefix(20))
    }

    private static func json(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
    private static func string(_ value: Any?) -> String {
        if let value = value as? String { return value }
        return (value as? NSNumber)?.stringValue ?? ""
    }
    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return [] }
        let source = text as NSString
        return expression.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            // Retain a no-capture match for label validation too.
            let groups = match.numberOfRanges > 1 ? 1..<match.numberOfRanges : 0..<1
            return groups.map { match.range(at: $0).location == NSNotFound ? "" : source.substring(with: match.range(at: $0)) }
        }
    }
    private static func plainText(_ text: String) -> String {
        var value = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        for entity in matches(#"&(#x[0-9a-f]+|#\d+|amp|lt|gt|quot|apos|nbsp);"#, in: value).compactMap(\.first) {
            let replacement: String?
            if entity.hasPrefix("#x"), let number = UInt32(entity.dropFirst(2), radix: 16), let scalar = UnicodeScalar(number) { replacement = String(scalar) }
            else if entity.hasPrefix("#"), let number = UInt32(entity.dropFirst()), let scalar = UnicodeScalar(number) { replacement = String(scalar) }
            else { replacement = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "][entity] }
            if let replacement { value = value.replacingOccurrences(of: "&" + entity + ";", with: replacement) }
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
