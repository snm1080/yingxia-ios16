import Foundation

/// Adapted from jo32/tvbox-silicon TelegramSource at e9ef9a0c499a8e7f120c43ae04b0f19068981d83.
/// Public Telegram previews only; no account token, private-channel access or executable plugin.
public enum TelegramPublicPreview {
    public struct Page: Sendable {
        public let title: String
        public let posts: [Post]
        public let before: Int?
    }

    public static func channel(address: String) -> String? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if isUsername(text) { return text }
        if text.hasPrefix("@") {
            let value = String(text.dropFirst())
            return isUsername(value) ? value : nil
        }
        let address = text.hasPrefix("t.me/") || text.hasPrefix("telegram.me/") ? "https://" + text : text
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), ["t.me", "telegram.me", "telegram.dog", "www.t.me"].contains(host) else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let first = parts.first else { return nil }
        let value = first.lowercased() == "s" ? (parts.count > 1 ? parts[1] : "") : first
        return isUsername(value) ? value : nil
    }

    public static func parse(_ html: String, channel: String) -> Page {
        let bounded = String(decoding: html.utf8.prefix(4_000_000), as: UTF8.self)
        let tags = tags(in: bounded)
        let title = tags.first { $0.name == "meta" && $0.attributes["property"] == "og:title" }?.attributes["content"]
        let before = tags.lazy.compactMap { $0.attributes["data-before"].flatMap(Int.init) }.first
        return Page(title: String((title ?? "@" + channel).prefix(256)),
                    posts: Array(posts(in: bounded, channel: channel).filter(\.isPlayable).reversed()), before: before)
    }

    /// A Telegram post or comment address as its embed page, which carries the video.
    public static func embedAddress(_ address: String) -> String {
        guard var components = URLComponents(string: address), let host = components.host?.lowercased(),
              ["t.me", "telegram.me", "telegram.dog", "www.t.me"].contains(host) else { return address }
        var items = components.queryItems ?? []
        if !items.contains(where: { $0.name == "embed" }) { items.append(URLQueryItem(name: "embed", value: "1")) }
        components.queryItems = items
        return components.url?.absoluteString ?? address
    }

    // MARK: - Public preview parsing

    public struct Link: Equatable, Sendable {
        public let name: String
        public let url: String
    }

    public struct Post: Equatable, Sendable, Identifiable {
        public let id: Int
        public let title: String
        public let text: String
        public let poster: String?
        public let date: String
        public let video: String?
        public let links: [Link]
        public var videos: [Link] = []
        public var isPlayable: Bool { video != nil || !videos.isEmpty || links.contains { TelegramPublicPreview.isPlayableLink($0.url) } }
    }

    public static func isPlayableLink(_ address: String) -> Bool {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased() else { return false }
        if ["mp4", "mkv", "mov", "m4v", "webm", "avi", "ts", "m2ts", "flv", "wmv", "mpeg", "mpg", "m3u8", "mpd"].contains(url.pathExtension.lowercased()) { return true }
        if ["t.me", "telegram.me", "telegram.dog", "www.t.me"].contains(host) {
            let parts = url.pathComponents.filter { $0 != "/" }
            return parts.count == 2 && isUsername(parts[0]) && (Int(parts[1]) ?? 0) > 0
                || parts.count == 3 && parts[0] == "c" && Int(parts[1]) != nil && (Int(parts[2]) ?? 0) > 0
        }
        return ["pan.quark.cn", "drive.uc.cn", "www.alipan.com", "www.aliyundrive.com", "pan.baidu.com", "115.com", "115cdn.com", "www.123pan.com", "www.123684.com"].contains(host)
    }

    // Network pages are untrusted and can contain unusually large or damaged posts.
    // A linear tag scan avoids unbounded regular-expression retries on malformed markup.
    private struct Tag {
        let name: String
        let closing: Bool
        let start: Int
        let end: Int
        let attributes: [String: String]
    }
    private static func tags(in html: String) -> [Tag] {
        let bytes = Array(html.utf8.prefix(4_000_000))
        var result: [Tag] = [], cursor = 0
        func space(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 10 || b == 13 }
        func letter(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
        func nameByte(_ b: UInt8) -> Bool { letter(b) || (48...57).contains(b) || b == 45 || b == 95 || b == 58 }
        func string(_ start: Int, _ end: Int) -> String { String(decoding: bytes[start..<end], as: UTF8.self) }
        while cursor < bytes.count, result.count < 20_000 {
            guard bytes[cursor] == 60 else { cursor += 1; continue }
            let start = cursor; cursor += 1
            let closing = cursor < bytes.count && bytes[cursor] == 47
            if closing { cursor += 1 }
            guard cursor < bytes.count, letter(bytes[cursor]) else { continue }
            let nameStart = cursor
            while cursor < bytes.count, nameByte(bytes[cursor]) { cursor += 1 }
            let name = string(nameStart, cursor).lowercased()
            var attributes: [String: String] = [:]
            let limit = min(bytes.count, start + 32_768)
            while cursor < limit, bytes[cursor] != 62 {
                if space(bytes[cursor]) || bytes[cursor] == 47 { cursor += 1; continue }
                let keyStart = cursor
                while cursor < limit, nameByte(bytes[cursor]) { cursor += 1 }
                if cursor == keyStart { cursor += 1; continue }
                let key = string(keyStart, cursor).lowercased()
                while cursor < limit, space(bytes[cursor]) { cursor += 1 }
                guard cursor < limit, bytes[cursor] == 61 else { continue }
                cursor += 1
                while cursor < limit, space(bytes[cursor]) { cursor += 1 }
                guard cursor < limit else { break }
                let quote: UInt8? = bytes[cursor] == 34 || bytes[cursor] == 39 ? bytes[cursor] : nil
                if quote != nil { cursor += 1 }
                let valueStart = cursor
                while cursor < limit {
                    if let quote { if bytes[cursor] == quote { break } }
                    else if space(bytes[cursor]) || bytes[cursor] == 62 { break }
                    cursor += 1
                }
                if attributes.count < 32 { attributes[key] = HTMLText.name(string(valueStart, cursor)) }
                if quote != nil, cursor < limit { cursor += 1 }
            }
            guard cursor < limit, bytes[cursor] == 62 else { continue }
            cursor += 1
            result.append(Tag(name: name, closing: closing, start: start, end: cursor, attributes: attributes))
        }
        return result
    }

    /// Every post a preview or embed page carries, in page order.
    public static func posts(in html: String, channel: String) -> [Post] {
        let bytes = Array(html.utf8.prefix(4_000_000))
        let markers = tags(in: String(decoding: bytes, as: UTF8.self)).filter { $0.attributes["data-post"] != nil }
        var posts: [Post] = [], seen = Set<Int>()
        for (index, marker) in markers.enumerated() {
            let parts = (marker.attributes["data-post"] ?? "").split(separator: "/")
            guard parts.count == 2, parts[0].lowercased() == channel.lowercased(),
                  let id = Int(parts[1]), id > 0, seen.insert(id).inserted else { continue }
            let next = index + 1 < markers.count ? markers[index + 1].start : bytes.count
            let end = min(next, marker.start + 262_144)
            posts.append(parse(String(decoding: bytes[marker.start..<end], as: UTF8.self), id: id, channel: channel))
            if posts.count == 100 { break }
        }
        return posts
    }

    private static func parse(_ chunk: String, id: Int, channel: String) -> Post {
        let tokens = tags(in: chunk), bytes = Array(chunk.utf8)
        var textHTML = "", depth = 0, start: Int?
        for tag in tokens where tag.name == "div" {
            if start == nil, !tag.closing, (tag.attributes["class"] ?? "").split(separator: " ").contains("tgme_widget_message_text") {
                start = tag.end; depth = 1
            } else if let textStart = start {
                depth += tag.closing ? -1 : 1
                if depth == 0 { textHTML = String(decoding: bytes[textStart..<min(tag.start, textStart + 131_072)], as: UTF8.self); break }
            }
        }
        if textHTML.isEmpty, let start { textHTML = String(decoding: bytes[start..<min(bytes.count, start + 131_072)], as: UTF8.self) }
        let text = plain(textHTML)
        let title = String((text.split(separator: "\n").first.map(String.init) ?? "Telegram 帖子").prefix(256))
        let poster = tokens.lazy.compactMap { tag -> String? in
            if let style = tag.attributes["style"], let open = style.range(of: "background-image:url(") {
                let rest = style[open.upperBound...]
                if let close = rest.firstIndex(of: ")") { return String(rest[..<close]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")) }
            }
            if tag.name == "video" { return tag.attributes["poster"] }
            return nil
        }.first
        let date = tokens.first { $0.name == "time" }?.attributes["datetime"].map { String($0.prefix(10)) } ?? ""
        let media = videos(in: chunk)
        return Post(id: id, title: title.isEmpty ? "Telegram 帖子" : title, text: text, poster: poster,
                    date: date, video: media.first, links: links(in: textHTML, channel: channel, postID: id),
                    videos: media.enumerated().map { .init(name: media.count == 1 ? "播放" : "视频 \($0.offset + 1)", url: $0.element) })
    }

    private static func plain(_ html: String) -> String {
        let bytes = Array(html.utf8.prefix(131_072))
        var output = "", cursor = 0
        for tag in tags(in: String(decoding: bytes, as: UTF8.self)) {
            output += String(decoding: bytes[cursor..<tag.start], as: UTF8.self)
            if tag.name == "br" || tag.closing && ["div", "p"].contains(tag.name) { output += "\n" }
            cursor = tag.end
        }
        output += String(decoding: bytes[cursor...], as: UTF8.self)
        return String(output.components(separatedBy: "\n").map(HTMLText.name).filter { !$0.isEmpty }.joined(separator: "\n").prefix(32_768))
    }

    public static func video(in html: String) -> String? {
        videos(in: html).first
    }

    public static func videos(in html: String) -> [String] {
        var result: [String] = [], seen = Set<String>()
        for tag in tags(in: html) {
            let source = ["video", "source"].contains(tag.name) ? tag.attributes["src"]
                : tag.name == "meta" && tag.attributes["property"] == "og:video" ? tag.attributes["content"] : nil
            guard let source, let url = URL(string: source), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), seen.insert(source).inserted else { continue }
            result.append(source)
            if result.count == 100 { break }
        }
        return result
    }

    private static func links(in html: String, channel: String, postID: Int) -> [Link] {
        let bytes = Array(html.utf8), tokens = tags(in: html)
        var result: [Link] = [], seen = Set<String>()
        for (index, tag) in tokens.enumerated() where tag.name == "a" && !tag.closing {
            guard let href = tag.attributes["href"], let url = URL(string: href),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased(), seen.insert(href).inserted else { continue }
            if ["t.me", "telegram.me", "telegram.dog", "www.t.me"].contains(host) {
                let parts = url.pathComponents.filter { $0 != "/" }
                guard isPlayableLink(href) else { continue }
                let comment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "comment" } == true
                if parts.count == 2, parts[0].lowercased() == channel.lowercased(), Int(parts[1]) == postID, !comment { continue }
            }
            let close = tokens.dropFirst(index + 1).first { $0.name == "a" && $0.closing }?.start ?? tag.end
            let name = String(plain(String(decoding: bytes[tag.end..<close], as: UTF8.self)).prefix(256))
            result.append(Link(name: name, url: href))
            if result.count == 200 { break }
        }
        return result
    }

    private static let reserved: Set<String> = ["joinchat", "addstickers", "addlist", "share", "iv", "proxy", "socks",
                                                "setlanguage", "confirmphone", "login", "stickers", "wallpapers", "themes",
                                                "giftcode", "boost", "premium", "passport", "invoice"]

    /// A Telegram username: 5–32 ASCII letters, digits and underscores, starting with a letter.
    public static func isUsername(_ value: String) -> Bool {
        guard (5...32).contains(value.count), !reserved.contains(value.lowercased()),
              let first = value.first, first.isASCII, first.isLetter else { return false }
        return value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}
